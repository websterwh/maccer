// Standalone compatibility probe for the approved DriverKit virtual HID
// service. This deliberately does not open a physical device, create a
// virtual keyboard, or send any input reports.
#include <atomic>
#include <chrono>
#include <iostream>
#include <memory>
#include <thread>
#include <unistd.h>
#include <pqrs/karabiner/driverkit/virtual_hid_device_service.hpp>
#include <pqrs/osx/autorelease_pool.hpp>

int main(int argc, const char* argv[]) {
    if (argc != 1) {
        std::cerr << "Usage: MaccerHIDDriverProbe (no arguments)\n";
        return 2;
    }
    if (geteuid() != 0) {
        std::cerr << "The approved virtual HID daemon requires an administrator-authorized client. No devices were opened.\n";
        return 3;
    }
    namespace service = pqrs::karabiner::driverkit::virtual_hid_device_service;
    pqrs::dispatcher::extra::initialize_shared_dispatcher(
        pqrs::osx::autorelease_pool::execute_with_autorelease_pool);
    std::atomic<bool> connected{false}, failed{false};
    std::atomic<int> activated{-1}, driver{-1}, mismatch{-1};
    auto client = std::make_unique<service::client>();
    client->connected.connect([&] { connected = true; });
    client->connect_failed.connect([&](const auto&) { failed = true; });
    client->closed.connect([&] { failed = true; });
    client->error_occurred.connect([&](const auto&) { failed = true; });
    client->driver_activated.connect([&](bool value) { activated = value ? 1 : 0; });
    client->driver_connected.connect([&](bool value) { driver = value ? 1 : 0; });
    client->driver_version_mismatched.connect([&](bool value) { mismatch = value ? 1 : 0; });
    client->async_start();

    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
    while (!failed && std::chrono::steady_clock::now() < deadline) {
        if (connected && activated >= 0 && driver >= 0 && mismatch >= 0) break;
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
    const bool ok = !failed && connected && activated == 1 && driver == 1 && mismatch == 0;
    std::cout << "Daemon connected: " << connected << "\n"
              << "Driver activated: " << activated << "\n"
              << "Driver connected: " << driver << "\n"
              << "Version mismatch: " << mismatch << "\n"
              << "(-1 means status not reported)\n";
    client.reset();
    pqrs::dispatcher::extra::terminate_shared_dispatcher();
    std::cout << "No physical input devices or virtual keyboards were opened.\n";
    return ok ? 0 : 1;
}
