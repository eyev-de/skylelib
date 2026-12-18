/// Riverpod providers for the Skyle client
/// Optional - you can also use SkyleClient directly without Riverpod
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_skyle/flutter_skyle.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'skyle_providers.g.dart';

/// Singleton Skyle client notifier that preserves state across hot restarts.
/// Uses a static instance to maintain the USB connection through restarts.
@Riverpod(keepAlive: true)
class SkyleClientInstance extends _$SkyleClientInstance {
  /// Static instance persists across hot restarts
  static SkyleClient? _instance;

  @override
  SkyleClient build() {
    if (_instance != null) {
      debugPrint('skyleClient: Returning existing instance ${_instance.hashCode}');
      return _instance!;
    }

    final client = SkyleClient();
    _instance = client;
    debugPrint('skyleClient: Set _instance to ${client.hashCode}');

    client.initialize();
    debugPrint('skyleClient: Client initialized');

    return client;
  }

}

/// Convenience provider for backwards compatibility
@Riverpod(keepAlive: true)
SkyleClient skyleClient(Ref ref) {
  return ref.watch(skyleClientInstanceProvider);
}

@Riverpod(keepAlive: true)
SkyleControl skyleControl(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  return client as SkyleControl;
}

@Riverpod(keepAlive: true)
SkyleGaze skyleGaze(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  return client as SkyleGaze;
}

@Riverpod(keepAlive: true)
SkylePositioning skylePositioning(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  return client as SkylePositioning;
}

@Riverpod(keepAlive: true)
SkyleVersion skyleVersion(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  return client as SkyleVersion;
}

@Riverpod(keepAlive: true)
SkyleCalibration skyleCalibration(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  return client as SkyleCalibration;
}

@Riverpod(keepAlive: true)
SkyleDeviceLogging skyleDeviceLogging(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  return client as SkyleDeviceLogging;
}

/// Stream provider for gaze data
@Riverpod(keepAlive: true)
Stream<GazesData> skyleGazeDataStream(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  return client.gazeDataStream;
}

/// Stream provider for positioning data
@Riverpod(keepAlive: true)
Stream<FaceData> skylePositioningDataStream(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  return client.positioningDataStream;
}

/// Stream provider for the positioning extension (glasses and per-eye state), one event right before each positioning frame.
/// Fields the firmware does not send keep their defaults (unknown, -1): check [SkylePositioningExtension.hasGlasses] and
/// [SkylePositioningExtension.hasEyeState] before using them.
@Riverpod(keepAlive: true)
Stream<SkylePositioningExtension> skylePositioningExtensionStream(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  return client.positioningExtensionStream;
}

/// Stream provider for video data (raw pixel frames with dimensions)
@Riverpod(keepAlive: true)
Stream<VideoFrame> skyleVideoDataStream(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  return client.videoDataStream;
}

@Riverpod(keepAlive: true)
SkyleVideo skyleVideo(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  return client as SkyleVideo;
}

/// Stream provider for connection state.
/// Seeded with the current native state: after an in-process engine recreation
/// (hot restart, activity relaunch) the native client may already be
/// LINK_SYNCED and the stream alone would never emit for this engine.
@Riverpod(keepAlive: true)
Stream<ConnectionState> skyleConnectionStateStream(Ref ref) async* {
  final client = ref.watch(skyleClientProvider);
  yield client.currentState;
  yield* client.stateStream;
}

/// Stream provider for the Skyle Link eye-control suspension state.
/// Seeded with the current native cached state (a suspension may already be
/// active when this engine subscribes), then follows every change broadcast
/// by the hub / local link.
@Riverpod(keepAlive: true)
Stream<SkyleLinkSuspendState> skyleSuspension(Ref ref) async* {
  final client = ref.watch(skyleClientProvider);
  yield client.currentSuspensionState;
  yield* client.suspensionStream;
}

/// Stream provider for Skyle Link HOST_CONTROL commands received while this
/// process serves the hub. Commands, not state - deliberately unseeded
/// (unlike [skyleSuspension] there is nothing to seed from).
@Riverpod(keepAlive: true)
Stream<SkyleLinkHostControl> skyleHostControl(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  return client.hostControlStream;
}

/// Stream provider for Skyle Link hub client presence changes
/// (connect/disconnect) while this process serves the hub. Events, not
/// state - deliberately unseeded; disconnects carry the app id a
/// restore-on-disconnect policy keys on.
@Riverpod(keepAlive: true)
Stream<SkyleLinkClientEvent> skyleLinkClients(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  return client.linkClientStream;
}

/// Stream provider for the hub-hosting app's reported visibility of one
/// overlay ([SkyleLinkHostControlId.menuBar] / [SkyleLinkHostControlId.pointerOverlay])
/// while this process is a link client: true visible, false hidden, null
/// unknown. Seeded with the current native cached value, then follows every
/// change; returns to null when the link to the hub is gone.
@Riverpod(keepAlive: true)
Stream<bool?> skyleHostVisibility(Ref ref, int controlId) async* {
  final client = ref.watch(skyleClientProvider);
  yield client.hostVisibility(controlId);
  yield* client.hostVisibilityStream.where((event) => event.controlId == controlId).map((event) => event.visible);
}

/// Current connection state (from stream)
@Riverpod(keepAlive: true)
ConnectionState skyleConnectionState(Ref ref) {
  return ref.watch(skyleConnectionStateStreamProvider).value ?? ConnectionState.disconnected;
}

/// Stream provider for control data. The device pushes control state only on
/// a control-stream enable and on changes, so a subscriber created after that
/// push would otherwise sit in loading until the next change. Seeded with the
/// client's cached state when the device has already pushed it in the current
/// link session (never with the pre-push default), then follows every push.
@Riverpod(keepAlive: true)
Stream<ControlData> skyleControlDataStream(Ref ref) async* {
  final client = ref.watch(skyleClientProvider);
  if (client.hasReceivedControl) yield client.controlData;
  yield* client.controlDataStream;
}

/// Current control data
@Riverpod(keepAlive: true)
ControlData skyleCurrentControlData(Ref ref) {
  ref.watch(skyleControlDataStreamProvider);
  final client = ref.watch(skyleClientProvider);
  return client.controlData;
}

/// Stream provider for calibration messages
@Riverpod(keepAlive: true)
Stream<CalibrationMessage> skyleCalibrationStream(Ref ref) async* {
  final client = ref.watch(skyleClientProvider);
  yield* client.calibrationStream;
}

/// Future provider for version info - waits for connection before requesting
@Riverpod(keepAlive: true)
Future<VersionData> skyleVersionData(Ref ref) async {
  final connectionState = ref.watch(skyleConnectionStateProvider);
  if (!connectionState.isReady) {
    // Wait for linkSynced state via stream
    final client = ref.watch(skyleClientProvider);
    await client.stateStream.firstWhere((s) => s.isReady);
  }
  final client = ref.read(skyleClientProvider);
  return client.requestVersion();
}

/// Stream provider for errors
@Riverpod(keepAlive: true)
Stream<String> skyleErrorStream(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  return client.errorStream;
}

/// Stream provider for diagnostic log messages emitted by the Dart layer
/// (both the high-level API and the FFI layer). Distinct from
/// [skyleDeviceLogStreamProvider], which carries firmware log lines.
@Riverpod(keepAlive: true)
Stream<SkyleLogMessage> skyleLogStream(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  return client.logStream;
}

/// Stream provider for firmware log lines (source = `'device'`).
/// Only emits while [SkyleDeviceLogging.enableDeviceLogging] has been turned on.
@Riverpod(keepAlive: true)
Stream<SkyleLogMessage> skyleDeviceLogStream(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  return client.deviceLogStream;
}

/// DeviceInfo snapshots (OS version, kernel, booted slot, install state with RAUC progress; protocol 1.2.0).
/// Enables the stream on every link sync (the device ends it with the connection) and emits null when the link is
/// gone, so a snapshot of the previous connection is never shown as current. Stays silent against older firmware.
@Riverpod(keepAlive: true)
Stream<SkyleDeviceInfo?> skyleDeviceInfoStream(Ref ref) {
  final client = ref.watch(skyleClientProvider);
  final controller = StreamController<SkyleDeviceInfo?>();

  Future<void> enable() async {
    try {
      await client.enableDeviceInfo(true);
    } catch (_) {
      // Retried at the next link sync.
    }
  }

  final infoSub = client.deviceInfoStream.listen(controller.add);
  final stateSub = client.stateStream.listen((state) {
    if (state.isReady) {
      enable();
    } else if (!state.isConnected) {
      controller.add(null);
    }
  });
  if (client.isReady) enable();

  ref.onDispose(() {
    infoSub.cancel();
    stateSub.cancel();
    controller.close();
  });
  return controller.stream;
}
