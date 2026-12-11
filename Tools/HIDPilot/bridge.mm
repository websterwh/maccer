#include "bridge.h"
#import <AppKit/AppKit.h>
#import <IOKit/hid/IOHIDLib.h>
#import <IOKit/IOKitLib.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <CoreGraphics/CoreGraphics.h>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <set>
#include <cstdlib>
#include <vector>
#include <filesystem>
#include <csignal>
#include <cstdio>
#include <memory>
#include <thread>
#include <unistd.h>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <pwd.h>
#include <libproc.h>
#include <pqrs/karabiner/driverkit/virtual_hid_device_service.hpp>
#include <pqrs/osx/autorelease_pool.hpp>

namespace {
namespace service = pqrs::karabiner::driverkit::virtual_hid_device_service;
namespace reports = pqrs::karabiner::driverkit::virtual_hid_device_driver::hid_report;
std::atomic<bool> lost{false}, ready{false}, failed{false};
volatile std::sig_atomic_t interrupted = 0;
service::client *active = nullptr;
void *callback_context = nullptr;
MaccerHIDInput callback = nullptr;
bool in_callback = false;

struct Device {
    uint64_t id;
    IOHIDDeviceRef ref;
    bool seized = false;
    bool scheduled = false;
    Device(uint64_t value, IOHIDDeviceRef device): id(value), ref(device) {}
    Device(const Device&) = delete;
    Device& operator=(const Device&) = delete;
    void release() {
        if (scheduled) {
            IOHIDDeviceUnscheduleFromRunLoop(ref, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
            scheduled = false;
        }
        if (seized) {
            IOHIDDeviceClose(ref, kIOHIDOptionsTypeSeizeDevice);
            seized = false;
        }
    }
    ~Device() { release(); if (ref) CFRelease(ref); }
};

// Even a blocked IOKit call or wedged run loop must not leave physical
// ownership indefinitely. Process exit closes the device handles/socket.
// This watchdog is independent of the callback/run loop.
struct HardDeadline {
    std::mutex mutex;
    std::condition_variable cv;
    bool done = false;
    std::thread thread;
    HardDeadline(): thread([this] {
        std::unique_lock<std::mutex> lock(mutex);
        if (!cv.wait_for(lock, std::chrono::seconds(25), [this] { return done; })) {
            std::_Exit(8);
        }
    }) {}
    ~HardDeadline() {
        { std::lock_guard<std::mutex> lock(mutex); done = true; }
        cv.notify_one();
        thread.join();
    }
};

bool is_true(IOHIDDeviceRef device, CFStringRef key) {
    CFTypeRef value = IOHIDDeviceGetProperty(device, key);
    return value && CFEqual(value, kCFBooleanTrue);
}
bool string_is(IOHIDDeviceRef device, CFStringRef key, CFStringRef expected) {
    CFTypeRef value = IOHIDDeviceGetProperty(device, key);
    return value && CFGetTypeID(value) == CFStringGetTypeID() && CFEqual(value, expected);
}
uint64_t registry_id(IOHIDDeviceRef device) {
    uint64_t id = 0;
    auto entry = IOHIDDeviceGetService(device);
    if (entry) IORegistryEntryGetRegistryEntryID(entry, &id);
    return id;
}
bool eligible(IOHIDDeviceRef d) {
    // Reject the internal and virtual keyboards; the preview only supports
    // explicitly selected external USB keyboard interfaces.
    if (!IOHIDDeviceConformsTo(d, kHIDPage_GenericDesktop, kHIDUsage_GD_Keyboard) ||
        !string_is(d, CFSTR("Transport"), CFSTR("USB")) ||
        is_true(d, CFSTR("Built-In")) || is_true(d, CFSTR("VirtualHIDDevice"))) return false;
    return registry_id(d) != 0;
}
bool keyboard_only(IOHIDDeviceRef device);

IOHIDDeviceRef find_device(uint64_t wanted, bool list) {
    IOHIDManagerRef manager = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    if (!manager) return nullptr;
    NSDictionary *match = @{ @kIOHIDDeviceUsagePageKey: @(kHIDPage_GenericDesktop),
                             @kIOHIDDeviceUsageKey: @(kHIDUsage_GD_Keyboard) };
    IOHIDManagerSetDeviceMatching(manager, (__bridge CFDictionaryRef)match);
    // Copy the currently matched devices without opening their input streams.
    CFSetRef devices = IOHIDManagerCopyDevices(manager);
    IOHIDDeviceRef selected = nullptr;
    if (devices) {
        NSSet *set = (__bridge NSSet *)devices;
        for (id object in set) {
            IOHIDDeviceRef device = (__bridge IOHIDDeviceRef)object;
            if (!eligible(device)) continue;
            uint64_t id = registry_id(device);
            if (list) {
                if (!keyboard_only(device)) continue;
                CFTypeRef product = IOHIDDeviceGetProperty(device, CFSTR("Product"));
                NSString *name = product && CFGetTypeID(product) == CFStringGetTypeID() ? (__bridge NSString *)product : @"External USB keyboard";
                std::printf("%llu  %s\n", static_cast<unsigned long long>(id), name.UTF8String);
            } else if (id == wanted) {
                selected = (IOHIDDeviceRef)CFRetain(device);
                break;
            }
        }
        CFRelease(devices);
    }
    CFRelease(manager);
    return selected;
}
bool keyboard_only(IOHIDDeviceRef device) {
    CFArrayRef elements = IOHIDDeviceCopyMatchingElements(device, nullptr, kIOHIDOptionsTypeNone);
    if (!elements) return false;
    bool result = true;
    for (CFIndex i=0; i<CFArrayGetCount(elements); ++i) {
        auto element = (IOHIDElementRef)CFArrayGetValueAtIndex(elements, i);
        const auto type = IOHIDElementGetType(element);
        if (type >= kIOHIDElementTypeInput_Misc && type <= kIOHIDElementTypeInput_ScanCodes &&
            IOHIDElementGetUsagePage(element) != kHIDPage_KeyboardOrKeypad) {
            result = false;
            break;
        }
    }
    CFRelease(elements);
    return result;
}
bool no_keys_down(IOHIDDeviceRef device) {
    CFArrayRef elements = IOHIDDeviceCopyMatchingElements(device, nullptr, kIOHIDOptionsTypeNone);
    if (!elements) return false;
    bool result = true;
    for (CFIndex i=0; i<CFArrayGetCount(elements); ++i) {
        auto element = (IOHIDElementRef)CFArrayGetValueAtIndex(elements, i);
        const auto type = IOHIDElementGetType(element);
        if (type < kIOHIDElementTypeInput_Misc || type > kIOHIDElementTypeInput_ScanCodes ||
            IOHIDElementGetUsagePage(element) != kHIDPage_KeyboardOrKeypad ||
            IOHIDElementGetUsage(element) < 4) continue;
        IOHIDValueRef value = nullptr;
        if (IOHIDDeviceGetValue(device, element, &value) != kIOReturnSuccess || !value || IOHIDValueGetIntegerValue(value) != 0) {
            result = false;
            break;
        }
    }
    CFRelease(elements);
    return result;
}
bool gui_console_authorized() {
    // Do not run as a persistent system daemon or from another user's session.
    uid_t uid = 0;
    CFStringRef user = SCDynamicStoreCopyConsoleUser(nullptr, &uid, nullptr);
    if (!user) return false;
    CFRelease(user);
    const char *sudo_uid = getenv("SUDO_UID");
    if (!sudo_uid || uid == 0 || std::to_string(uid) != sudo_uid) return false;
    return NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier.length > 0;
}
struct BackendLease {
    int fd = -1;
    bool acquire() {
        uid_t uid = 0;
        CFStringRef user = SCDynamicStoreCopyConsoleUser(nullptr, &uid, nullptr);
        if (!user) return false;
        CFRelease(user);
        if (uid == 0) return false;
        auto *account = getpwuid(uid);
        if (!account || !account->pw_dir) return false;
        const auto path = std::string(account->pw_dir) + "/Library/Application Support/Maccer/backend.lock";
        fd = open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
        if (fd < 0) return false;
        struct stat info {};
        if (fstat(fd, &info) != 0 || info.st_uid != uid || !S_ISREG(info.st_mode) || info.st_nlink != 1 ||
            flock(fd, LOCK_EX | LOCK_NB) != 0) {
            close(fd); fd = -1; return false;
        }
        return true;
    }
    ~BackendLease() { if (fd >= 0) close(fd); }
};

bool karabiner_core_present() {
    // Core-Service is a privileged HID owner, not necessarily a CGEventTap
    // client. Its presence is not proof of active remapping, but the pilot
    // refuses to seize devices until that potential owner has stopped.
    const int bytes = proc_listpids(PROC_ALL_PIDS, 0, nullptr, 0);
    if (bytes <= 0) return true;
    std::vector<pid_t> pids(static_cast<size_t>(bytes / sizeof(pid_t)) + 64);
    const int count = proc_listpids(PROC_ALL_PIDS, 0, pids.data(), static_cast<int>(pids.size() * sizeof(pid_t)));
    if (count <= 0) return true;
    for (int i = 0; i < count / static_cast<int>(sizeof(pid_t)); ++i) {
        if (pids[i] <= 0) continue;
        char path[PROC_PIDPATHINFO_MAXSIZE] = {};
        if (proc_pidpath(pids[i], path, sizeof(path)) <= 0) continue;
        if (std::filesystem::path(path).filename() == "Karabiner-Core-Service") return true;
    }
    return false;
}
bool other_remapper_active() {
    // Never run this preview alongside the native Maccer event tap.
    // Karabiner's main process may be privileged; an exclusive open still
    // fails safely when another engine owns the chosen physical device.
    uint32_t count = 0;
    if (CGGetEventTapList(0, nullptr, &count) != kCGErrorSuccess || count > 4096) return true;
    std::vector<CGEventTapInformation> taps(count);
    if (count && CGGetEventTapList(count, taps.data(), &count) != kCGErrorSuccess) return true;
    for (auto const &tap : taps) {
        if (!tap.enabled || tap.tappingProcess <= 0) continue;
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:tap.tappingProcess];
        if ([app.bundleIdentifier isEqualToString:@"com.websterwh.maccer"]) return true;
        if ([app.bundleIdentifier hasPrefix:@"org.pqrs.Karabiner-Core-Service"]) return true;
    }
    return false;
}
void removed(void *, IOReturn, void *) { lost = true; }
void value_changed(void *device_context, IOReturn result, void *, IOHIDValueRef value) {
    auto *device = static_cast<Device *>(device_context);
    if (!device || result != kIOReturnSuccess || !value || !ready || failed || lost || interrupted) { lost = true; return; }
    IOHIDElementRef element = IOHIDValueGetElement(value);
    const auto usage = IOHIDElementGetUsage(element);
    if (IOHIDElementGetUsagePage(element) != kHIDPage_KeyboardOrKeypad || usage > 0xffff || (usage > 0 && usage < 4)) {
        lost = true;
        return;
    }
    if (usage == 0) return;
    const auto v = IOHIDValueGetIntegerValue(value);
    if (v != 0 && v != 1) { lost = true; return; }
    @autoreleasepool {
        NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
        NSString *bundle = app.bundleIdentifier;
        NSString *path = app.bundleURL.path;
        // In protected system UI, release all devices rather than relying on
        // a remapping decision made in an administrator process.
        if (!bundle.length || [@[@"com.apple.systempreferences", @"com.apple.SecurityAgent",
             @"com.apple.loginwindow", @"com.apple.CoreServicesUIAgent",
             @"com.apple.UserNotificationCenter"] containsObject:bundle]) { lost = true; return; }
        in_callback = true;
        callback(callback_context, device->id, (uint16_t)usage, v != 0, bundle.UTF8String, path.UTF8String, (CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState) & kCGEventFlagMaskAlphaShift) != 0);
        in_callback = false;
    }
}
}

int maccer_hid_list(void) {
    @autoreleasepool { find_device(0, true); }
    return 0;
}

void maccer_hid_abort(void) { lost = true; }

bool maccer_hid_post(uint8_t modifiers, const uint16_t *keys, size_t count) {
    if (!in_callback || !active || !ready || failed || lost || count > 32 || (count && !keys)) { lost = true; return false; }
    reports::keyboard_input report;
    for (unsigned bit = 0; bit < 8; ++bit) {
        if (modifiers & (1u << bit)) report.modifiers.insert(static_cast<reports::modifier>(1u << bit));
    }
    for (size_t i=0; i<count; ++i) {
        if (keys[i] < 4 || (keys[i] >= 224 && keys[i] <= 231)) { lost = true; return false; }
        report.keys.insert(keys[i]);
    }
    active->async_post_report(report);
    return true;
}

int maccer_hid_run(const uint64_t *wanted, size_t count, void *context, MaccerHIDInput input) {
    @autoreleasepool {
        if (geteuid() != 0 || !gui_console_authorized()) {
            std::fprintf(stderr, "The preview requires explicit administrator approval in the active graphical session.\n");
            return 3;
        }
        BackendLease lease;
        if (!wanted || count == 0 || count > 4 || !input || !lease.acquire() || other_remapper_active() || karabiner_core_present()) {
            std::fprintf(stderr, "Stop overlapping remappers first. No keyboard was seized.\n");
            return 4;
        }
        std::set<uint64_t> unique;
        std::vector<std::unique_ptr<Device>> devices;
        for (size_t i = 0; i < count; ++i) {
            if (!wanted[i] || !unique.insert(wanted[i]).second) return 5;
            IOHIDDeviceRef ref = find_device(wanted[i], false);
            if (!ref) { std::fprintf(stderr, "Selected external USB keyboard not found.\n"); return 5; }
            devices.push_back(std::make_unique<Device>(wanted[i], ref));
            if (!keyboard_only(ref)) {
                std::fprintf(stderr, "Mixed keyboard/consumer/vendor input interface is not supported.\n");
                return 5;
            }
        }
        // All selected interfaces have been resolved, but none opened yet.
        HardDeadline watchdog;
        lost = false; ready = false; failed = false; interrupted = 0;
        std::signal(SIGINT, [](int){ interrupted = 1; });
        std::signal(SIGTERM, [](int){ interrupted = 1; });
        callback_context = context; callback = input;
        pqrs::dispatcher::extra::initialize_shared_dispatcher(pqrs::osx::autorelease_pool::execute_with_autorelease_pool);
        auto client = std::make_unique<service::client>();
        active = client.get();
        auto *connection = client.get();
        client->connected.connect([connection] {
            service::virtual_hid_keyboard_parameters params;
            connection->async_virtual_hid_keyboard_initialize(params);
        });
        client->connect_failed.connect([&](const auto&) { failed = true; });
        client->closed.connect([&] { failed = true; });
        client->error_occurred.connect([&](const auto&) { failed = true; });
        client->driver_version_mismatched.connect([&](bool mismatch) { if (mismatch) failed = true; });
        client->virtual_hid_keyboard_ready.connect([&](bool value) { if (!value && ready) lost = true; ready = value; });
        client->async_start();
        const auto connect_deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        while (!ready && !failed && !interrupted && std::chrono::steady_clock::now() < connect_deadline)
            std::this_thread::sleep_for(std::chrono::milliseconds(50));
        int result = 6;
        bool all_ready = ready && !failed && !lost && !interrupted;
        // Preflight every device before seizing any. Then check again after
        // exclusive open, to narrow the race with a newly pressed key.
        for (auto &d : devices) {
            if (!all_ready) break;
            if (IOHIDDeviceOpen(d->ref, kIOHIDOptionsTypeNone) != kIOReturnSuccess) { all_ready = false; break; }
            bool released = no_keys_down(d->ref);
            IOHIDDeviceClose(d->ref, kIOHIDOptionsTypeNone);
            all_ready = released && ready && !failed && !lost && !interrupted;
        }
        if (all_ready && (other_remapper_active() || karabiner_core_present())) all_ready = false;
        for (auto &d : devices) {
            if (!all_ready || !ready || failed || lost || interrupted) { all_ready = false; break; }
            if (IOHIDDeviceOpen(d->ref, kIOHIDOptionsTypeSeizeDevice) != kIOReturnSuccess) { all_ready = false; break; }
            d->seized = true;
            if (!no_keys_down(d->ref)) { all_ready = false; break; }
            IOHIDDeviceRegisterInputValueCallback(d->ref, value_changed, d.get());
            IOHIDDeviceRegisterRemovalCallback(d->ref, removed, d.get());
            IOHIDDeviceScheduleWithRunLoop(d->ref, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
            d->scheduled = true;
        }
        if (all_ready && !failed && !lost && ready && !interrupted) {
            std::fprintf(stderr, "External keyboard preview active for at most 15 seconds.\n");
            const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(15);
            auto next_check = std::chrono::steady_clock::now();
            while (!interrupted && !failed && !lost && ready && std::chrono::steady_clock::now() < deadline) {
                if (std::chrono::steady_clock::now() >= next_check) {
                    // Detect newly competing engines and session changes.
                    if (!gui_console_authorized() || karabiner_core_present() || other_remapper_active()) {
                        lost = true;
                        break;
                    }
                    next_check = std::chrono::steady_clock::now() + std::chrono::seconds(1);
                }
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
            }
            result = (lost || failed || !ready) ? 7 : 0;
        }
        // Always unwind the entire selected set, including partial startup.
        // Release physical ownership first so a failing output connection
        // cannot prevent recovery of physical input.
        for (auto &d : devices) d->release();
        devices.clear();
        if (ready && !failed) {
            client->async_virtual_hid_keyboard_reset();
            client->async_virtual_hid_keyboard_terminate();
            std::this_thread::sleep_for(std::chrono::milliseconds(150));
        }
        active = nullptr; callback = nullptr; callback_context = nullptr;
        client.reset();
        pqrs::dispatcher::extra::terminate_shared_dispatcher();
        if (result == 6) std::fprintf(stderr, "Preview did not start; all selected interfaces released.\n");
        else std::fprintf(stderr, "Preview stopped; all physical keyboards released.\n");
        return result;
    }
}
