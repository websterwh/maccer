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
#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <cerrno>
#include <limits>
#include <map>
#include <string>
#include <vector>
#include <filesystem>
#include <csignal>
#include <dlfcn.h>
#include <cstdio>
#include <memory>
#include <thread>
#include <unistd.h>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <pwd.h>
#include <libproc.h>
#include <bsm/audit.h>
#include <optional>
#include <pqrs/karabiner/driverkit/virtual_hid_device_service.hpp>
#include <pqrs/osx/autorelease_pool.hpp>

namespace {
namespace service = pqrs::karabiner::driverkit::virtual_hid_device_service;
namespace reports = pqrs::karabiner::driverkit::virtual_hid_device_driver::hid_report;

bool secure_input_active_or_unknown() {
    // Secure Event Input must not be intercepted by this privileged pilot.
    // Resolve the public HIToolbox API at runtime so the helper does not need
    // a new framework link dependency; missing API fails closed.
    using Query = unsigned char (*)(void);
    static Query query = [] {
        void *library = dlopen("/System/Library/Frameworks/Carbon.framework/Versions/A/Frameworks/HIToolbox.framework/Versions/A/HIToolbox", RTLD_NOW | RTLD_LOCAL);
        return library ? reinterpret_cast<Query>(dlsym(library, "IsSecureEventInputEnabled")) : nullptr;
    }();
    return !query || query() != 0;
}
std::atomic<bool> lost{false}, ready{false}, pointing_ready{false}, failed{false};
// The readiness signal can lag behind a socket closure. Track the client's
// actual connected/closed notifications independently so no stale ready bit
// permits another asynchronous post after a known transport failure.
std::atomic<bool> transport_connected{false};
bool needs_pointing = false;
volatile std::sig_atomic_t interrupted = 0;
service::client *active = nullptr;
void *callback_context = nullptr;
MaccerHIDInput callback = nullptr;
MaccerHIDMotionNeedsContext motion_context_needed = nullptr;
bool in_callback = false;
bool posted_fn = false;
bool context_free_motion_callback = false;

// The vendor client first queues reports on PQRS's shared dispatcher, then
// sends requests over a separate asynchronous Unix socket. A dispatcher
// progress marker can detect local queue starvation; it is NOT confirmation
// that the daemon or DriverKit received an individual input report.
struct DispatcherProgress {
    struct Fence {
        std::atomic<int64_t> submitted_ns{0};
    };
    struct Drain {
        std::mutex mutex;
        std::condition_variable cv;
        bool processed = false;
    };
    std::shared_ptr<pqrs::dispatcher::dispatcher> dispatcher;
    pqrs::dispatcher::object_id object_id{pqrs::dispatcher::make_new_object_id()};
    std::shared_ptr<Fence> fence{std::make_shared<Fence>()};
    size_t since_marker = 0;
    bool attached = false;
    static constexpr int64_t max_dispatch_delay_ns = 100'000'000; // 100 ms

    static int64_t monotonic_ns() {
        return std::chrono::duration_cast<std::chrono::nanoseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
    }
    bool start() {
        dispatcher = pqrs::dispatcher::extra::get_shared_dispatcher();
        attached = dispatcher && dispatcher->attach(object_id);
        return attached;
    }
    bool healthy() const {
        if (!attached) return false;
        const auto began = fence->submitted_ns.load(std::memory_order_acquire);
        return !began || monotonic_ns() - began <= max_dispatch_delay_ns;
    }
    // Invoke only AFTER all reports in this batch have been queued to the
    // SDK client. A fence inserted by reserve() would precede the final report
    // instead of guaranteeing FIFO progress through it.
    bool observe(size_t reports) {
        if (!reports || !healthy()) return false;
        const auto began = fence->submitted_ns.load(std::memory_order_acquire);
        since_marker += reports;
        if (since_marker < 32 || began) return true;
        since_marker = 0;
        const auto posted_at = monotonic_ns();
        fence->submitted_ns.store(posted_at, std::memory_order_release);
        auto marker = fence;
        if (!dispatcher->enqueue(object_id, [marker, posted_at] {
                if (monotonic_ns() - posted_at > max_dispatch_delay_ns) lost = true;
                marker->submitted_ns.store(0, std::memory_order_release);
            })) {
            fence->submitted_ns.store(0, std::memory_order_release);
            return false;
        }
        return true;
    }
    bool drain_for(std::chrono::milliseconds timeout) {
        if (!attached || !dispatcher) return false;
        auto done = std::make_shared<Drain>();
        if (!dispatcher->enqueue(object_id, [done] {
                {
                    std::lock_guard<std::mutex> lock(done->mutex);
                    done->processed = true;
                }
                done->cv.notify_one();
            })) return false;
        std::unique_lock<std::mutex> lock(done->mutex);
        // This certifies only local shared-dispatcher progress. Socket I/O
        // and DriverKit delivery are separate queues without SDK ACKs.
        return done->cv.wait_for(lock, timeout, [&] { return done->processed; });
    }
    void stop() {
        if (attached) dispatcher->detach(object_id);
        attached = false;
        dispatcher.reset();
        fence->submitted_ns.store(0, std::memory_order_release);
    }
    ~DispatcherProgress() { stop(); }
};
DispatcherProgress *live_dispatcher_progress = nullptr;

// All synthetic report families must be made neutral *before* either device
// is reset or terminated. The pinned SDK queues these calls FIFO on the same
// dispatcher; its async Unix socket layer and DriverKit still have no
// per-report delivery guarantee. Keep this template mock-testable without
// opening a virtual or physical HID device.
template <typename Client>
void queue_neutral_shutdown(Client &client, bool keyboard, bool pointing) {
    if (pointing) client.async_post_report(reports::pointing_input{});
    if (keyboard) {
        client.async_post_report(reports::keyboard_input{});
        client.async_post_report(reports::consumer_input{});
        client.async_post_report(reports::generic_desktop_input{});
        client.async_post_report(reports::apple_vendor_top_case_input{});
    }
    if (pointing) client.async_virtual_hid_pointing_reset();
    if (keyboard) client.async_virtual_hid_keyboard_reset();
    if (pointing) client.async_virtual_hid_pointing_terminate();
    if (keyboard) client.async_virtual_hid_keyboard_terminate();
}

// Keep Fn as an independent Apple top-case report. A newly pressed Fn must
// precede the key chord; its release must follow the keyboard's release.
// The actual pinned client enqueues each call in order on one dispatcher.
// This helper is exercised with a mock client, without HID device access.
template <typename Client>
void queue_keyboard_chord(Client &client, const reports::keyboard_input& report,
                          bool previously_fn, bool next_fn) {
    if (next_fn && !previously_fn) {
        reports::apple_vendor_top_case_input pressed;
        pressed.keys.insert(static_cast<uint16_t>(
            type_safe::get(pqrs::hid::usage::apple_vendor_top_case::keyboard_fn)));
        client.async_post_report(pressed);
    }
    client.async_post_report(report);
    if (!next_fn && previously_fn) {
        client.async_post_report(reports::apple_vendor_top_case_input{});
    }
}

// The pinned SDK accepts async_post_report into an internal dispatcher queue
// and deliberately discards per-report errors; it offers no public backlog,
// acknowledgement or flush operation. Never enqueue input without a finite
// bound. On overload the whole preview fails closed and releases the physical
// devices. This is a submission bound, not an assertion of HID delivery.
struct ReportBudget {
    static constexpr size_t max_total = 24000;
    static constexpr size_t max_window = 256;
    size_t total = 0;
    size_t window = 0;
    std::chrono::steady_clock::time_point began = std::chrono::steady_clock::now();

    bool reserve(size_t amount) {
        const auto now = std::chrono::steady_clock::now();
        if (now - began >= std::chrono::milliseconds(100)) { began = now; window = 0; }
        if (amount == 0 || amount > max_window - window || amount > max_total - total ||
            (live_dispatcher_progress && !live_dispatcher_progress->healthy())) {
            lost = true;
            return false;
        }
        window += amount;
        total += amount;
        return true;
    }
};
ReportBudget report_budget;

bool reports_submitted(size_t amount) {
    // The report(s) have already entered the SDK's FIFO dispatcher queue.
    // Fail closed on local queue latency, without claiming daemon delivery.
    if (live_dispatcher_progress && !live_dispatcher_progress->observe(amount)) {
        lost = true;
        return false;
    }
    return !lost.load();
}

bool protected_foreground(NSString *bundle) {
    return !bundle.length || [@[@"com.websterwh.maccer", @"com.apple.systempreferences", @"com.apple.SecurityAgent",
             @"com.apple.loginwindow", @"com.apple.CoreServicesUIAgent",
             @"com.apple.UserNotificationCenter"] containsObject:bundle];
}

// Every event which can make or change a remapping decision checks the
// foreground application live. Only plain X/Y motion without any synthetic
// held state uses the previous context until the next 50ms tick.
struct ForegroundContext {
    pid_t pid = -1;
    NSString *__strong identifier = nil;
    NSString *__strong path = nil;
    std::chrono::steady_clock::time_point checked = std::chrono::steady_clock::time_point::min();
    bool read(NSString **bundle, NSString **bundle_path, bool refresh = false, bool allow_cached = false) {
        const auto now = std::chrono::steady_clock::now();
        if (allow_cached && pid > 0 && identifier.length && now - checked < std::chrono::milliseconds(50)) {
            *bundle = identifier;
            *bundle_path = path;
            return true;
        }
        checked = now;
        NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
        NSString *current = app.bundleIdentifier;
        if (protected_foreground(current) || app.processIdentifier <= 0) {
            pid = -1;
            identifier = nil;
            path = nil;
            return false;
        }
        if (refresh || pid != app.processIdentifier || ![current isEqualToString:identifier]) {
            pid = app.processIdentifier;
            identifier = [current copy];
            path = [app.bundleURL.path copy];
        }
        *bundle = identifier;
        *bundle_path = path;
        return true;
    }
};
ForegroundContext foreground;

// The selected registry ID identifies one IOHID service, not a stable
// hardware descriptor or USB port. Capture both, read-only, and reject a
// changed/replaced interface instead of assuming the original routing is
// still lossless. This is provenance *consistency*, not device attestation:
// vendor/product strings and even USB descriptors can be spoofed.
struct PhysicalDeviceEvidence {
    uint64_t registry = 0;
    uint32_t vendor = 0, product = 0, version = 0, location = 0;
    std::string service_path;
    std::vector<uint8_t> report_descriptor;

    bool operator==(const PhysicalDeviceEvidence&) const = default;

    bool known_opaque_k4() const {
        // Verified K4 v1 USB signature. Apple's VID/PID is also reused by
        // other models, so this conservative exclusion is NOT a decoder.
        // No 0xFF/0x03 scalar or report-ID-5 vendor data is discarded.
        return vendor == 0x05ac && product == 0x024f && version == 0x0107;
    }
};
std::optional<PhysicalDeviceEvidence> read_physical_evidence(IOHIDDeviceRef device);

// The report descriptor is immutable evidence of available reports, but it
// does not prove the provenance of a delivered IOHIDValue. Bind each accepted
// input cookie to its complete decoded report identity. Do not accept another
// element with the same usage from a different report, parent collection or
// HID element generation.
struct ElementProvenance {
    IOHIDElementCookie cookie = 0;
    IOHIDElementCookie parent_cookie = 0;
    uint32_t type = 0;
    uint32_t report_id = 0;
    uint32_t report_size = 0;
    uint32_t report_count = 0;
    uint32_t usage_page = 0;
    uint32_t usage = 0;
    int64_t logical_min = 0;
    int64_t logical_max = 0;
    bool relative = false;
    bool array = false;
    int32_t route = 0;
    bool ignored_raw_array_slot = false;
    bool reserved_rollover_usage = false;

    bool operator==(const ElementProvenance&) const = default;
};
using ElementInventory = std::map<IOHIDElementCookie, ElementProvenance>;
std::optional<ElementInventory> read_element_inventory(IOHIDDeviceRef device);
std::optional<ElementProvenance> describe_input_element(IOHIDElementRef element);
const ElementProvenance* admitted_element(const ElementInventory& original,
                                          const ElementProvenance& incoming) {
    auto entry = original.find(incoming.cookie);
    return entry != original.end() && entry->second == incoming ?
           &entry->second : nullptr;
}

struct Device {
    uint64_t id;
    IOHIDDeviceRef ref;
    std::optional<PhysicalDeviceEvidence> evidence;
    std::optional<ElementInventory> elements;
    bool seized = false;
    bool scheduled = false;
    Device(uint64_t value, IOHIDDeviceRef device): id(value), ref(device) {}
    Device(const Device&) = delete;
    Device& operator=(const Device&) = delete;
    bool capture() {
        evidence = read_physical_evidence(ref);
        elements = read_element_inventory(ref);
        return evidence && evidence->registry == id && !evidence->known_opaque_k4() &&
               elements && !elements->empty();
    }
    bool unchanged() const {
        return evidence && elements && read_physical_evidence(ref) == evidence &&
               read_element_inventory(ref) == elements;
    }
    const ElementProvenance* approved_element(IOHIDElementRef element) const {
        if (!element || IOHIDElementGetDevice(element) != ref || !elements) return nullptr;
        auto description = describe_input_element(element);
        return description ? admitted_element(*elements, *description) : nullptr;
    }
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
    if ((!IOHIDDeviceConformsTo(d, kHIDPage_GenericDesktop, kHIDUsage_GD_Keyboard) &&
         !IOHIDDeviceConformsTo(d, kHIDPage_GenericDesktop, kHIDUsage_GD_Mouse)) ||
        !string_is(d, CFSTR("Transport"), CFSTR("USB")) ||
        is_true(d, CFSTR("Built-In")) || is_true(d, CFSTR("VirtualHIDDevice"))) return false;
    return registry_id(d) != 0;
}
std::optional<uint32_t> unsigned_device_property(IOHIDDeviceRef device, CFStringRef key) {
    CFTypeRef value = IOHIDDeviceGetProperty(device, key);
    if (!value || CFGetTypeID(value) != CFNumberGetTypeID()) return std::nullopt;
    int64_t parsed = -1;
    if (!CFNumberGetValue(static_cast<CFNumberRef>(value), kCFNumberSInt64Type, &parsed) ||
        parsed < 0 || parsed > UINT32_MAX) return std::nullopt;
    return static_cast<uint32_t>(parsed);
}
std::optional<PhysicalDeviceEvidence> read_physical_evidence(IOHIDDeviceRef device) {
    if (!device || !eligible(device)) return std::nullopt;
    auto vendor = unsigned_device_property(device, CFSTR("VendorID"));
    auto product = unsigned_device_property(device, CFSTR("ProductID"));
    auto version = unsigned_device_property(device, CFSTR("VersionNumber"));
    auto location = unsigned_device_property(device, CFSTR("LocationID"));
    CFTypeRef bytes = IOHIDDeviceGetProperty(device, CFSTR("ReportDescriptor"));
    if (!vendor || !product || !version || !location ||
        !bytes || CFGetTypeID(bytes) != CFDataGetTypeID()) return std::nullopt;
    auto descriptor = static_cast<CFDataRef>(bytes);
    const auto length = CFDataGetLength(descriptor);
    // Refuse missing or huge descriptors instead of hashing unbounded input.
    if (length <= 0 || length > 8192) return std::nullopt;
    auto service = IOHIDDeviceGetService(device);
    if (!service) return std::nullopt;
    io_string_t path {};
    if (IORegistryEntryGetPath(service, kIOServicePlane, path) != KERN_SUCCESS ||
        path[0] == '\0') return std::nullopt;
    PhysicalDeviceEvidence evidence;
    evidence.registry = registry_id(device);
    evidence.vendor = *vendor;
    evidence.product = *product;
    evidence.version = *version;
    evidence.location = *location;
    evidence.service_path = path;
    evidence.report_descriptor.assign(CFDataGetBytePtr(descriptor),
                                      CFDataGetBytePtr(descriptor) + length);
    return evidence;
}
// IOHID exposes array selectors both as raw slots (usage UINT32_MAX)
// and as decoded, individual binary usages. Only the latter are forwarded.
// Rollover/error usages must still abort on activation.
bool array_slot(IOHIDElementRef e) {
    auto page = IOHIDElementGetUsagePage(e);
    auto max = IOHIDElementGetLogicalMax(e);
    return IOHIDElementIsArray(e) && IOHIDElementGetUsage(e) == UINT32_MAX &&
           !IOHIDElementIsRelative(e) && IOHIDElementGetLogicalMin(e) == 0 &&
           ((page == 7 && max <= 255) || (page == 12 && max <= 768));
}
bool reserved_keyboard(IOHIDElementRef e) {
    return IOHIDElementGetUsagePage(e) == 7 && IOHIDElementGetUsage(e) < 4 &&
           !IOHIDElementIsRelative(e) && IOHIDElementGetLogicalMin(e) == 0 &&
           IOHIDElementGetLogicalMax(e) == 1;
}
int32_t route_for(IOHIDElementRef e) {
    return maccer_hid_classify(IOHIDElementGetUsagePage(e), IOHIDElementGetUsage(e),
        IOHIDElementIsRelative(e), IOHIDElementGetLogicalMin(e), IOHIDElementGetLogicalMax(e));
}
std::optional<ElementProvenance> describe_input_element(IOHIDElementRef element) {
    if (!element) return std::nullopt;
    const auto type = IOHIDElementGetType(element);
    if (type < kIOHIDElementTypeInput_Misc ||
        type > kIOHIDElementTypeInput_ScanCodes) return std::nullopt;
    ElementProvenance value;
    value.cookie = IOHIDElementGetCookie(element);
    auto parent = IOHIDElementGetParent(element);
    value.parent_cookie = parent ? IOHIDElementGetCookie(parent) : 0;
    value.type = static_cast<uint32_t>(type);
    value.report_id = IOHIDElementGetReportID(element);
    value.report_size = IOHIDElementGetReportSize(element);
    value.report_count = IOHIDElementGetReportCount(element);
    value.usage_page = IOHIDElementGetUsagePage(element);
    value.usage = IOHIDElementGetUsage(element);
    value.logical_min = IOHIDElementGetLogicalMin(element);
    value.logical_max = IOHIDElementGetLogicalMax(element);
    value.relative = IOHIDElementIsRelative(element);
    value.array = IOHIDElementIsArray(element);
    value.ignored_raw_array_slot = array_slot(element);
    value.reserved_rollover_usage = reserved_keyboard(element);
    value.route = !value.ignored_raw_array_slot && !value.reserved_rollover_usage ?
        route_for(element) : 0;
    return value;
}
std::optional<ElementInventory> read_element_inventory(IOHIDDeviceRef device) {
    if (!device) return std::nullopt;
    CFArrayRef elements = IOHIDDeviceCopyMatchingElements(device, nullptr, kIOHIDOptionsTypeNone);
    if (!elements) return std::nullopt;
    // Protect against malformed descriptors with huge synthesized arrays.
    // A genuine keyboard may expose up to ~1,000 decoded input usages.
    constexpr CFIndex max_elements = 2048;
    ElementInventory inventory;
    bool valid = CFArrayGetCount(elements) > 0 && CFArrayGetCount(elements) <= max_elements;
    for (CFIndex i=0; valid && i<CFArrayGetCount(elements); ++i) {
        auto element = static_cast<IOHIDElementRef>(const_cast<void*>(CFArrayGetValueAtIndex(elements, i)));
        const auto type = IOHIDElementGetType(element);
        if (type < kIOHIDElementTypeInput_Misc ||
            type > kIOHIDElementTypeInput_ScanCodes) continue;
        auto item = describe_input_element(element);
        valid = item && item->cookie != 0 && IOHIDElementGetDevice(element) == device &&
                (item->ignored_raw_array_slot || item->reserved_rollover_usage || item->route != 0) &&
                inventory.emplace(item->cookie, *item).second;
    }
    CFRelease(elements);
    return valid && !inventory.empty() ? std::optional<ElementInventory>(std::move(inventory)) :
                                         std::nullopt;
}
bool supported_interface(IOHIDDeviceRef device, bool *pointing = nullptr, bool *keyboard_present = nullptr);

IOHIDDeviceRef find_device(uint64_t wanted, bool list, std::set<uint64_t> *inventory = nullptr) {
    IOHIDManagerRef manager = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    if (!manager) return nullptr;
    NSDictionary *match = @{ @kIOHIDDeviceUsagePageKey: @(kHIDPage_GenericDesktop),
                             @kIOHIDDeviceUsageKey: @(kHIDUsage_GD_Keyboard) };
    NSDictionary *mouseMatch = @{ @kIOHIDDeviceUsagePageKey: @(kHIDPage_GenericDesktop),
                                  @kIOHIDDeviceUsageKey: @(kHIDUsage_GD_Mouse) };
    IOHIDManagerSetDeviceMatchingMultiple(manager, (__bridge CFArrayRef)@[match, mouseMatch]);
    // Copy the currently matched devices without opening their input streams.
    CFSetRef devices = IOHIDManagerCopyDevices(manager);
    IOHIDDeviceRef selected = nullptr;
    if (devices) {
        NSSet *set = (__bridge NSSet *)devices;
        for (id object in set) {
            IOHIDDeviceRef device = (__bridge IOHIDDeviceRef)object;
            if (!eligible(device)) continue;
            uint64_t id = registry_id(device);
            if (inventory) inventory->insert(id);
            if (list) {
                if (!supported_interface(device)) continue;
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
bool supported_interface(IOHIDDeviceRef device, bool *pointing, bool *keyboard_present) {
    const auto evidence = read_physical_evidence(device);
    if (!evidence || evidence->known_opaque_k4()) return false;
    auto elements = read_element_inventory(device);
    if (!elements) return false;
    bool keyboard = false, pointer = false;
    for (auto const &[cookie, element] : *elements) {
        keyboard |= element.route == 1;
        pointer |= element.route >= 4;
    }
    if (pointing) *pointing = pointer;
    if (keyboard_present) *keyboard_present = keyboard;
    return keyboard || pointer;
}
bool no_keys_down(IOHIDDeviceRef device) {
    CFArrayRef elements = IOHIDDeviceCopyMatchingElements(device, nullptr, kIOHIDOptionsTypeNone);
    if (!elements) return false;
    bool result = true;
    for (CFIndex i=0; i<CFArrayGetCount(elements); ++i) {
        auto element = (IOHIDElementRef)CFArrayGetValueAtIndex(elements, i);
        const auto type = IOHIDElementGetType(element);
        if (type < kIOHIDElementTypeInput_Misc || type > kIOHIDElementTypeInput_ScanCodes ||
            IOHIDElementIsRelative(element) || array_slot(element)) continue;
        IOHIDValueRef value = nullptr;
        if (IOHIDDeviceGetValue(device, element, &value) != kIOReturnSuccess || !value || IOHIDValueGetIntegerValue(value) != 0) {
            result = false;
            break;
        }
    }
    CFRelease(elements);
    return result;
}
bool session_matches(CFDictionaryRef session, uid_t uid) {
    if (!session || !uid) return false;
    auto locked = CFDictionaryGetValue(session, CFSTR("CGSSessionScreenIsLocked"));
    if (locked && locked != kCFBooleanFalse) return false;
    auto on_console = CFDictionaryGetValue(session, kCGSessionOnConsoleKey);
    auto logged_in = CFDictionaryGetValue(session, kCGSessionLoginDoneKey);
    auto session_uid = CFDictionaryGetValue(session, kCGSessionUserIDKey);
    int32_t graphical_uid = -1;
    return on_console == kCFBooleanTrue && logged_in == kCFBooleanTrue && session_uid &&
        CFGetTypeID(session_uid) == CFNumberGetTypeID() &&
        CFNumberGetValue(static_cast<CFNumberRef>(session_uid), kCFNumberSInt32Type, &graphical_uid) &&
        graphical_uid == static_cast<int32_t>(uid);
}

bool console_matches(uid_t uid) {
    auto session = CGSessionCopyCurrentDictionary();
    if (!session) return false;
    bool valid = session_matches(session, uid);
    CFRelease(session);
    return valid;
}

bool input_session_matches(uid_t uid, au_asid_t audit) {
    static const auto root = IORegistryGetRootEntry(kIOMainPortDefault);
    if (!root || audit <= 0) return false;
    auto property = IORegistryEntryCreateCFProperty(root, CFSTR("IOConsoleUsers"), kCFAllocatorDefault, 0);
    if (!property) return false;
    auto users = static_cast<CFArrayRef>(property);
    bool ok = CFGetTypeID(property) == CFArrayGetTypeID() && CFArrayGetCount(users) <= 64;
    bool found = false;
    for (CFIndex i = 0; ok && i < CFArrayGetCount(users); ++i) {
        auto row = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(users, i));
        if (!row || CFGetTypeID(row) != CFDictionaryGetTypeID()) { ok = false; break; }
        if (CFDictionaryGetValue(row, kCGSessionOnConsoleKey) == kCFBooleanFalse) continue;
        auto id = static_cast<CFNumberRef>(CFDictionaryGetValue(row, CFSTR("kCGSSessionAuditIDKey")));
        int32_t value = -1;
        ok = !found && session_matches(row, uid) && id && CFGetTypeID(id) == CFNumberGetTypeID() &&
            CFNumberGetValue(id, kCFNumberSInt32Type, &value) && value == audit;
        found = true;
    }
    CFRelease(property);
    return ok && found;
}

bool gui_console_authorized() {
    // Sudo must inherit the actively logged-in user's audit/WindowServer
    // session. Console UID alone would admit a helper from a different login.
    uid_t uid = 0;
    CFStringRef user = SCDynamicStoreCopyConsoleUser(nullptr, &uid, nullptr);
    if (!user) return false;
    CFRelease(user);
    const char *sudo_uid = getenv("SUDO_UID");
    if (!sudo_uid || uid == 0 || std::to_string(uid) != sudo_uid) return false;
    auditinfo_addr_t audit {};
    if (getaudit_addr(&audit, sizeof(audit)) != 0 || audit.ai_asid <= 0) return false;
    bool valid = console_matches(uid) && input_session_matches(uid, audit.ai_asid);
    return valid && !secure_input_active_or_unknown() &&
           NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier.length > 0;
}
struct BackendLease {
    int fd = -1;
    uid_t owner = 0;
    dev_t device = 0;
    ino_t inode = 0;
    std::string path;
    bool acquire() {
        uid_t uid = 0;
        CFStringRef user = SCDynamicStoreCopyConsoleUser(nullptr, &uid, nullptr);
        if (!user) return false;
        CFRelease(user);
        if (uid == 0) return false;
        auto *account = getpwuid(uid);
        if (!account || !account->pw_dir) return false;
        path = std::string(account->pw_dir) + "/Library/Application Support/Maccer/backend.lock";
        fd = open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
        if (fd < 0) return false;
        struct stat info {}, named {};
        if (fstat(fd, &info) != 0 || info.st_uid != uid || !S_ISREG(info.st_mode) || info.st_nlink != 1 ||
            (info.st_mode & 0777) != 0600 || lstat(path.c_str(), &named) != 0 ||
            named.st_dev != info.st_dev || named.st_ino != info.st_ino ||
            flock(fd, LOCK_EX | LOCK_NB) != 0) {
            close(fd); fd = -1; return false;
        }
        owner = uid;
        device = info.st_dev;
        inode = info.st_ino;
        return valid();
    }
    bool valid() const {
        if (fd < 0) return false;
        struct stat info {}, named {};
        return fstat(fd, &info) == 0 && lstat(path.c_str(), &named) == 0 &&
            S_ISREG(info.st_mode) && info.st_uid == owner && info.st_nlink == 1 &&
            (info.st_mode & 0777) == 0600 && info.st_dev == device &&
            info.st_ino == inode && named.st_dev == device && named.st_ino == inode;
    }
    ~BackendLease() { if (fd >= 0) close(fd); }
};

bool decimal_number(const std::string &value, uint64_t &number) {
    if (value.empty()) return false;
    number = 0;
    for (char c : value) {
        if (c < '0' || c > '9') return false;
        const auto digit = static_cast<unsigned>(c - '0');
        if (number > (std::numeric_limits<uint64_t>::max() - digit) / 10) return false;
        number = number * 10 + digit;
    }
    return true;
}
bool sha256_hex(const std::string &value) {
    if (value.size() != 64) return false;
    for (char c : value) if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
    return true;
}

bool bundled_app_process(pid_t app_pid) {
    // The root helper and GUI app must be members of the same installed
    // bundle. A user process cannot stand in for Maccer merely by holding a
    // POSIX file lock and claiming its own PID in the permit record.
    char helper_path[PROC_PIDPATHINFO_MAXSIZE] {};
    char application_path[PROC_PIDPATHINFO_MAXSIZE] {};
    if (proc_pidpath(getpid(), helper_path, sizeof(helper_path)) <= 0 ||
        proc_pidpath(app_pid, application_path, sizeof(application_path)) <= 0) return false;
    const std::filesystem::path helper(helper_path);
    if (helper.filename() != "MaccerHIDPilot" ||
        helper.parent_path().filename() != "Helpers" ||
        helper.parent_path().parent_path().filename() != "Contents") return false;
    const auto expected = helper.parent_path().parent_path() / "MacOS" / "Maccer";
    std::error_code error;
    return std::filesystem::equivalent(expected, application_path, error) && !error;
}

// A record-lock holder PID alone is insufficient: its original owner might
// exit and a different process eventually reuse that number. Bind the helper
// to the original unprivileged GUI process *generation* using kernel process
// birth time, and recheck on every permit validity query. No proc_pidinfo
// visibility across UIDs is needed for this kernel identity lookup.
struct ProcessGeneration {
    pid_t pid;
    uid_t uid;
    int64_t start_seconds;
    int32_t start_microseconds;

    static std::optional<ProcessGeneration> capture(pid_t pid, uid_t uid) {
        if (pid <= 0 || uid == 0) return std::nullopt;
        struct kinfo_proc process {};
        size_t length = sizeof(process);
        int mib[] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, pid };
        if (sysctl(mib, 4, &process, &length, nullptr, 0) != 0 ||
            length != sizeof(process) || process.kp_proc.p_pid != pid ||
            process.kp_proc.p_stat == SZOMB ||
            process.kp_eproc.e_ucred.cr_uid != uid ||
            process.kp_eproc.e_pcred.p_ruid != uid ||
            process.kp_proc.p_starttime.tv_sec <= 0) return std::nullopt;
        return ProcessGeneration{pid, uid,
                                 process.kp_proc.p_starttime.tv_sec,
                                 static_cast<int32_t>(process.kp_proc.p_starttime.tv_usec)};
    }

    bool still_current() const {
        const auto now = capture(pid, uid);
        return now && now->start_seconds == start_seconds &&
               now->start_microseconds == start_microseconds;
    }
};

// The app locks the entire permit with a POSIX record lock, which identifies
// its owning PID via F_GETLK. A token file locked by another user process is
// insufficient. The separate flock serializes the helper's one-time claim.
struct SessionPermit {
    int fd = -1;
    uid_t owner_uid = 0;
    pid_t app_pid = -1;
    uint64_t expiry = 0;
    pid_t helper_pid = -1;
    au_asid_t audit_session = -1;
    dev_t device = 0;
    ino_t inode = 0;
    std::string path;
    std::string claimed_record;
    std::optional<ProcessGeneration> app_generation;

    bool owner_lock_valid() const {
        struct flock owner {};
        owner.l_type = F_WRLCK;
        owner.l_whence = SEEK_SET;
        return fcntl(fd, F_GETLK, &owner) == 0 && owner.l_type == F_WRLCK &&
            owner.l_pid == app_pid;
    }
    bool valid() const {
        if (fd < 0 || !owner_lock_valid() ||
            !app_generation || !app_generation->still_current()) return false;
        struct stat info {}, named {};
        if (fstat(fd, &info) != 0 || lstat(path.c_str(), &named) != 0 ||
            info.st_uid != owner_uid || !S_ISREG(info.st_mode) ||
            (info.st_mode & 0777) != 0600 ||
            info.st_dev != device || info.st_ino != inode || info.st_nlink != 1 ||
            named.st_dev != device || named.st_ino != inode ||
            info.st_size != static_cast<off_t>(claimed_record.size())) return false;
        char bytes[512] {};
        if (claimed_record.size() >= sizeof(bytes) ||
            pread(fd, bytes, claimed_record.size(), 0) != static_cast<ssize_t>(claimed_record.size()) ||
            std::memcmp(bytes, claimed_record.data(), claimed_record.size()) != 0) return false;
        const auto now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        return now != 0 && now < expiry;
    }
    bool claim() {
        // Claim after backend exclusivity, before device/driver preflight,
        // so a failed attempt is consumed and the app can recover promptly.
        // No input can be seized by a helper that has not committed its own
        // PID to the original session permit inode.
        if (fd < 0 || helper_pid > 0 || claimed_record.empty() ||
            claimed_record[0] != '0' || !valid()) return false;
        helper_pid = getpid();
        if (helper_pid <= 0) return false;
        char digits[11] {};
        if (std::snprintf(digits, sizeof(digits), "%010d", helper_pid) != 10) return false;
        const auto pid_offset = static_cast<off_t>(claimed_record.size() - 11);
        if (pwrite(fd, digits, 10, pid_offset) != 10) return false;
        claimed_record.replace(claimed_record.size() - 11, 10, digits);
        if (!owner_lock_valid()) return false;
        const char consumed = '1';
        if (pwrite(fd, &consumed, 1, 0) != 1) return false;
        claimed_record[0] = consumed;
        return valid();
    }
    bool open_for(const char *token, const uint64_t *wanted, size_t count,
                  const char *rules_path_digest, const char *rules_data_digest,
                  const char *scope_digest) {
        if (!token || std::strlen(token) != 36) return false;
        for (size_t i=0; i<36; ++i) {
            const char c = token[i];
            const bool dash = i == 8 || i == 13 || i == 18 || i == 23;
            if (dash ? c != '-' : !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
        }
        if (!wanted || count == 0 || count > 4 || !rules_path_digest || !rules_data_digest ||
            !scope_digest || !sha256_hex(rules_path_digest) || !sha256_hex(rules_data_digest) ||
            !sha256_hex(scope_digest)) return false;
        uid_t uid = 0;
        CFStringRef user = SCDynamicStoreCopyConsoleUser(nullptr, &uid, nullptr);
        if (!user) return false;
        CFRelease(user);
        auto *account = uid ? getpwuid(uid) : nullptr;
        if (!account || !account->pw_dir) return false;
        owner_uid = uid;
        path = std::string(account->pw_dir) + "/Library/Application Support/Maccer/hid-session-" + token + ".lock";
        fd = open(path.c_str(), O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
        if (fd < 0) return false;
        struct stat info {}, named {};
        if (fstat(fd, &info) != 0 || info.st_uid != uid || !S_ISREG(info.st_mode) ||
            info.st_nlink != 1 || info.st_size < 150 || info.st_size >= 512 ||
            (info.st_mode & 0777) != 0600 || lstat(path.c_str(), &named) != 0 ||
            named.st_dev != info.st_dev || named.st_ino != info.st_ino ||
            flock(fd, LOCK_EX | LOCK_NB) != 0) return false;
        device = info.st_dev;
        inode = info.st_ino;
        std::string record(static_cast<size_t>(info.st_size), '\0');
        if (pread(fd, record.data(), record.size(), 0) != static_cast<ssize_t>(record.size()) ||
            record.back() != '\n' || record.find('\n') != record.size() - 1) return false;
        record.pop_back();
        std::vector<std::string> fields;
        size_t previous = 0;
        for (size_t i = 0; i <= record.size(); ++i) {
            if (i == record.size() || record[i] == '|') {
                fields.emplace_back(record.substr(previous, i - previous));
                previous = i + 1;
            }
        }
        if (fields.size() != 11 || fields[0] != "0" || fields[1] != "maccer-hid-v3" ||
            !sha256_hex(fields[7]) || !sha256_hex(fields[8]) || !sha256_hex(fields[9]) ||
            fields[7] != rules_path_digest || fields[8] != rules_data_digest ||
            fields[9] != scope_digest || fields[10] != "0000000000") return false;
        uint64_t claimed_uid = 0, claimed_pid = 0, claimed_session = 0;
        if (!decimal_number(fields[2], claimed_uid) || claimed_uid != uid ||
            !decimal_number(fields[3], claimed_pid) || claimed_pid == 0 || claimed_pid > INT32_MAX ||
            !decimal_number(fields[4], claimed_session) || claimed_session == 0 ||
            claimed_session > INT32_MAX || !decimal_number(fields[5], expiry)) return false;
        app_pid = static_cast<pid_t>(claimed_pid);
        audit_session = static_cast<au_asid_t>(claimed_session);
        app_generation = ProcessGeneration::capture(app_pid, uid);
        if (!app_generation) return false;
        std::vector<uint64_t> requested(wanted, wanted + count);
        std::sort(requested.begin(), requested.end());
        std::string ids;
        for (auto id : requested) {
            if (!id) return false;
            if (!ids.empty()) ids += ',';
            ids += std::to_string(id);
        }
        if (ids != fields[6] || !owner_lock_valid()) return false;
        struct proc_bsdinfo process {};
        if (proc_pidinfo(app_pid, PROC_PIDTBSDINFO, 0, &process, sizeof(process)) != sizeof(process) ||
            process.pbi_uid != uid || !bundled_app_process(app_pid)) return false;
        auditinfo_addr_t audit {};
        if (getaudit_addr(&audit, sizeof(audit)) != 0 || audit.ai_asid != audit_session) return false;
        // Inspection authenticates the live app PID, without consuming a
        // permit that may subsequently fail device/driver preflight.
        claimed_record = record + "\n";
        return valid();
    }
    ~SessionPermit() { if (fd >= 0) close(fd); }
};

SessionPermit *live_permit = nullptr;
BackendLease *live_lease = nullptr;
std::chrono::steady_clock::time_point last_motion_permit_check =
    std::chrono::steady_clock::time_point{};
uint32_t last_pointer_buttons = 0;

// Guard the whole operation, including foreground lookup and callbacks
// nested by OS IPC. Never let a nested value replace the outer deadline.
struct RoutingWindow {
    using Clock = std::chrono::steady_clock;
    Clock::time_point deadline {};
    bool busy = false;
    bool begin(Clock::time_point now) {
        if (busy) return false;
        busy = true;
        deadline = now + std::chrono::milliseconds(100);
        return true;
    }
    bool fresh(Clock::time_point now) const { return busy && now < deadline; }
};
RoutingWindow routing;
struct RoutingScope {
    bool entered = routing.begin(RoutingWindow::Clock::now());
    ~RoutingScope() { if (entered) routing.busy = false; }
    bool valid() const { return entered && routing.fresh(RoutingWindow::Clock::now()); }
};

bool output_still_authorized(bool plain_motion) {
    if (!live_permit || !live_lease) { lost = true; return false; }
    const auto now = std::chrono::steady_clock::now();
    // Exact record-lock/inode checks on every keyboard, consumer, system
    // control or pointer-button change. Only state-free relative motion may
    // amortize those syscalls, and never for more than 10 milliseconds.
    if (!plain_motion || now - last_motion_permit_check >= std::chrono::milliseconds(10)) {
        if (!live_permit->valid() || !live_lease->valid() || !input_session_matches(live_permit->owner_uid, live_permit->audit_session)) { lost = true; return false; }
        last_motion_permit_check = now;
    }
    if (interrupted || lost || !routing.fresh(RoutingWindow::Clock::now())) { lost = true; return false; }
    return true;
}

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
    RoutingScope operation;
    if (!operation.entered) { lost = true; return; }
    auto *device = static_cast<Device *>(device_context);
    if (!device || result != kIOReturnSuccess || !value || !ready ||
        !transport_connected || failed || lost || interrupted ||
        secure_input_active_or_unknown()) { lost = true; return; }
    IOHIDElementRef element = IOHIDValueGetElement(value);
    // A callback may only name an element from the precise selected IOHID
    // instance. A reused/foreign device or stale registry generation must
    // never feed the remapping state machine.
    const auto *approved = device->approved_element(element);
    if (!approved) {
        lost = true;
        return;
    }
    const auto usage = approved->usage;
    const auto v = IOHIDValueGetIntegerValue(value);
    if (approved->ignored_raw_array_slot) return;
    if (approved->reserved_rollover_usage) {
        if (usage != 0 && v != 0) lost = true;
        return;
    }
    const auto route = approved->route;
    if (!route || usage > 0xffff ||
        (route <= 4 ? (v != 0 && v != 1) : (v < -127 || v > 127))) { lost = true; return; }
    @autoreleasepool {
        NSString *bundle = nil, *path = nil;
        // In protected system UI, release all devices rather than relying on
        // a remapping decision made in an administrator process.
        const bool plain_motion = (route == 5 || route == 6) && motion_context_needed &&
            !motion_context_needed(callback_context);
        // A pass-through input may generate no output reports, so it must
        // still observe permit/backend revocation before entering the Swift
        // router. Only entirely stateless relative motion may use the
        // existing <=10ms cached ownership check.
        if (!output_still_authorized(plain_motion)) return;
        if (!foreground.read(&bundle, &path, false, plain_motion) || secure_input_active_or_unknown() || lost || interrupted || !operation.valid()) { lost = true; return; }
        context_free_motion_callback = plain_motion;
        in_callback = true;
        callback(callback_context, device->id, route, (uint16_t)usage, v, bundle.UTF8String, path.UTF8String, (CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState) & kCGEventFlagMaskAlphaShift) != 0, foreground.pid);
        in_callback = false;
        context_free_motion_callback = false;
        // The GUI broker has an 80ms request deadline. A slower synchronous
        // callback cannot safely keep a seized physical device responsive.
        if (secure_input_active_or_unknown() || !operation.valid()) lost = true;
    }
}
}

int maccer_hid_list(void) {
    @autoreleasepool { find_device(0, true); }
    return 0;
}

int32_t maccer_hid_permit_owner_pid(const uint64_t *wanted, size_t count,
                                    const char *session_token, const char *rules_path_digest,
                                    const char *rules_data_digest, const char *scope_digest) {
    @autoreleasepool {
        if (geteuid() != 0 || !gui_console_authorized()) return 0;
        SessionPermit permit;
        return permit.open_for(session_token, wanted, count, rules_path_digest,
                               rules_data_digest, scope_digest) ? permit.app_pid : 0;
    }
}

void maccer_hid_abort(void) { lost = true; }

bool maccer_hid_post(uint8_t modifiers, const uint16_t *keys, size_t count, bool fn) {
    if (!in_callback || !active || !ready || !transport_connected || failed || lost ||
        secure_input_active_or_unknown() ||
        !output_still_authorized(false) || count > 32 || (count && !keys)) { lost = true; return false; }
    reports::keyboard_input report;
    for (unsigned bit = 0; bit < 8; ++bit) {
        if (modifiers & (1u << bit)) report.modifiers.insert(static_cast<reports::modifier>(1u << bit));
    }
    for (size_t i=0; i<count; ++i) {
        if (keys[i] < 4 || (keys[i] >= 224 && keys[i] <= 231)) { lost = true; return false; }
        report.keys.insert(keys[i]);
    }
    const size_t submissions = 1 + (fn && !posted_fn ? 1 : 0) + (!fn && posted_fn ? 1 : 0);
    if (!report_budget.reserve(submissions)) return false;
    queue_keyboard_chord(*active, report, posted_fn, fn);
    posted_fn = fn;
    return reports_submitted(submissions);
}

bool maccer_hid_post_aux(int32_t route, const uint16_t *keys, size_t count) {
    if (!in_callback || !active || !ready || !transport_connected || failed || lost ||
        secure_input_active_or_unknown() ||
        !output_still_authorized(false) || count > 32 || (count && !keys)) { lost = true; return false; }
    if (route == 2) {
        reports::consumer_input report;
        for (size_t i=0; i<count; ++i) {
            if (!keys[i] || keys[i] > 768) { lost = true; return false; }
            report.keys.insert(keys[i]);
        }
        if (!report_budget.reserve(1)) return false;
        active->async_post_report(report);
    } else if (route == 3) {
        reports::generic_desktop_input report;
        for (size_t i=0; i<count; ++i) {
            if (keys[i] < 0x81 || keys[i] > 0x83) { lost = true; return false; }
            report.keys.insert(keys[i]);
        }
        if (!report_budget.reserve(1)) return false;
        active->async_post_report(report);
    } else { lost = true; return false; }
    return reports_submitted(1);
}
bool maccer_hid_post_pointer(uint32_t buttons, int8_t x, int8_t y, int8_t wheel, int8_t pan) {
    if (!in_callback || !active || !ready || !pointing_ready || !transport_connected ||
        failed || lost ||
        secure_input_active_or_unknown() ||
        !output_still_authorized(context_free_motion_callback && buttons == 0 &&
                                 last_pointer_buttons == 0 &&
                                 (x != 0 || y != 0) && wheel == 0 && pan == 0)) {
        lost = true; return false;
    }
    if (!report_budget.reserve(1)) return false;
    reports::pointing_input report;
    for (unsigned bit=0; bit<32; ++bit) if (buttons & (1u << bit)) report.buttons.insert(bit+1);
    report.x = static_cast<uint8_t>(x);
    report.y = static_cast<uint8_t>(y);
    report.vertical_wheel = static_cast<uint8_t>(wheel);
    report.horizontal_wheel = static_cast<uint8_t>(pan);
    active->async_post_report(report);
    last_pointer_buttons = buttons;
    return reports_submitted(1);
}

int maccer_hid_run(const uint64_t *wanted, size_t count, const char *session_token,
                   const char *rules_path_digest, const char *rules_data_digest, const char *scope_digest,
                   void *context, MaccerHIDInput input, MaccerHIDTick tick,
                   MaccerHIDMotionNeedsContext motion_needs_context, MaccerHIDAuthorizeStart authorize_start) {
    @autoreleasepool {
        if (geteuid() != 0 || !gui_console_authorized()) {
            std::fprintf(stderr, "The preview requires explicit administrator approval in the active graphical session.\n");
            return 3;
        }
        // Covers authorization, broker handshake and device discovery as well
        // as input capture. Even if a startup kernel call blocks, close all
        // physical device handles by process exit within the 25s hard bound.
        HardDeadline watchdog;
        SessionPermit permit;
        if (!permit.open_for(session_token, wanted, count, rules_path_digest, rules_data_digest, scope_digest)) {
            std::fprintf(stderr, "No live Maccer session authorization for these devices and rules.\n"); return 4;
        }
        lost = false; ready = false; pointing_ready = false; failed = false;
        transport_connected = false; interrupted = 0;
        posted_fn = false; context_free_motion_callback = false;
        report_budget = ReportBudget{};
        BackendLease lease;
        if (!wanted || count == 0 || count > 4 || !input || !tick || !motion_needs_context ||
            !authorize_start || !lease.acquire() ||
            !lease.valid() || !permit.claim()) {
            std::fprintf(stderr, "Could not claim exclusive authorization. No keyboard was seized.\n");
            return 4;
        }
        if (!permit.valid() || !gui_console_authorized() || !authorize_start(context) ||
            lost || interrupted || !permit.valid() || !lease.valid() || !gui_console_authorized()) {
            std::fprintf(stderr, "User-session startup authentication failed. No input was opened.\n");
            return 4;
        }
        if (other_remapper_active() || karabiner_core_present()) {
            std::fprintf(stderr, "Stop overlapping remappers first. No keyboard was seized.\n");
            return 4;
        }
        needs_pointing = false;
        bool needs_keyboard = false;
        std::set<uint64_t> unique;
        std::vector<std::unique_ptr<Device>> devices;
        for (size_t i = 0; i < count; ++i) {
            if (!wanted[i] || !unique.insert(wanted[i]).second) return 5;
            IOHIDDeviceRef ref = find_device(wanted[i], false);
            if (!ref) { std::fprintf(stderr, "Selected external USB input interface not found.\n"); return 5; }
            devices.push_back(std::make_unique<Device>(wanted[i], ref));
            bool pointing = false, keyboard = false;
            if (!supported_interface(ref, &pointing, &keyboard) ||
                !devices.back()->capture()) {
                std::fprintf(stderr, "Selected interface contains unsupported or vendor-defined input.\n");
                return 5;
            }
            needs_pointing |= pointing;
            needs_keyboard |= keyboard;
        }
        if (!needs_keyboard) { std::fprintf(stderr, "Select at least one supported keyboard interface.\n"); return 5; }
        std::set<uint64_t> initial_inventory;
        find_device(0, false, &initial_inventory);
        if (!std::includes(initial_inventory.begin(), initial_inventory.end(), unique.begin(), unique.end())) {
            std::fprintf(stderr, "USB input inventory changed during authorization.\n");
            return 5;
        }
        // All selected interfaces have been resolved, but none opened yet.
        std::signal(SIGINT, [](int){ interrupted = 1; });
        std::signal(SIGTERM, [](int){ interrupted = 1; });
        callback_context = context; callback = input; motion_context_needed = motion_needs_context;
        pqrs::dispatcher::extra::initialize_shared_dispatcher(pqrs::osx::autorelease_pool::execute_with_autorelease_pool);
        DispatcherProgress progress;
        if (!progress.start()) {
            callback_context = nullptr; callback = nullptr; motion_context_needed = nullptr;
            pqrs::dispatcher::extra::terminate_shared_dispatcher();
            std::fprintf(stderr, "Driver dispatcher unavailable. No keyboard was seized.\n");
            return 6;
        }
        live_dispatcher_progress = &progress;
        live_permit = &permit;
        live_lease = &lease;
        last_pointer_buttons = 0;
        last_motion_permit_check = std::chrono::steady_clock::time_point{};
        auto client = std::make_unique<service::client>();
        active = client.get();
        auto *connection = client.get();
        client->connected.connect([connection] {
            transport_connected = true;
            service::virtual_hid_keyboard_parameters params;
            connection->async_virtual_hid_keyboard_initialize(params);
            if (needs_pointing) connection->async_virtual_hid_pointing_initialize();
        });
        client->connect_failed.connect([&](const auto&) { transport_connected = false; failed = true; });
        client->closed.connect([&] { transport_connected = false; failed = true; });
        client->error_occurred.connect([&](const auto&) { transport_connected = false; failed = true; });
        client->warning_reported.connect([&](const std::string&) { transport_connected = false; failed = true; });
        client->driver_activated.connect([&](bool value) { if (!value && ready) failed = true; });
        client->driver_connected.connect([&](bool value) { if (!value && ready) failed = true; });
        client->driver_version_mismatched.connect([&](bool mismatch) { if (mismatch) failed = true; });
        client->virtual_hid_keyboard_ready.connect([&](bool value) { if (!value && ready) lost = true; ready = value; });
        client->virtual_hid_pointing_ready.connect([&](bool value) { if (!value && pointing_ready) lost = true; pointing_ready = value; });
        client->async_start();
        const auto connect_deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        while ((!ready || (needs_pointing && !pointing_ready)) && !failed && !interrupted && std::chrono::steady_clock::now() < connect_deadline)
            std::this_thread::sleep_for(std::chrono::milliseconds(50));
        int result = 6;
        bool all_ready = ready && transport_connected &&
                         (!needs_pointing || pointing_ready) && !failed && !lost && !interrupted;
        // Preflight every device before seizing any. Then check again after
        // exclusive open, to narrow the race with a newly pressed key.
        for (auto &d : devices) {
            if (!all_ready) break;
            if (!d->unchanged()) { all_ready = false; break; }
            if (IOHIDDeviceOpen(d->ref, kIOHIDOptionsTypeNone) != kIOReturnSuccess) { all_ready = false; break; }
            bool released = no_keys_down(d->ref);
            IOHIDDeviceClose(d->ref, kIOHIDOptionsTypeNone);
            all_ready = released && d->unchanged() && ready && transport_connected &&
                        !failed && !lost && !interrupted;
        }
        if (all_ready && (!permit.valid() || !lease.valid() || !gui_console_authorized() ||
                          other_remapper_active() || karabiner_core_present())) all_ready = false;
        for (auto &d : devices) {
            if (!all_ready || !ready || !transport_connected || failed || lost || interrupted ||
                !permit.valid() || !lease.valid() || !gui_console_authorized() ||
                !d->unchanged()) {
                all_ready = false; break;
            }
            if (IOHIDDeviceOpen(d->ref, kIOHIDOptionsTypeSeizeDevice) != kIOReturnSuccess) { all_ready = false; break; }
            d->seized = true;
            if (!no_keys_down(d->ref) || !gui_console_authorized() ||
                !d->unchanged()) { all_ready = false; break; }
            IOHIDDeviceRegisterInputValueCallback(d->ref, value_changed, d.get());
            IOHIDDeviceRegisterRemovalCallback(d->ref, removed, d.get());
            IOHIDDeviceScheduleWithRunLoop(d->ref, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
            d->scheduled = true;
        }
        if (all_ready && !failed && !lost && ready && transport_connected && !interrupted &&
            permit.valid() && lease.valid() && gui_console_authorized()) {
            std::fprintf(stderr, "External keyboard preview active for at most 15 seconds.\n");
            const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(15);
            auto next_check = std::chrono::steady_clock::now();
            auto next_provenance_check = std::chrono::steady_clock::now();
            auto next_tick = std::chrono::steady_clock::now();
            while (!interrupted && !failed && !lost && ready && transport_connected &&
                   std::chrono::steady_clock::now() < deadline) {
                // Detect a stalled SDK dispatcher even with no subsequent
                // physical reports; otherwise a pending 100ms marker could
                // remain stuck indefinitely while capture idles.
                if (!progress.healthy()) { lost = true; break; }
                if (std::chrono::steady_clock::now() >= next_provenance_check) {
                    // The full original USB interface descriptor and service
                    // topology must remain byte-identical during capture.
                    // A removed/replaced interface fails closed even if an
                    // identical vendor/product string reappears at its port.
                    // Reconfirm active graphical permission here as well,
                    // rather than leaving login/console revocation detection
                    // exclusively to the slower one-second inventory probe.
                    if (!gui_console_authorized()) { lost = true; break; }
                    for (const auto &d : devices) {
                        if (!d->unchanged()) { lost = true; break; }
                    }
                    if (lost) break;
                    next_provenance_check = std::chrono::steady_clock::now() +
                        std::chrono::milliseconds(250);
                }
                if (std::chrono::steady_clock::now() >= next_check) {
                    // Detect newly competing engines and session changes.
                    std::set<uint64_t> inventory;
                    find_device(0, false, &inventory);
                    if (!permit.valid() || !lease.valid() || !gui_console_authorized() ||
                        karabiner_core_present() || other_remapper_active() || inventory != initial_inventory) {
                        lost = true;
                        break;
                    }
                    next_check = std::chrono::steady_clock::now() + std::chrono::seconds(1);
                }
                if (!permit.valid() || !lease.valid()) { lost = true; break; }
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
                if (interrupted || failed || lost || !ready || !transport_connected ||
                    !progress.healthy() ||
                    !permit.valid() || !lease.valid() ||
                    secure_input_active_or_unknown()) { lost = true; break; }
                if (std::chrono::steady_clock::now() < next_tick) continue;
                next_tick = std::chrono::steady_clock::now() + std::chrono::milliseconds(50);
                // Re-evaluate the foreground window on each tick. A stale
                // cached app could authorize deferred actions after an app
                // switch or while protected system UI is in focus.
                @autoreleasepool {
                    NSString *bundle = nil, *path = nil;
                    RoutingScope operation;
                    if (!operation.entered || !input_session_matches(permit.owner_uid, permit.audit_session) ||
                        !foreground.read(&bundle, &path, true) || secure_input_active_or_unknown() ||
                        lost || interrupted || !operation.valid()) { lost = true; }
                    else {
                        in_callback = true;
                        tick(context, bundle.UTF8String, path.UTF8String,
                             (CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState) & kCGEventFlagMaskAlphaShift) != 0, foreground.pid);
                        in_callback = false;
                        if (secure_input_active_or_unknown() || !operation.valid()) lost = true;
                    }
                }
            }
            // Permission changes at the exact deadline boundary must never
            // be mistaken for a normally completed capture.
            result = (lost || failed || !ready || !transport_connected ||
                      !progress.healthy() || !permit.valid() || !lease.valid() ||
                      !gui_console_authorized()) ? 7 : 0;
        }
        // Always unwind the entire selected set, including partial startup.
        // Release physical ownership first so a failing output connection
        // cannot prevent recovery of physical input.
        for (auto &d : devices) d->release();
        devices.clear();
        // Disallow all further event-driven submissions before queuing the
        // explicit neutral/reset/terminate shutdown sequence.
        live_permit = nullptr;
        live_lease = nullptr;
        if (ready || pointing_ready) {
            // Explicitly neutralize every report family, including buttons,
            // consumer/system controls, Fn and regular keys, on all exits.
            // Neutralize all report families before any reset/terminate.
            // The SDK does not expose confirmation that a report reached the
            // driver; physical input was already released unconditionally.
            queue_neutral_shutdown(*client, ready.load(), pointing_ready.load());
            posted_fn = false;
            // A FIFO barrier proves the local dispatcher processed all prior
            // submissions. The following short allowance is for asynchronous
            // socket work; DriverKit delivery remains unacknowledged.
            if (!progress.drain_for(std::chrono::milliseconds(100))) result = 7;
            std::this_thread::sleep_for(std::chrono::milliseconds(50));
        }
        live_dispatcher_progress = nullptr;
        progress.stop();
        transport_connected = false;
        // A delayed progress marker or connection error may surface while
        // the neutral/reset requests are being queued, after the capture loop
        // computed its provisional result.
        if (lost || failed) result = 7;
        active = nullptr; callback = nullptr; callback_context = nullptr; motion_context_needed = nullptr;
        context_free_motion_callback = false;
        client.reset();
        pqrs::dispatcher::extra::terminate_shared_dispatcher();
        if (result == 6) std::fprintf(stderr, "Preview did not start; all selected interfaces released.\n");
        else std::fprintf(stderr, "Preview stopped; all physical keyboards released.\n");
        return result;
    }
}
