/// What a recording transfer carries.
enum SkyleRecordingKind {
  /// Eye data of one camera frame (sealed).
  eyeData(1),

  /// One full sensor frame (sealed).
  fullFrame(2);

  const SkyleRecordingKind(this.value);

  /// Wire value (RecordingChunk `kind`).
  final int value;

  static SkyleRecordingKind? fromValue(int value) {
    for (final kind in values) {
      if (kind.value == value) return kind;
    }
    return null;
  }
}

/// Why the device stopped recording (RecordingStatus `stopReason`).
enum SkyleRecordingStopReason {
  /// Running, or never started.
  none(0),

  /// The app asked for it (RecordingRequest enable = 0).
  requested(1),

  /// The EAP session ended.
  sessionEnded(2),

  /// Not available: head pose mode, no camera, or a Skyle Link hub client.
  unavailable(3),

  /// The device received no RecordingRequest for 5 s.
  leaseExpired(4),

  /// A reason this library does not know (newer firmware).
  unknown(255);

  const SkyleRecordingStopReason(this.value);

  final int value;

  static SkyleRecordingStopReason fromValue(int value) {
    for (final reason in values) {
      if (reason.value == value) return reason;
    }
    return unknown;
  }
}
