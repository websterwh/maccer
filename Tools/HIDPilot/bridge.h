#pragma once
#ifdef __cplusplus
extern "C" {
#endif
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
typedef void (*MaccerHIDInput)(void *, uint64_t device, int32_t route, uint16_t usage, int64_t value, const char *bundle, const char *path, bool caps_lock);
// Shared descriptor policy implemented by the Swift core.
int32_t maccer_hid_classify(uint32_t page, uint32_t usage, bool relative, int64_t minimum, int64_t maximum);
// Enumeration never registers an input callback or seizes a device.
int maccer_hid_list(void);
// One or more explicitly selected external USB keyboard interfaces; bounded duration.
int maccer_hid_run(const uint64_t *registry_ids, size_t count, const char *session_token, void *context, MaccerHIDInput input);
// Only used synchronously inside the selected device callback.
void maccer_hid_abort(void);
bool maccer_hid_post(uint8_t modifiers, const uint16_t *keys, size_t count);
bool maccer_hid_post_aux(int32_t route, const uint16_t *keys, size_t count);
bool maccer_hid_post_pointer(uint32_t buttons, int8_t x, int8_t y, int8_t wheel, int8_t pan);

#ifdef __cplusplus
}
#endif
