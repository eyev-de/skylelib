part of 'skyle_client.dart';

/// Survey recording over EAP (device protocol >= 1.1.0): the device streams per-frame eye data and full sensor frames to the
/// app, end-to-end encrypted (sealed envelopes the host cannot open; only the tag viewer's decryption tool can).
///
/// eyeV-internal (Skyle X only): exported by `package:flutter_skyle/flutter_skyle_internal.dart`, hidden from the public
/// `flutter_skyle.dart` barrel and not documented. The native side is `native/fanout/skyle_recording.h`.
extension SkyleClientRecording on SkyleClient {
  /// Reassembled transfers, opaque sealed envelopes ([SkyleRecordingData]): store them unchanged. Broadcast.
  /// Only this engine receives them, and only while it has a listener on [recordingData] or [recordingStatus];
  /// listen BEFORE [setRecording], chunks arriving without a native consumer are dropped unallocated.
  Stream<SkyleRecordingData> get recordingData => _ffi.recordingDataStream;

  /// Device status (started/stopped, counters) plus host reassembly counters, about once per second. Broadcast.
  Stream<SkyleRecordingStatus> get recordingStatus => _ffi.recordingStatusStream;

  /// True when the last VersionResponse reported protocol version >= 1.1.0 and this client is not a Skyle Link
  /// local-link client (the hub does not route recording in v1).
  bool get supportsRecording => _supportsRecording;

  /// True while the lease timer runs, i.e. between [setRecording] with `enable: true` and the matching disable.
  bool get isRecordingRequested => _isRecordingRequested;

  /// Start, change or stop the recording.
  ///
  /// `enable: true` sends the request immediately and repeats it every second (the device stops after 5 s
  /// without one, also when this app dies); the timer keeps running across reconnects and only sends while the
  /// link is up and [supportsRecording]. A repeat call with different parameters replaces them.
  /// `enable: false` stops the timer and sends one disable. When [supportsRecording] is false, enabling does
  /// nothing (a warning is logged on [SkyleClient.logStream]); if the link is up but the capability is still
  /// unknown (iOS asks for no version on its own), a version request is made first and awaited (up to 2 s).
  ///
  /// [fullFrameIntervalMs] 0 = no full frames (full frames are always full sensor resolution); [eyeDataRateHz] 0 = device
  /// default (30). [syntheticEyeData] is a developer test pattern.
  Future<void> setRecording({
    required bool enable,
    int fullFrameIntervalMs = 1000,
    int eyeDataRateHz = 30,
    bool syntheticEyeData = false,
  }) => _setRecording(enable: enable, fullFrameIntervalMs: fullFrameIntervalMs, eyeDataRateHz: eyeDataRateHz, syntheticEyeData: syntheticEyeData);
}
