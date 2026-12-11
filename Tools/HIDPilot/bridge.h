#pragma once
#ifdef __cplusplus
extern "C" {
#endif
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
typedef void (*MaccerHIDInput)(void *, uint64_t device, uint16_t usage, bool down, const char *bundle, const char *path, bool caps_lock);
// Enumeration never registers an input callback or seizes a device.
int maccer_hid_list(void);
// One or more explicitly selected external USB keyboard interfaces; bounded duration.
int maccer_hid_run(const uint64_t *registry_ids, size_t count, void *context, MaccerHIDInput input);
// Only used synchronously inside the selected device callback.
void maccer_hid_abort(void);
bool maccer_hid_post(uint8_t modifiers, const uint16_t *keys, size_t count);

#ifdef __cplusplus
}
#endif
