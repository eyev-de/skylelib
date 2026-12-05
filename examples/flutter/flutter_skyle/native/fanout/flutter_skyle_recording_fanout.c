/**
 * @file flutter_skyle_recording_fanout.c
 * @brief Recording subscriber fan-out (see flutter_skyle_recording_fanout.h).
 */

#include "flutter_skyle_recording_fanout.h"

#include <stdlib.h>
#include <string.h>

#include "skyle_recording.h"

#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
static SRWLOCK g_rec_lock = SRWLOCK_INIT;
#define REC_LOCK() AcquireSRWLockExclusive(&g_rec_lock)
#define REC_UNLOCK() ReleaseSRWLockExclusive(&g_rec_lock)
#else
#include <pthread.h>
static pthread_mutex_t g_rec_lock = PTHREAD_MUTEX_INITIALIZER;
#define REC_LOCK() pthread_mutex_lock(&g_rec_lock)
#define REC_UNLOCK() pthread_mutex_unlock(&g_rec_lock)
#endif

#if defined(_WIN32)
#define REC_ATOMIC_ADD(p, v) ((int64_t)InterlockedExchangeAdd64((volatile LONG64*)(p), (LONG64)(v)))
#define REC_ATOMIC_LOAD(p) ((int64_t)InterlockedCompareExchange64((volatile LONG64*)(p), 0, 0))
#define REC_ATOMIC_STORE(p, v) ((void)InterlockedExchange64((volatile LONG64*)(p), (LONG64)(v)))
#else
#define REC_ATOMIC_ADD(p, v) __atomic_fetch_add((p), (v), __ATOMIC_SEQ_CST)
#define REC_ATOMIC_LOAD(p) __atomic_load_n((p), __ATOMIC_SEQ_CST)
#define REC_ATOMIC_STORE(p, v) __atomic_store_n((p), (v), __ATOMIC_SEQ_CST)
#endif

typedef struct {
    int64_t handle;  // 0 = free slot
    int64_t engine_token;
    flutter_skyle_recording_callbacks cbs;
} rec_subscriber;

static rec_subscriber g_rec_subscribers[FLUTTER_SKYLE_RECORDING_MAX_SUBSCRIBERS];
static int64_t g_rec_next_handle = 1;
// Payload bytes handed to Dart and not yet freed. Atomic (not under g_rec_lock): flutter_skyle_recording_free runs as a
// Dart native finalizer during GC and must never wait on a mutex that another thread holds while calling into Dart.
static volatile int64_t g_rec_outstanding = 0;
static uint32_t g_rec_backlog_dropped = 0;

// Copies carry a 16-byte header (their size) so the free function can settle the outstanding counter.
#define REC_BUFFER_HEADER 16u

static uint8_t* rec_alloc(uint32_t length) {
    uint8_t* base = (uint8_t*)malloc((size_t)REC_BUFFER_HEADER + (length > 0 ? length : 1u));
    if (!base) {
        return NULL;
    }
    memcpy(base, &length, sizeof(length));
    return base + REC_BUFFER_HEADER;
}

void flutter_skyle_recording_free(void* ptr) {
    if (!ptr) {
        return;
    }
    uint8_t* base = (uint8_t*)ptr - REC_BUFFER_HEADER;
    uint32_t length = 0;
    memcpy(&length, base, sizeof(length));
    free(base);
    // A free of a buffer handed out before the counter was reset (first subscriber after a remove) may drive it below 0: clamp.
    if (REC_ATOMIC_ADD(&g_rec_outstanding, -(int64_t)length) < (int64_t)length) {
        REC_ATOMIC_STORE(&g_rec_outstanding, 0);
    }
}

static int count_matching_locked(bool data) {
    int n = 0;
    for (int i = 0; i < FLUTTER_SKYLE_RECORDING_MAX_SUBSCRIBERS; i++) {
        const rec_subscriber* sub = &g_rec_subscribers[i];
        if (sub->handle != 0 && (data ? sub->cbs.on_data != NULL : sub->cbs.on_status != NULL)) {
            n++;
        }
    }
    return n;
}

static void on_data_adapter(skyle_client* client, uint8_t kind, uint16_t transfer_id, const uint8_t* data, uint32_t length, void* user_data) {
    (void)client;
    (void)user_data;
    if (!data && length > 0) {
        return;
    }
    REC_LOCK();
    int matching = count_matching_locked(true);
    if (matching > 0 && (uint64_t)REC_ATOMIC_LOAD(&g_rec_outstanding) + (uint64_t)matching * length > FLUTTER_SKYLE_RECORDING_MAX_OUTSTANDING_BYTES) {
        g_rec_backlog_dropped++;
        matching = 0;
    }
    REC_UNLOCK();
    if (matching == 0) {
        return;
    }
    // Copies are made outside the table mutex: a 5 MB memcpy must not stall add/remove or the other adapters.
    uint8_t* copies[FLUTTER_SKYLE_RECORDING_MAX_SUBSCRIBERS];
    int made = 0;
    for (int i = 0; i < matching && i < FLUTTER_SKYLE_RECORDING_MAX_SUBSCRIBERS; i++) {
        uint8_t* copy = rec_alloc(length);
        if (!copy) {
            break;
        }
        if (length > 0) {
            memcpy(copy, data, length);
        }
        copies[made++] = copy;
    }
    int delivered = 0;
    REC_LOCK();
    // The table may have changed since the count: hand out the copies to the subscribers present now
    // (a subscriber added in between gets nothing for this transfer, surplus copies are freed below).
    for (int i = 0; i < FLUTTER_SKYLE_RECORDING_MAX_SUBSCRIBERS && delivered < made; i++) {
        rec_subscriber* sub = &g_rec_subscribers[i];
        if (sub->handle == 0 || !sub->cbs.on_data) {
            continue;
        }
        REC_ATOMIC_ADD(&g_rec_outstanding, (int64_t)length);
        sub->cbs.on_data(kind, transfer_id, copies[delivered], length, sub->cbs.user_data);
        delivered++;
    }
    REC_UNLOCK();
    for (int i = delivered; i < made; i++) {
        uint8_t* base = copies[i] - REC_BUFFER_HEADER;
        free(base);
    }
}

static void on_status_adapter(skyle_client* client, const skyle_recording_status* status, const skyle_recording_host_counters* host, void* user_data) {
    (void)client;
    (void)user_data;
    if (!status || !host) {
        return;
    }

    flutter_skyle_recording_status out;
    memset(&out, 0, sizeof(out));
    out.host_bytes_complete = host->bytes_complete;
    out.eye_sent = status->eye_sent;
    out.eye_dropped = status->eye_dropped;
    out.full_sent = status->full_sent;
    out.full_dropped = status->full_dropped;
    out.bytes_in_window = status->bytes_in_window;
    out.host_eye_complete = host->eye_complete;
    out.host_eye_incomplete = host->eye_incomplete;
    out.host_eye_dropped = host->eye_dropped;
    out.host_full_complete = host->full_complete;
    out.host_full_incomplete = host->full_incomplete;
    out.host_full_dropped = host->full_dropped;
    out.host_chunks_invalid = host->chunks_invalid;
    out.host_chunks_ignored = host->chunks_ignored;
    out.host_payloads_invalid = host->payloads_invalid;
    out.full_frame_interval_ms = status->full_frame_interval_ms;
    out.active = status->active ? 1 : 0;
    out.stop_reason = status->stop_reason;
    out.eye_rate_hz = status->eye_data_rate_hz;

    REC_LOCK();
    out.host_backlog_dropped = g_rec_backlog_dropped;
    if (count_matching_locked(false) > 0) {
        for (int i = 0; i < FLUTTER_SKYLE_RECORDING_MAX_SUBSCRIBERS; i++) {
            rec_subscriber* sub = &g_rec_subscribers[i];
            if (sub->handle != 0 && sub->cbs.on_status) {
                sub->cbs.on_status(out, sub->cbs.user_data);
            }
        }
    }
    REC_UNLOCK();
}

// Align the skylelib consumer with the subscribers present: a data adapter only while somebody wants data
// (otherwise skylelib drops RecordingChunk before allocating), a status adapter only while somebody wants
// status, nothing at all with an empty table. Caller holds g_rec_lock; skylelib's own lock is never held while
// it calls the adapters, so taking it here cannot invert.
static int sync_consumer_locked(skyle_client* client) {
    bool want_data = count_matching_locked(true) > 0;
    bool want_status = count_matching_locked(false) > 0;
    skyle_result result;
    if (!want_data && !want_status) {
        result = skyle_client_set_recording_callbacks(client, NULL);
    } else {
        skyle_recording_callbacks cbs = {
            .on_data = want_data ? on_data_adapter : NULL,
            .on_status = want_status ? on_status_adapter : NULL,
            .user_data = NULL,
        };
        result = skyle_client_set_recording_callbacks(client, &cbs);
    }
    return result == SKYLE_OK ? 0 : -1;
}

int64_t flutter_skyle_add_recording_callbacks(skyle_client* client, const flutter_skyle_recording_callbacks* callbacks, int64_t engine_token) {
    if (!client || !callbacks || (!callbacks->on_data && !callbacks->on_status)) {
        return -1;
    }

    int64_t handle = 0;
    int rc = 0;
    REC_LOCK();
    if (engine_token != 0) {
        for (int i = 0; i < FLUTTER_SKYLE_RECORDING_MAX_SUBSCRIBERS; i++) {
            if (g_rec_subscribers[i].handle != 0 && g_rec_subscribers[i].engine_token == engine_token) {
                memset(&g_rec_subscribers[i], 0, sizeof(rec_subscriber));
            }
        }
    }
    int slot = -1;
    for (int i = 0; i < FLUTTER_SKYLE_RECORDING_MAX_SUBSCRIBERS; i++) {
        if (g_rec_subscribers[i].handle == 0) {
            slot = i;
            break;
        }
    }
    if (slot >= 0) {
        if (count_matching_locked(true) == 0 && count_matching_locked(false) == 0) {
            g_rec_backlog_dropped = 0;
            // Buffers posted to a Dart listener that was closed in the meantime are never freed: start from zero.
            REC_ATOMIC_STORE(&g_rec_outstanding, 0);
        }
        g_rec_subscribers[slot].handle = g_rec_next_handle++;
        g_rec_subscribers[slot].engine_token = engine_token;
        g_rec_subscribers[slot].cbs = *callbacks;
        handle = g_rec_subscribers[slot].handle;
        rc = sync_consumer_locked(client);
        if (rc != 0) {
            memset(&g_rec_subscribers[slot], 0, sizeof(rec_subscriber));
            sync_consumer_locked(client);
        }
    }
    REC_UNLOCK();

    if (handle == 0) {
        return -2;
    }
    return rc == 0 ? handle : -1;
}

int flutter_skyle_remove_recording_callbacks(skyle_client* client, int64_t handle) {
    if (handle <= 0) {
        return -1;
    }
    int result = -1;
    REC_LOCK();
    for (int i = 0; i < FLUTTER_SKYLE_RECORDING_MAX_SUBSCRIBERS; i++) {
        if (g_rec_subscribers[i].handle == handle) {
            memset(&g_rec_subscribers[i], 0, sizeof(rec_subscriber));
            result = 0;
            break;
        }
    }
    if (result == 0 && client) {
        sync_consumer_locked(client);
    }
    REC_UNLOCK();
    return result;
}

void flutter_skyle_recording_fanout_clear(skyle_client* client) {
    REC_LOCK();
    memset(g_rec_subscribers, 0, sizeof(g_rec_subscribers));
    if (client) {
        sync_consumer_locked(client);
    }
    REC_UNLOCK();
}

int flutter_skyle_send_recording_request(skyle_client* client, uint8_t enable, uint16_t full_frame_interval_ms, uint8_t eye_data_rate_hz,
                                         uint8_t flags) {
    if (!client) {
        return -1;
    }
    skyle_recording_request request = {
        .enable = enable != 0,
        .full_frame_interval_ms = full_frame_interval_ms,
        .eye_data_rate_hz = eye_data_rate_hz,
        .flags = flags,
    };
    return (int)skyle_client_send_recording_request(client, &request);
}

bool flutter_skyle_supports_recording(skyle_client* client) {
    return skyle_client_supports_recording(client);
}
