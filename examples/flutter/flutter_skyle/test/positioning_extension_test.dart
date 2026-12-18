import 'dart:typed_data';

import 'package:flutter_skyle/flutter_skyle.dart';
import 'package:flutter_test/flutter_test.dart';

// Same bytes as the firmware's mfi-tests TestPositioningResponseExtension and skylelib's test_positioning_extension.c:
// P(glasses) 0.75 -> present, left usable 0.875 -> open, right usable 0.25 -> not usable.
final _golden = Uint8List.fromList([0x3F, 0x40, 0x00, 0x00, 0x02, 0x3F, 0x60, 0x00, 0x00, 0x01, 0x3E, 0x80, 0x00, 0x00, 0x02]);
final _t = DateTime.fromMillisecondsSinceEpoch(1000);

void main() {
  test('golden tail', () {
    final ext = SkylePositioningExtension.parse(_golden, timestamp: _t);
    expect(ext.tailLength, 15);
    expect(ext.hasGlasses, isTrue);
    expect(ext.hasEyeState, isTrue);
    expect(ext.glasses, GlassesState.present);
    expect(ext.glassesProbability, 0.75);
    expect(ext.leftEye, SkyleEyeState.open);
    expect(ext.leftEyeUsable, 0.875);
    expect(ext.rightEye, SkyleEyeState.notUsable);
    expect(ext.rightEyeUsable, 0.25);
    expect(ext.timestamp, _t);
  });

  test('no extension (old firmware) is unknown', () {
    final ext = SkylePositioningExtension.parse(Uint8List(0), timestamp: _t);
    expect(ext.hasGlasses, isFalse);
    expect(ext.hasEyeState, isFalse);
    expect(ext.glasses, GlassesState.unknown);
    expect(ext.glassesProbability, -1.0);
    expect(ext.leftEye, SkyleEyeState.unknown);
    expect(ext.rightEyeUsable, -1.0);
  });

  test('glasses-only tail (5 bytes) has no eye state', () {
    final ext = SkylePositioningExtension.parse(Uint8List.sublistView(_golden, 0, 5), timestamp: _t);
    expect(ext.hasGlasses, isTrue);
    expect(ext.hasEyeState, isFalse);
    expect(ext.glasses, GlassesState.present);
    expect(ext.leftEye, SkyleEyeState.unknown);
    expect(ext.leftEyeUsable, -1.0);
  });

  test('a tail shorter than the glasses fields is no extension', () {
    final ext = SkylePositioningExtension.parse(Uint8List.sublistView(_golden, 0, 4), timestamp: _t);
    expect(ext.tailLength, 4);
    expect(ext.hasGlasses, isFalse);
    expect(ext.glasses, GlassesState.unknown);
  });

  test('a longer tail (later firmware) keeps the known fields', () {
    final ext = SkylePositioningExtension.parse(Uint8List.fromList([..._golden, 0xCD, 0xCD, 0xCD]), timestamp: _t);
    expect(ext.tailLength, 18);
    expect(ext.glasses, GlassesState.present);
    expect(ext.rightEye, SkyleEyeState.notUsable);
  });

  test('wire values', () {
    expect(GlassesState.fromValue(0), GlassesState.unknown);
    expect(GlassesState.fromValue(1), GlassesState.none);
    expect(GlassesState.fromValue(2), GlassesState.present);
    expect(GlassesState.fromValue(7), GlassesState.unknown, reason: 'unknown future values map to unknown');
    expect(SkyleEyeState.fromValue(0), SkyleEyeState.unknown);
    expect(SkyleEyeState.fromValue(1), SkyleEyeState.open);
    expect(SkyleEyeState.fromValue(2), SkyleEyeState.notUsable);
    expect(SkyleEyeState.fromValue(9), SkyleEyeState.unknown);
  });
}
