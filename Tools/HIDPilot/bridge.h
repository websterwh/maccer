#pragma once
#ifdef __cplusplus
extern "C" {
#endif
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
typedef void (*MaccerHIDInput)(void *, uint64_t device, int32_t route, uint16_t usage, int64_t value, const char *bundle, const char *path, bool caps_lock, int32_t pid);
// Called at a bounded cadence without physical input, while posting is
// permitted, so the Swift engine can expire deferred modifier ownership.
typedef void (*MaccerHIDTick)(void *, const char *bundle, const char *path, bool caps_lock, int32_t pid);
typedef bool (*MaccerHIDMotionNeedsContext)(void *);
// Authenticated GUI-broker startup handshake. Called after a one-use claim
// and backend exclusivity, before any physical device is opened or seized.
// No report posting is permitted from this callback.
typedef bool (*MaccerHIDAuthorizeStart)(void *);
// Shared descriptor policy implemented by the Swift core.
int32_t maccer_hid_classify(uint32_t page, uint32_t usage, bool relative, int64_t minimum, int64_t maximum);
// Enumeration never registers an input callback or seizes a device.
int maccer_hid_list(void);
// Read-only, scoped permit inspection for connecting to the app's user-action
// broker. Returns the actual record-lock holder PID, or zero on failure.
// It does not claim the one-use permit or touch any HID input device.
int32_t maccer_hid_permit_owner_pid(const uint64_t *registry_ids, size_t count,
                                    const char *session_token, const char *rules_path_digest,
                                    const char *rules_data_digest, const char *scope_digest);
// One or more explicitly selected external USB keyboard interfaces; bounded duration.
int maccer_hid_run(const uint64_t *registry_ids, size_t count, const char *session_token,
                   const char *rules_path_digest, const char *rules_data_digest, const char *scope_digest,
                   void *context, MaccerHIDInput input, MaccerHIDTick tick,
                   MaccerHIDMotionNeedsContext motion_needs_context, MaccerHIDAuthorizeStart authorize_start);
// Only used synchronously inside the selected device callback.
void maccer_hid_abort(void);
bool maccer_hid_post(uint8_t modifiers, const uint16_t *keys, size_t count, bool fn);
bool maccer_hid_post_aux(int32_t route, const uint16_t *keys, size_t count);
bool maccer_hid_post_pointer(uint32_t buttons, int8_t x, int8_t y, int8_t wheel, int8_t pan);

#ifdef __cplusplus
}
#endif
