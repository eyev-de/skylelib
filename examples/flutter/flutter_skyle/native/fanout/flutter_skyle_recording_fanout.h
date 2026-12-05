/**
 * @file flutter_skyle_recording_fanout.h
 * @brief Per-engine subscriber fan-out for survey recording (all platforms, iOS included).
 *
 * Separate from flutter_skyle_fanout.c on purpose: recording callbacks are NOT a field of
 * flutter_skyle_callbacks, and iOS (single-slot push mode, no fan-out module) needs the same
 * recording path. The module owns its own subscriber table and mutex, installs
 * skyle_client_set_recording_callbacks adapters while at least one subscriber exists and clears
 * them when the last one goes (so skylelib drops recording chunks unallocated again).
 *
 * Payload rules: skylelib's reassembled transfer (a sealed envelope; only its header was checked) is
 * valid only during the adapter call. Each subscriber gets ONE malloc copy of the bytes, made OUTSIDE
 * the table mutex; the Dart side owns it afterwards and frees it with flutter_skyle_recording_free (a
 * NativeFinalizer target). The bytes are opaque here: nothing on the host can open them. Outstanding bytes are bounded (FLUTTER_SKYLE_RECORDING_MAX_OUTSTANDING_BYTES): when a
 * Dart isolate does not release buffers fast enough, new deliveries are skipped and counted in
 * the status' host_backlog_dropped instead of growing memory without bound.
 *
 * Kept independent of flutter_skyle_fanout.h: the iOS branch of the darwin bridge header has its
 * own field-identical copy of flutter_skyle_callbacks and must not see a second definition.
 */

#ifndef FLUTTER_SKYLE_RECORDING_FANOUT_H
#define FLUTTER_SKYLE_RECORDING_FANOUT_H

#include <stdint.h>
#include <stdbool.h>
#include <skylelib/skyle_client.h>
#include "skyle_recording.h"

#if defined(__GNUC__) || defined(__clang__)
#define FLUTTER_SKYLE_RECORDING_EXPORT __attribute__((used)) __attribute__((visibility("default")))
#else
#define FLUTTER_SKYLE_RECORDING_EXPORT
#endif

#ifdef __cplusplus
extern "C" {
#endif

/** Maximum number of concurrent recording subscribers (Flutter engines). */
#define FLUTTER_SKYLE_RECORDING_MAX_SUBSCRIBERS 8

/** Cap on payload bytes handed to Dart and not yet freed (all subscribers together). */
#define FLUTTER_SKYLE_RECORDING_MAX_OUTSTANDING_BYTES (96u * 1024u * 1024u)

/**
 * One reassembled transfer: `length` bytes at `data`, a sealed envelope (opaque). `data` is heap memory owned by the
 * receiver; free it with flutter_skyle_recording_free (or attach that as the finalizer of a typed-list view).
 * kind: 1 = EyeData, 2 = FullFrame.
 */
typedef void (*dart_recording_data_callback)(uint8_t kind, uint16_t transfer_id, const uint8_t* data, uint32_t length, void* user_data);

/**
 * Recording status: the device's RecordingStatus plus the host-side reassembly counters, passed by
 * value (ABI shared with FlutterSkyleRecordingStatus in ffi_structs.dart: field order, 80 bytes).
 */
typedef struct {
    uint64_t host_bytes_complete;
    uint32_t eye_sent;
    uint32_t eye_dropped;
    uint32_t full_sent;
    uint32_t full_dropped;
    uint32_t bytes_in_window;
    uint32_t host_eye_complete;
    uint32_t host_eye_incomplete;
    uint32_t host_eye_dropped;
    uint32_t host_full_complete;
    uint32_t host_full_incomplete;
    uint32_t host_full_dropped;
    uint32_t host_chunks_invalid;
    uint32_t host_chunks_ignored;
    uint32_t host_payloads_invalid;  // complete transfers that are not a sealed envelope (not delivered)
    uint32_t host_backlog_dropped;   // data deliveries skipped because Dart held too many buffers
    uint16_t full_frame_interval_ms;
    uint8_t active;
    uint8_t stop_reason;
    uint8_t eye_rate_hz;
    uint8_t reserved[7];
} flutter_skyle_recording_status;

/* ABI size check (ffi_structs.dart FlutterSkyleRecordingStatus must match); a typedef so it also compiles as C++/MSVC C */
typedef char flutter_skyle_recording_status_size_check[sizeof(flutter_skyle_recording_status) == 80 ? 1 : -1];

typedef void (*dart_recording_status_callback)(flutter_skyle_recording_status status, void* user_data);

typedef struct {
    dart_recording_data_callback on_data;      // may be NULL (status only)
    dart_recording_status_callback on_status;  // may be NULL (data only)
    void* user_data;
} flutter_skyle_recording_callbacks;

/**
 * Register a recording subscriber for this engine. A re-add with the same non-zero engine_token
 * replaces (reaps) the previous subscriber carrying it (hot restart). The host counters restart
 * when the first subscriber registers.
 * @return handle > 0; -1 invalid args or the library rejected the callbacks; -2 table full.
 */
FLUTTER_SKYLE_RECORDING_EXPORT int64_t flutter_skyle_add_recording_callbacks(skyle_client* client, const flutter_skyle_recording_callbacks* callbacks,
                                                                           int64_t engine_token);

/**
 * Remove a subscriber. After return its function pointers are never invoked again (safe point to
 * close the NativeCallables). Idempotent: an unknown handle returns -1. Removing the last
 * subscriber unregisters the skylelib consumer.
 */
FLUTTER_SKYLE_RECORDING_EXPORT int flutter_skyle_remove_recording_callbacks(skyle_client* client, int64_t handle);

/** Send a RecordingRequest (skyle_result as int). */
FLUTTER_SKYLE_RECORDING_EXPORT int flutter_skyle_send_recording_request(skyle_client* client, uint8_t enable, uint16_t full_frame_interval_ms,
                                                                      uint8_t eye_data_rate_hz, uint8_t flags);

/** skyle_client_supports_recording: protocol >= 1.1.0 and not a Skyle Link local-link client. */
FLUTTER_SKYLE_RECORDING_EXPORT bool flutter_skyle_supports_recording(skyle_client* client);

/** Free the bytes handed to a recording data callback. NULL is a no-op. */
FLUTTER_SKYLE_RECORDING_EXPORT void flutter_skyle_recording_free(void* ptr);

/**
 * Drop every recording subscriber and the skylelib consumer (the legacy "clear all callbacks"
 * path of the bridges; hot restart on single-slot platforms).
 */
void flutter_skyle_recording_fanout_clear(skyle_client* client);

#ifdef __cplusplus
}
#endif

#endif  // FLUTTER_SKYLE_RECORDING_FANOUT_H
