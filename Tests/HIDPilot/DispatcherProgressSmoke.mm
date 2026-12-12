// Standalone, no hardware interaction. Compile with the pinned SDK headers,
// the PQRS autorelease-pool translation unit, and AppKit/IOKit frameworks.
// Include the real bridge implementation to exercise its local queue health
// policy rather than a copy. Nothing here calls maccer_hid_run or opens HID.
#include "../../Tools/HIDPilot/bridge.mm"

extern "C" int32_t maccer_hid_classify(uint32_t, uint32_t, bool, int64_t, int64_t) {
    return 0;
}

struct MockTransport {
    std::vector<int> calls;
    void async_post_report(const reports::pointing_input&) { calls.push_back(1); }
    void async_post_report(const reports::keyboard_input&) { calls.push_back(2); }
    void async_post_report(const reports::consumer_input&) { calls.push_back(3); }
    void async_post_report(const reports::generic_desktop_input&) { calls.push_back(4); }
    void async_post_report(const reports::apple_vendor_top_case_input& report) {
        calls.push_back(report.keys.empty() ? 5 : 10);
    }
    void async_virtual_hid_pointing_reset() { calls.push_back(6); }
    void async_virtual_hid_keyboard_reset() { calls.push_back(7); }
    void async_virtual_hid_pointing_terminate() { calls.push_back(8); }
    void async_virtual_hid_keyboard_terminate() { calls.push_back(9); }
};

int main() {
    using namespace std::chrono_literals;
    pqrs::dispatcher::extra::initialize_shared_dispatcher();
    bool passed = true;
    {
        RoutingWindow window;
        auto now = RoutingWindow::Clock::now();
        passed &= !window.fresh(now);
        passed &= window.begin(now);
        passed &= !window.begin(now + 90ms);
        passed &= window.fresh(now + 99ms) && !window.fresh(now + 100ms);
        RoutingScope outer;
        { RoutingScope nested; passed &= !nested.entered && routing.busy; }
        passed &= outer.entered && routing.busy;
    }
    passed &= !routing.busy;
    @autoreleasepool {
        NSMutableDictionary *session = [@{ (__bridge NSString *)kCGSessionUserIDKey: @501,
            (__bridge NSString *)kCGSessionOnConsoleKey: @YES,
            (__bridge NSString *)kCGSessionLoginDoneKey: @YES } mutableCopy];
        auto state = (__bridge CFDictionaryRef)session;
        passed &= session_matches(state, 501) && !session_matches(state, 502);
        session[@"CGSSessionScreenIsLocked"] = @YES;
        passed &= !session_matches(state, 501);
        session[@"CGSSessionScreenIsLocked"] = @"false";
        passed &= !session_matches(state, 501);
        session[@"CGSSessionScreenIsLocked"] = @NO;
        passed &= session_matches(state, 501);
    }

    // Healthy FIFO: scheduled markers progress quickly without a device or
    // daemon, and the next report budget reservation is admitted.
    {
        lost = false;
        DispatcherProgress progress;
        passed &= progress.start();
        passed &= progress.observe(32);
        std::this_thread::sleep_for(35ms);
        passed &= progress.observe(1);
        passed &= !lost.load();
        progress.stop();
    }

    // Real pinned shared-dispatcher FIFO: enqueue simulated SDK reports,
    // place the progress fence AFTER the 32nd, 64th and 96th submissions,
    // then prove all simulated reports were processed in original order.
    {
        lost = false;
        auto dispatcher = pqrs::dispatcher::extra::get_shared_dispatcher();
        auto client = pqrs::dispatcher::make_new_object_id();
        passed &= dispatcher && dispatcher->attach(client);
        DispatcherProgress progress;
        passed &= progress.start();
        std::vector<int> processed;
        for (int i = 0; i < 96; ++i) {
            passed &= dispatcher->enqueue(client, [&processed, i] {
                processed.push_back(i);
            });
            if ((i + 1) % 32 == 0) passed &= progress.observe(32);
        }
        passed &= progress.drain_for(100ms);
        passed &= processed.size() == 96;
        for (int i = 0; i < static_cast<int>(processed.size()); ++i) {
            passed &= processed[i] == i;
        }
        progress.stop();
        dispatcher->detach(client);
    }

    // Kernel-process generation capture is read-only; reject the wrong UID
    // while continuing to recognize this exact live unprivileged process.
    {
        const auto own = ProcessGeneration::capture(getpid(), getuid());
        passed &= own && own->still_current();
        passed &= !ProcessGeneration::capture(getpid(), getuid() + 1);
        passed &= !ProcessGeneration::capture(-1, getuid());
    }

    // Exercise the actual shutdown helper with an output-collecting client.
    // Both virtual report families must neutralize before either reset or
    // terminate; no keyboard reset may overtake an outstanding pointer
    // neutral report (and vice versa).
    {
        MockTransport both, keyboard, pointing, neither;
        queue_neutral_shutdown(both, true, true);
        queue_neutral_shutdown(keyboard, true, false);
        queue_neutral_shutdown(pointing, false, true);
        queue_neutral_shutdown(neither, false, false);
        passed &= both.calls == std::vector<int>({1, 2, 3, 4, 5, 6, 7, 8, 9});
        passed &= keyboard.calls == std::vector<int>({2, 3, 4, 5, 7, 9});
        passed &= pointing.calls == std::vector<int>({1, 6, 8});
        passed &= neither.calls.empty();
    }

    // The physical Fn state is an independent top-case report, not a
    // keyboard modifier bit. Its press must precede a chord; its release
    // must follow the keyboard's neutral/release report. Same-state
    // updates never emit a redundant top-case transition.
    {
        MockTransport fn;
        reports::keyboard_input keyboard;
        keyboard.keys.insert(4);
        queue_keyboard_chord(fn, keyboard, false, true);
        queue_keyboard_chord(fn, keyboard, true, true);
        queue_keyboard_chord(fn, keyboard, true, false);
        queue_keyboard_chord(fn, keyboard, false, false);
        passed &= fn.calls == std::vector<int>({10, 2, 2, 2, 5, 2});
    }

    // Equal usage code alone is not sufficient to authorize a HID callback:
    // a cookie identifies its original report ID, element type, parent
    // collection and bit layout. Treat changed/recycled/unrecognized
    // cookies as invalid even when a keyboard usage appears identical.
    {
        ElementProvenance original {
            .cookie = 41, .parent_cookie = 7,
            .type = static_cast<uint32_t>(kIOHIDElementTypeInput_Button),
            .report_id = 2, .report_size = 1, .report_count = 1,
            .usage_page = 7, .usage = 4,
            .logical_min = 0, .logical_max = 1,
            .relative = false, .array = false, .route = 1
        };
        ElementInventory permitted {{original.cookie, original}};
        passed &= admitted_element(permitted, original) != nullptr;
        auto other = original;
        other.cookie = 42;
        passed &= !admitted_element(permitted, other);
        other = original; other.report_id = 3;
        passed &= !admitted_element(permitted, other);
        other = original; other.parent_cookie = 9;
        passed &= !admitted_element(permitted, other);
        other = original; other.report_size = 8;
        passed &= !admitted_element(permitted, other);
        other = original; other.report_count = 2;
        passed &= !admitted_element(permitted, other);
        other = original; other.logical_max = 255;
        passed &= !admitted_element(permitted, other);
        other = original; other.type = static_cast<uint32_t>(kIOHIDElementTypeInput_Misc);
        passed &= !admitted_element(permitted, other);
        other = original; other.usage_page = 12;
        passed &= !admitted_element(permitted, other);
        other = original; other.route = 2;
        passed &= !admitted_element(permitted, other);
        other = original; other.ignored_raw_array_slot = true;
        passed &= !admitted_element(permitted, other);
        other = original; other.relative = true;
        passed &= !admitted_element(permitted, other);
        other = original; other.array = true;
        passed &= !admitted_element(permitted, other);
        // Two distinct input reports may use the same HID usage, but their
        // cookies/report IDs may never be substituted for one another.
        other = original; other.cookie = 100; other.report_id = 3;
        permitted.emplace(other.cookie, other);
        passed &= admitted_element(permitted, other) != nullptr;
        other.cookie = 41;
        passed &= !admitted_element(permitted, other);
    }

    // Exact, bounded physical provenance: changing one descriptor byte or
    // service path/USB port/firmware revision invalidates an authorized
    // snapshot. The documented 05ac:024f v1.07 K4 signature is conservatively
    // rejected regardless of a forged product string; this does not imply
    // any vendor-defined report can be translated.
    {
        PhysicalDeviceEvidence original {
            .registry = 125, .vendor = 0x1234, .product = 0x4567,
            .version = 0x0201, .location = 0x12450000,
            .service_path = "IOService:/USBHost/Interface0",
            .report_descriptor = {0x05, 0x01, 0x09, 0x06, 0xa1, 0x01, 0xc0}
        };
        auto same = original;
        passed &= original == same && !original.known_opaque_k4();
        same.report_descriptor[2] ^= 0x01;
        passed &= !(original == same);
        same = original;
        same.location++;
        passed &= !(original == same);
        same = original;
        same.service_path += "/replacement";
        passed &= !(original == same);
        same = original;
        same.version++;
        passed &= !(original == same);
        same = original;
        same.registry++;
        passed &= !(original == same);
        same = original;
        same.vendor = 0x05ac;
        same.product = 0x024f;
        same.version = 0x0107;
        passed &= same.known_opaque_k4();
        same.version = 0x0108;
        passed &= !same.known_opaque_k4();
    }

    // Artificially stall the actual shared dispatcher and verify that the
    // policy refuses further submissions at the 100ms budget rather than
    // allowing an unbounded stream of queued HID requests.
    {
        lost = false;
        auto dispatcher = pqrs::dispatcher::extra::get_shared_dispatcher();
        auto slow_id = pqrs::dispatcher::make_new_object_id();
        passed &= dispatcher && dispatcher->attach(slow_id);
        passed &= dispatcher->enqueue(slow_id, [] { std::this_thread::sleep_for(170ms); });
        DispatcherProgress progress;
        passed &= progress.start();
        passed &= progress.observe(32);
        std::this_thread::sleep_for(115ms);
        // No new reports are needed to discover a stalled local queue.
        passed &= !progress.healthy();
        passed &= !progress.observe(1);
        progress.stop();
        dispatcher->detach(slow_id);
    }

    pqrs::dispatcher::extra::terminate_shared_dispatcher();
    if (!passed) {
        std::fputs("FAIL: dispatcher FIFO/backpressure policy\n", stderr);
        return 1;
    }
    std::puts("PASS: report/Fn FIFO, backpressure, cookie/report provenance, ownership and K4 rejection");
    return 0;
}
