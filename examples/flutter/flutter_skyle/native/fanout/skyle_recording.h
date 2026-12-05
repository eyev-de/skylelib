/*
 * Survey recording - eyeV-internal API (Skyle X only)
 *
 * NOT part of the public SDK: this header lives outside include/skylelib/, so it is neither installed
 * nor shipped in the SDK zips, and the public docs do not mention it. The functions stay exported
 * (SKYLELIB_API) because the flutter_skyle plugin links them. flutter_skyle carries a byte-identical
 * copy (examples/flutter/flutter_skyle/native/fanout/skyle_recording.h); the ctest
 * skylelib.recording_header_copy fails when the two differ. Edit this file, then copy it.
 *
 * The device streams per-frame eye data and full camera frames to the app over three EAP messages.
 * Every reassembled transfer is a sealed envelope (end-to-end encrypted on the device, AES-256-GCM
 * with an RSA-wrapped session key); only the holder of the eyeV recording private key can open it.
 * skylelib checks the envelope header and hands the bytes on unread; the client stores them.
 *
 *   0x0060 RecordingRequest (App -> Device): enable + parameters, repeated every 1000 ms as a lease
 *   0x0061 RecordingChunk   (Device -> App): one self-describing chunk of a transfer
 *   0x0062 RecordingStatus  (Device -> App): start/stop and once per second while recording
 *
 * Chunks do not use the generic StartChunk/DataChunk/EndChunk protocol, so video reassembly is
 * untouched. All multi-byte fields are big-endian. Needs protocol version >= 1.1.0.
 * Wire format: docs/SKYLE_MESSAGES.md section 10 (internal).
 */

#ifndef SKYLELIB_SKYLE_RECORDING_H
#define SKYLELIB_SKYLE_RECORDING_H

#include <skylelib/skyle_client.h>
#include <skylelib/messages/skyle_message_types.h>
#include <skylelib/messages/skyle_types.h>
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// ============================================================================
// Message types (not in the public skyle_message_type enum)
// ============================================================================

#define SKYLE_MSG_RECORDING_REQUEST ((skyle_message_type)0x0060)  // App -> Device: enable/disable (repeated every 1 s as a lease)
#define SKYLE_MSG_RECORDING_CHUNK   ((skyle_message_type)0x0061)  // Device -> App: one chunk of an eye data / full frame transfer
#define SKYLE_MSG_RECORDING_STATUS  ((skyle_message_type)0x0062)  // Device -> App: started/stopped, 1 Hz counters

// ============================================================================
// Constants
// ============================================================================

typedef enum {
    SKYLE_RECORDING_KIND_EYE_DATA   = 1,  // the sealed eye data of one camera frame
    SKYLE_RECORDING_KIND_FULL_FRAME = 2   // a sealed full camera frame
} skyle_recording_kind;

typedef enum {
    SKYLE_RECORDING_STOP_NONE          = 0,  // running (or never started)
    SKYLE_RECORDING_STOP_REQUESTED     = 1,
    SKYLE_RECORDING_STOP_SESSION_ENDED = 2,
    SKYLE_RECORDING_STOP_UNAVAILABLE   = 3,  // head pose mode, no camera, or a Skyle Link hub client
    SKYLE_RECORDING_STOP_LEASE_EXPIRED = 4   // no RecordingRequest for 5 s
} skyle_recording_stop_reason;

#define SKYLE_RECORDING_FLAG_SYNTHETIC 0x01  // developer test pattern instead of real eye data

#define SKYLE_RECORDING_REQUEST_PAYLOAD_SIZE 5
#define SKYLE_RECORDING_CHUNK_HEADER_SIZE    16
#define SKYLE_RECORDING_CHUNK_MAX_DATA       4034
#define SKYLE_RECORDING_STATUS_PAYLOAD_SIZE  25

#define SKYLE_RECORDING_MAX_EYE_DATA_BYTES   (2u * 1024u * 1024u)   // sealed size
#define SKYLE_RECORDING_MAX_FULL_FRAME_BYTES (32u * 1024u * 1024u)  // sealed size

#define SKYLE_RECORDING_DEFAULT_INTERVAL_MS 1000
#define SKYLE_RECORDING_DEFAULT_EYE_RATE_HZ 30

// Sealed envelope v1 (every reassembled transfer): version(1)=1 keyId(1) wrappedKeyLength(2) sessionId(16) counter(8)
// wrappedKey(wrappedKeyLength) ciphertext(n) tag(16). skylelib validates only this header.
#define SKYLE_RECORDING_ENVELOPE_VERSION           1
#define SKYLE_RECORDING_ENVELOPE_FIXED_HEADER_SIZE 28
#define SKYLE_RECORDING_ENVELOPE_TAG_SIZE          16
#define SKYLE_RECORDING_ENVELOPE_MAX_WRAPPED_KEY   1024

// Lease: repeat the enabling request at this period while recording is wanted
#define SKYLE_RECORDING_LEASE_PERIOD_MS 1000

// ============================================================================
// Messages
// ============================================================================

/**
 * RecordingRequest (5 bytes payload)
 * Type: 0x0060, App -> Device
 *
 * Wire: enable (1) + fullFrameIntervalMs (2) + eyeDataRateHz (1) + flags (1).
 * A shorter payload on the receiving side means defaults for the missing fields; 1 byte = enable
 * with interval 1000 ms, 30 Hz, flags 0. Full frames are always full sensor resolution.
 */
typedef struct {
    bool enable;
    uint16_t full_frame_interval_ms;  // 0 = no full frames
    uint8_t eye_data_rate_hz;         // 0 = default 30
    uint8_t flags;                    // SKYLE_RECORDING_FLAG_*
} skyle_recording_request;

/**
 * RecordingChunk (16-byte header + data)
 * Type: 0x0061, Device -> App
 *
 * Wire: kind (1) + reserved (1) + transferId (2) + chunkIndex (2) + chunkCount (2) +
 *       totalLength (4) + offset (4) + data.
 */
typedef struct {
    uint8_t kind;              // skyle_recording_kind
    uint16_t transfer_id;      // wraps; same for all chunks of a transfer; one counter for both kinds
    uint16_t chunk_index;      // 0 .. chunk_count - 1
    uint16_t chunk_count;      // >= 1
    uint32_t total_length;     // reassembled transfer size
    uint32_t offset;           // position of this chunk's data in the transfer
    const uint8_t* data;       // points into the parsed payload
    uint16_t data_length;
} skyle_recording_chunk;

/**
 * RecordingStatus (25 bytes payload)
 * Type: 0x0062, Device -> App
 */
typedef struct {
    bool active;
    uint8_t stop_reason;             // skyle_recording_stop_reason
    uint32_t eye_sent;               // eye data transfers sent since start
    uint32_t eye_dropped;            // dropped on the device (queue full / backpressure; rate limit excluded)
    uint32_t full_sent;
    uint32_t full_dropped;
    uint16_t full_frame_interval_ms; // effective values
    uint8_t eye_data_rate_hz;
    uint32_t bytes_in_window;        // bytes sent in the last status window (1 s)
} skyle_recording_status;

/**
 * Host-side reassembly counters since a recording consumer was registered.
 * incomplete = transfers that never completed (superseded by a newer one, 2 s timeout, evicted,
 * inconsistent chunks); dropped = completed transfers discarded because the delivery queue was
 * full. Neither is ever delivered short.
 */
typedef struct {
    uint32_t eye_complete;
    uint32_t eye_incomplete;
    uint32_t eye_dropped;
    uint32_t full_complete;
    uint32_t full_incomplete;
    uint32_t full_dropped;
    uint32_t chunks_invalid;   // chunks rejected by the bounds checks
    uint32_t chunks_ignored;   // duplicates and late chunks of an already closed transfer
    uint32_t payloads_invalid; // complete transfers that are not a sealed envelope (bad header)
    uint64_t bytes_complete;   // bytes of all delivered-or-queued complete transfers
} skyle_recording_host_counters;

// ============================================================================
// Parsing / building
// ============================================================================

/** Build a RecordingRequest payload. @return 5, or 0 on error. */
SKYLELIB_API uint16_t skyle_build_recording_request(const skyle_recording_request* request, uint8_t* out);

/**
 * Parse a RecordingRequest payload (device side / hub / tests). Applies the defaults for fields a
 * short payload omits and normalizes rate (0 -> 30); bytes after offset 5 are ignored.
 * @return false for an empty payload.
 */
SKYLELIB_API bool skyle_parse_recording_request(const uint8_t* data, uint16_t length, skyle_recording_request* out);

/**
 * Parse and validate a RecordingChunk payload: length >= 16, known kind, chunk_count >= 1,
 * chunk_index < chunk_count, total_length <= per-kind maximum (0 is a valid empty transfer), offset + data_length <=
 * total_length. out->data points into `data`.
 */
SKYLELIB_API bool skyle_parse_recording_chunk(const uint8_t* data, uint16_t length, skyle_recording_chunk* out);

/** Build a chunk payload (device side / tests). @return payload length, 0 if out_capacity is too small. */
SKYLELIB_API uint16_t skyle_build_recording_chunk(const skyle_recording_chunk* chunk, uint8_t* out, uint16_t out_capacity);

/** Parse a RecordingStatus payload (>= 25 bytes; extra bytes are ignored). */
SKYLELIB_API bool skyle_parse_recording_status(const uint8_t* data, uint16_t length, skyle_recording_status* out);

/** Build a RecordingStatus payload (device side / hub / tests). @return 25, or 0 on error. */
SKYLELIB_API uint16_t skyle_build_recording_status(const skyle_recording_status* status, uint8_t* out);

// ============================================================================
// Capability
// ============================================================================

/**
 * True when a protocol version string ("major.minor.patch", as in VersionResponse) is >= 1.1.0.
 * NULL, empty or unparsable strings (firmware that predates versioning) are false.
 */
SKYLELIB_API bool skyle_protocol_version_supports_recording(const char* protocol_version);

// ============================================================================
// Client API
// ============================================================================

// Recording callbacks (survey recording, protocol >= 1.1.0) - registered with
// skyle_client_set_recording_callbacks, NOT part of skyle_callback_config. Both run on a dedicated
// worker thread (never the I/O thread), in arrival order.
//
// Data: one reassembled transfer. `kind` is skyle_recording_kind (1 = EyeData, 2 = FullFrame),
// `data` is the reassembled transfer, valid only for the duration of the call; copy it if you need to
// keep it. It is a sealed envelope (end-to-end encrypted on the device, docs/SKYLE_MESSAGES.md): store
// or forward it as opaque bytes. Only its header was checked; transfers that fail the check are
// counted in payloads_invalid and never delivered, as are incomplete ones.
typedef void (*skyle_recording_data_callback)(skyle_client* client, uint8_t kind, uint16_t transfer_id,
                                            const uint8_t* data, uint32_t length, void* user_data);

// Status: a RecordingStatus message from the device plus the host-side counters at that moment.
typedef void (*skyle_recording_status_callback)(skyle_client* client, const skyle_recording_status* status,
                                              const skyle_recording_host_counters* host, void* user_data);

typedef struct {
    skyle_recording_data_callback on_data;      // NULL = no consumer: RecordingChunk messages are dropped unallocated
    skyle_recording_status_callback on_status;  // may be NULL
    void* user_data;
} skyle_recording_callbacks;

// Survey recording (protocol >= 1.1.0)

/**
 * Register the recording consumer (single slot; pass NULL or a struct with on_data == NULL to
 * clear). Independent of skyle_client_set_callbacks. Registering a data callback where there was
 * none resets the host counters.
 *
 * Clearing does not wait for a callback that is running on the worker thread: a consumer that frees
 * its own state when it clears must synchronize with in-flight callbacks itself (the flutter_skyle
 * fan-out does, under its table lock).
 */
SKYLELIB_API skyle_result skyle_client_set_recording_callbacks(skyle_client* client, const skyle_recording_callbacks* callbacks);

/**
 * Send a RecordingRequest. The device records only while it keeps receiving enable=1 requests:
 * repeat the same request every SKYLE_RECORDING_LEASE_PERIOD_MS (1 s); it stops after 5 s of
 * silence. Send enable=0 to stop. Use skyle_client_supports_recording() first - an older device
 * ignores the message.
 */
SKYLELIB_API skyle_result skyle_client_send_recording_request(skyle_client* client, const skyle_recording_request* request);

/** Snapshot of the host-side reassembly counters. */
SKYLELIB_API skyle_result skyle_client_get_recording_counters(skyle_client* client, skyle_recording_host_counters* out);

/**
 * True when the last VersionResponse reported protocol version >= 1.1.0 and the client is not
 * fed by a Skyle Link hub (the hub does not route recording in v1).
 */
SKYLELIB_API bool skyle_client_supports_recording(const skyle_client* client);

#ifdef __cplusplus
}
#endif

#endif // SKYLELIB_SKYLE_RECORDING_H
