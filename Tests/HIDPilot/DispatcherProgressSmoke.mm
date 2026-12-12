// Standalone, no hardware interaction. Compile with the pinned SDK headers,
// the PQRS autorelease-pool translation unit, and AppKit/IOKit frameworks.
// Include the real bridge implementation to exercise its local queue health
// policy rather than a copy. Nothing here calls maccer_hid_run or opens HID.
#include "../../Tools/HIDPilot/bridge.mm"

extern "C" int32_t maccer_hid_classify(uint32_t, uint32_t, bool, int64_t, int64_t) {
    return 0;
}

int main() {
    using namespace std::chrono_literals;
    pqrs::dispatcher::extra::initialize_shared_dispatcher();
    bool passed = true;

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
        passed &= !progress.observe(1);
        progress.stop();
        dispatcher->detach(slow_id);
    }

    pqrs::dispatcher::extra::terminate_shared_dispatcher();
    if (!passed) {
        std::fputs("FAIL: dispatcher FIFO/backpressure policy\n", stderr);
        return 1;
    }
    std::puts("PASS: dispatcher progress and timed backpressure without HID access");
    return 0;
}
