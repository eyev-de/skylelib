import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_skyle/flutter_skyle.dart';
import 'package:flutter_test/flutter_test.dart';

// Same golden payload as firmware mfi-tests DeviceInfoMessageTests and skylelib tests/test_device_info.c.
Uint8List _golden() {
  final p = Uint8List(157);
  p.setAll(0, [0x01, 0x01, 0x02, 0xFF, 0x00, 0x00, 0x07, 0x6D, 0x00, 0x00, 0x10, 0x00]);
  p.setAll(12, [0x45, 0x01, 0x00, 0x44, 0x47, 0x34, 0x30, 0x30, 0x38, 0x01, 0x23, 0x45, 0x67, 0x89, 0x0a, 0x00]);
  p.setAll(28, utf8.encode('SkyleOS v0.0.4'));
  p.setAll(60, utf8.encode('5.15.71-bsp-yocto-nxp-i.mx8mp-pd'));
  p[92] = 40;
  p.setAll(93, utf8.encode('Copying image to rootfs.1'));
  return p;
}

void main() {
  test('parses the layout-1 golden payload', () {
    final info = SkyleDeviceInfo.parse(_golden())!;
    expect(info.layout, 1);
    expect(info.bootedSlot, 1);
    expect(info.installState, SkyleInstallState.os);
    expect(info.secondSlotState, SkyleSecondSlotState.unknown);
    expect(info.memTotalMiB, 1901);
    expect(info.bootPartitionKiB, 4096);
    expect(info.emmcCid, '45010044473430303801234567890a00');
    expect(info.osVersion, 'SkyleOS v0.0.4');
    expect(info.kernelRelease, '5.15.71-bsp-yocto-nxp-i.mx8mp-pd');
    expect(info.installProgress, 40);
    expect(info.installMessage, 'Copying image to rootfs.1');
    expect(info.installFailed, isFalse);
  });

  test('maps unknown values to null and empty', () {
    final p = Uint8List(157)
      ..[0] = 1
      ..[1] = 0xFF
      ..[2] = 0xFF
      ..[92] = 0xFF;
    final info = SkyleDeviceInfo.parse(p)!;
    expect(info.bootedSlot, isNull);
    expect(info.installState, SkyleInstallState.unknown);
    expect(info.secondSlotState, SkyleSecondSlotState.notApplicable);
    expect(info.installProgress, isNull);
    expect(info.emmcCid, isEmpty);
    expect(info.osVersion, isEmpty);
  });

  test('accepts longer layouts and rejects short or layout-0 payloads', () {
    final longer = Uint8List(165)..setAll(0, _golden());
    longer[0] = 2;
    expect(SkyleDeviceInfo.parse(longer)?.layout, 2);
    expect(SkyleDeviceInfo.parse(_golden().sublist(0, 156)), isNull);
    expect(SkyleDeviceInfo.parse(_golden()..[0] = 0), isNull);
  });

  test('a failed install stays visible', () {
    final p = _golden()
      ..[2] = 0
      ..fillRange(93, 157, 0)
      ..setAll(93, utf8.encode('Installing failed.'));
    final info = SkyleDeviceInfo.parse(p)!;
    expect(info.installState, SkyleInstallState.none);
    expect(info.installFailed, isTrue);
  });
}
