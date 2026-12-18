import 'dart:typed_data';

/// Glasses state of the positioning extension (wire values 0, 1, 2; the firmware applies the threshold).
enum GlassesState {
  /// The classifier has not run on this face yet, no face, or the firmware sends no extension.
  unknown,

  /// No glasses.
  none,

  /// Glasses or sunglasses.
  present;

  static GlassesState fromValue(int value) => switch (value) {
        1 => GlassesState.none,
        2 => GlassesState.present,
        _ => GlassesState.unknown,
      };
}

/// Per-eye state of the positioning extension (wire values 0, 1, 2). The firmware decides it from the iris model's
/// P(eye usable) and its threshold; this is the same decision that gates the eye's gaze.
enum SkyleEyeState {
  /// The eye was not tracked this frame, or the firmware sends no eye fields.
  unknown,

  /// The eye is usable for gaze.
  open,

  /// Below the usable threshold: closed or occluded (the iris model cannot tell which).
  notUsable;

  static SkyleEyeState fromValue(int value) => switch (value) {
        1 => SkyleEyeState.open,
        2 => SkyleEyeState.notUsable,
        _ => SkyleEyeState.unknown,
      };
}

/// The PositioningExtension of one positioning frame (EAP 0x00B1, the tail after the 384-byte face). Emitted for every
/// positioning frame, right before its [FaceData]. [tailLength] is the number of bytes after the face: 0 when the device
/// sent none (firmware without the extension). A field is valid when the tail covers it, otherwise it has its default;
/// bytes after the known fields (a later firmware) are ignored.
class SkylePositioningExtension {
  /// Size of the glasses fields (probability f32 + state u8) at the start of the tail.
  static const int glassesSize = 5;

  /// Size of the glasses and per-eye fields (each eye: usable f32 + state u8).
  static const int eyesSize = 15;

  final int tailLength;
  final GlassesState glasses;

  /// P(glasses) 0..1, -1 when unknown.
  final double glassesProbability;

  final SkyleEyeState leftEye;

  /// P(left eye usable) 0..1 from the iris model, -1 when unknown.
  final double leftEyeUsable;

  final SkyleEyeState rightEye;

  /// P(right eye usable) 0..1 from the iris model, -1 when unknown.
  final double rightEyeUsable;

  /// Device timestamp of the positioning frame.
  final DateTime timestamp;

  const SkylePositioningExtension({
    required this.tailLength,
    required this.glasses,
    required this.glassesProbability,
    required this.leftEye,
    required this.leftEyeUsable,
    required this.rightEye,
    required this.rightEyeUsable,
    required this.timestamp,
  });

  /// True when the firmware sent the glasses fields; false means it cannot send them (not "no glasses").
  bool get hasGlasses => tailLength >= glassesSize;

  /// True when the firmware sent the per-eye fields.
  bool get hasEyeState => tailLength >= eyesSize;

  /// Parses the tail bytes after the face (big-endian), with the same length rule as the C parser.
  factory SkylePositioningExtension.parse(Uint8List tail, {required DateTime timestamp}) {
    final data = ByteData.sublistView(tail);
    final hasGlasses = tail.length >= glassesSize;
    final hasEyes = tail.length >= eyesSize;
    return SkylePositioningExtension(
      tailLength: tail.length,
      glassesProbability: hasGlasses ? data.getFloat32(0) : -1.0,
      glasses: hasGlasses ? GlassesState.fromValue(data.getUint8(4)) : GlassesState.unknown,
      leftEyeUsable: hasEyes ? data.getFloat32(5) : -1.0,
      leftEye: hasEyes ? SkyleEyeState.fromValue(data.getUint8(9)) : SkyleEyeState.unknown,
      rightEyeUsable: hasEyes ? data.getFloat32(10) : -1.0,
      rightEye: hasEyes ? SkyleEyeState.fromValue(data.getUint8(14)) : SkyleEyeState.unknown,
      timestamp: timestamp,
    );
  }

  @override
  String toString() => 'SkylePositioningExtension(tailLength: $tailLength, glasses: ${glasses.name}, p: ${glassesProbability.toStringAsFixed(2)}, '
      'left: ${leftEye.name} ${leftEyeUsable.toStringAsFixed(2)}, right: ${rightEye.name} ${rightEyeUsable.toStringAsFixed(2)})';
}
