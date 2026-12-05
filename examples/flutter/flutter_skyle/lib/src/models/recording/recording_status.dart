import '../../ffi/ffi_structs.dart';
import 'recording_kind.dart';

/// Host-side reassembly counters since this engine subscribed to the recording streams.
class SkyleRecordingHostCounters {
  /// Transfers delivered per kind.
  final int eyeComplete;
  final int fullComplete;

  /// Transfers that never completed (superseded by a newer one, 2 s without a chunk, evicted, inconsistent chunks).
  /// Never delivered short.
  final int eyeIncomplete;
  final int fullIncomplete;

  /// Complete transfers discarded because the native delivery queue was full.
  final int eyeDropped;
  final int fullDropped;

  /// Chunks rejected by the bounds checks / duplicates and late chunks that were ignored.
  final int chunksInvalid;
  final int chunksIgnored;

  /// Complete transfers whose payload failed the parse (lengths, w*h*c, channels); not delivered, not in `*Complete`.
  final int payloadsInvalid;

  /// Transfers not handed to Dart because Dart still held too many undelivered native buffers.
  final int backlogDropped;

  /// Bytes of all complete transfers.
  final int bytesComplete;

  const SkyleRecordingHostCounters({
    this.eyeComplete = 0,
    this.eyeIncomplete = 0,
    this.eyeDropped = 0,
    this.fullComplete = 0,
    this.fullIncomplete = 0,
    this.fullDropped = 0,
    this.chunksInvalid = 0,
    this.chunksIgnored = 0,
    this.payloadsInvalid = 0,
    this.backlogDropped = 0,
    this.bytesComplete = 0,
  });

  @override
  String toString() =>
      'SkyleRecordingHostCounters(eye $eyeComplete ok/$eyeIncomplete incomplete/$eyeDropped dropped, '
      'full $fullComplete ok/$fullIncomplete incomplete/$fullDropped dropped, invalid chunks $chunksInvalid, invalid payloads $payloadsInvalid, ignored $chunksIgnored, '
      'backlog $backlogDropped, $bytesComplete bytes)';
}

/// RecordingStatus from the device (sent on start/stop and every second while recording) plus the host counters.
class SkyleRecordingStatus {
  final bool active;

  /// Raw wire value of the stop reason; see [stopReasonKind].
  final int stopReason;

  /// Device counters since the recording started.
  final int eyeSent;
  final int eyeDropped;
  final int fullSent;
  final int fullDropped;

  /// Effective parameters on the device.
  final int fullFrameIntervalMs;
  final int eyeRateHz;

  /// Bytes the device sent in the last 1 s window.
  final int bytesInWindow;

  final SkyleRecordingHostCounters host;

  const SkyleRecordingStatus({
    required this.active,
    required this.stopReason,
    required this.eyeSent,
    required this.eyeDropped,
    required this.fullSent,
    required this.fullDropped,
    required this.fullFrameIntervalMs,
    required this.eyeRateHz,
    required this.bytesInWindow,
    required this.host,
  });

  SkyleRecordingStopReason get stopReasonKind => SkyleRecordingStopReason.fromValue(stopReason);

  factory SkyleRecordingStatus.fromNative(FlutterSkyleRecordingStatus s) {
    return SkyleRecordingStatus(
      active: s.active != 0,
      stopReason: s.stopReason,
      eyeSent: s.eyeSent,
      eyeDropped: s.eyeDropped,
      fullSent: s.fullSent,
      fullDropped: s.fullDropped,
      fullFrameIntervalMs: s.fullFrameIntervalMs,
      eyeRateHz: s.eyeRateHz,
      bytesInWindow: s.bytesInWindow,
      host: SkyleRecordingHostCounters(
        eyeComplete: s.hostEyeComplete,
        eyeIncomplete: s.hostEyeIncomplete,
        eyeDropped: s.hostEyeDropped,
        fullComplete: s.hostFullComplete,
        fullIncomplete: s.hostFullIncomplete,
        fullDropped: s.hostFullDropped,
        chunksInvalid: s.hostChunksInvalid,
        chunksIgnored: s.hostChunksIgnored,
        payloadsInvalid: s.hostPayloadsInvalid,
        backlogDropped: s.hostBacklogDropped,
        bytesComplete: s.hostBytesComplete,
      ),
    );
  }

  @override
  String toString() =>
      'SkyleRecordingStatus(active=$active, stop=$stopReasonKind, eye sent $eyeSent/dropped $eyeDropped, full sent $fullSent/dropped $fullDropped, '
      '${fullFrameIntervalMs}ms eye ${eyeRateHz}Hz, $bytesInWindow B/s, host=$host)';
}
