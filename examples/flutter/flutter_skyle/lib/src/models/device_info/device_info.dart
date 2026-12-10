import 'dart:convert';
import 'dart:typed_data';

/// Software install running on the device (DeviceInfo `installState`).
enum SkyleInstallState {
  none(0),
  package(1),
  os(2),
  unknown(0xFF);

  const SkyleInstallState(this.value);
  final int value;

  static SkyleInstallState fromValue(int value) => values.firstWhere((s) => s.value == value, orElse: () => unknown);
}

/// State of the phase-2 copy of the new OS into the second slot (DeviceInfo `secondSlotState`).
enum SkyleSecondSlotState {
  notApplicable(0),
  pending(1),
  running(2),
  done(3),
  failed(4),
  unknown(0xFF);

  const SkyleSecondSlotState(this.value);
  final int value;

  static SkyleSecondSlotState fromValue(int value) => values.firstWhere((s) => s.value == value, orElse: () => unknown);
}

/// One snapshot of the DeviceInfo stream (EAP 0x00F3, protocol 1.2.0): what the device runs and is doing.
///
/// The device sends one right after the stream is enabled and again on every change, e.g. each step of a RAUC OS
/// install ([installProgress], [installMessage]).
class SkyleDeviceInfo {
  const SkyleDeviceInfo({
    required this.layout,
    required this.bootedSlot,
    required this.installState,
    required this.secondSlotState,
    required this.memTotalMiB,
    required this.bootPartitionKiB,
    required this.emmcCid,
    required this.osVersion,
    required this.kernelRelease,
    required this.installProgress,
    required this.installMessage,
    required this.timestamp,
  });

  /// Payload length of layout 1; later layouts only append fields.
  static const layout1Length = 157;

  /// Payload layout (>= 1).
  final int layout;

  /// Booted RAUC slot: 0 = system0, 1 = system1, null unknown.
  final int? bootedSlot;

  final SkyleInstallState installState;
  final SkyleSecondSlotState secondSlotState;

  /// MemTotal in MiB (below the physical RAM size), 0 unknown.
  final int memTotalMiB;

  /// eMMC boot0 hardware partition size in KiB, 0 unknown.
  final int bootPartitionKiB;

  /// eMMC CID as hex (32 characters), empty when unknown.
  final String emmcCid;

  /// OS version, e.g. "SkyleOS v0.0.4", empty when unknown.
  final String osVersion;

  /// Kernel release (uname -r, at most 32 bytes), empty when unknown.
  final String kernelRelease;

  /// Percent of the last RAUC install of this boot (0..100), null unknown. Kept after the install ends, so a failed
  /// install stays visible with [installState] back at none.
  final int? installProgress;

  /// RAUC step of that progress, e.g. "Copying image to rootfs.1", at the end "Installing done." or
  /// "Installing failed."; empty when unknown.
  final String installMessage;

  /// Device timestamp of the message.
  final DateTime timestamp;

  bool get installFailed => installMessage.toLowerCase().contains('failed');

  /// Parses a DeviceInfo payload; null when it is shorter than layout 1 or has layout 0.
  static SkyleDeviceInfo? parse(Uint8List payload, {DateTime? timestamp}) {
    if (payload.length < layout1Length || payload[0] < 1) return null;
    final data = ByteData.sublistView(payload);
    String text(int offset, int length) {
      var end = offset;
      while (end < offset + length && payload[end] != 0) {
        end++;
      }
      return utf8.decode(payload.sublist(offset, end), allowMalformed: true);
    }

    final cid = payload.sublist(12, 28);
    return SkyleDeviceInfo(
      layout: payload[0],
      bootedSlot: payload[1] == 0xFF ? null : payload[1],
      installState: SkyleInstallState.fromValue(payload[2]),
      secondSlotState: SkyleSecondSlotState.fromValue(payload[3]),
      memTotalMiB: data.getUint32(4),
      bootPartitionKiB: data.getUint32(8),
      emmcCid: cid.every((b) => b == 0) ? '' : cid.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
      osVersion: text(28, 32),
      kernelRelease: text(60, 32),
      installProgress: payload[92] == 0xFF ? null : payload[92],
      installMessage: text(93, 64),
      timestamp: timestamp ?? DateTime.now(),
    );
  }

  @override
  String toString() =>
      'SkyleDeviceInfo(os: $osVersion, kernel: $kernelRelease, slot: $bootedSlot, install: ${installState.name}'
      '${installProgress != null ? ' $installProgress% "$installMessage"' : ''})';
}
