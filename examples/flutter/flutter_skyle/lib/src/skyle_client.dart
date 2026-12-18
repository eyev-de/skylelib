/// High-level Skyle client API for eye tracking
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import 'ffi/skyle_client_ffi.dart';
import 'models/models.dart';
import 'models/recording/recording_data.dart';
import 'models/recording/recording_status.dart';

part 'skyle_client_recording.dart';

abstract class SkyleGaze {
  Stream<GazesData> get gazeDataStream;
  Future<void> enableGaze(bool enable);
}

abstract class SkylePositioning {
  Stream<FaceData> get positioningDataStream;
  Future<void> enablePositioning(bool enable);
}

abstract class SkylePositioningExtensionStream {
  /// The PositioningExtension (glasses and per-eye state) of every positioning frame while [SkylePositioning.enablePositioning] is on,
  /// emitted right before the frame's [FaceData]. tailLength 0 (glasses unknown) on firmware without the extension.
  Stream<SkylePositioningExtension> get positioningExtensionStream;
}

abstract class SkyleVersion {
  Future<VersionData> requestVersion();
}

abstract class SkyleCalibration {
  Stream<CalibrationMessage> get calibrationStream;
  Future<void> startCalibration(CalibrationConfig config);
  Future<void> collectCalibrationPoints({int? index});
  Future<void> abortCalibration();
}

abstract class SkyleVideo {
  Stream<VideoFrame> get videoDataStream;
  Future<void> enableVideo(bool enable);
}

abstract class SkyleFileUpload {
  Stream<FileUploadStatus> get fileStatusStream;
  Stream<FileUploadProgress> uploadFile(Uint8List fileData, String devicePath);
  void cancelUpload();
}

abstract class SkyleDeviceLogging {
  /// Log lines streamed from the firmware (only delivered while logging
  /// has been enabled via [enableDeviceLogging]).
  Stream<SkyleLogMessage> get deviceLogStream;
  Future<void> enableDeviceLogging(bool enable);
}

abstract class SkyleDeviceInfoStream {
  /// DeviceInfo snapshots (OS version, kernel, booted slot, install state with RAUC progress), delivered while the
  /// stream is enabled via [enableDeviceInfo]: one right after the enable, then one on every change.
  Stream<SkyleDeviceInfo> get deviceInfoStream;
  Future<void> enableDeviceInfo(bool enable);
}

abstract class SkyleControl {
  Stream<ControlData> get controlDataStream;
  Future<void> enableControl(bool enable);
  Future<void> sendControl(ControlMessage message);

  /// Send the client's display info (resolution in px, physical size in mm)
  /// to the device. Fire-and-forget; safe to call even if not yet connected —
  /// the value is cached and resent automatically once the link is ready.
  Future<void> sendDisplayInfo(DisplayInfo info);

  /// Most recently set display info (may not yet have been sent).
  DisplayInfo? get displayInfo;

  /// Send the host description (tablet family + model id) to the device so it
  /// can pick its camera power tier (iPad Pro 60 fps, everything else 30 fps).
  /// Fire-and-forget; safe to call before the link is up — the value is
  /// cached and resent on every (re)connect because the device resets the
  /// tier when a session ends.
  Future<void> sendHostInfo(HostInfo info);

  /// Most recently set host info (may not yet have been sent).
  HostInfo? get hostInfo;

  /// Ask the device for an explicit camera frame-rate tier instead of the one
  /// it derives from [sendHostInfo]. [TrackingPowerTier.defaultTier] hands the
  /// choice back to the device. Fire-and-forget; safe to call before the link
  /// is up - the value is cached and resent on every (re)connect because the
  /// device forgets it when a session ends.
  Future<void> sendTrackingPowerMode(TrackingPowerTier tier);

  /// Most recently set tracking power tier (may not yet have been sent).
  TrackingPowerTier? get trackingPowerTier;

  ControlData get controlData;

  /// True once the device has pushed its control state in the current link
  /// session, i.e. [controlData] reflects the device rather than the default.
  /// Resets when the link drops. Late subscribers use it to decide whether
  /// [controlData] can seed their view without waiting for the next push.
  bool get hasReceivedControl;

  bool get isStandbyEnabled;
  bool get isAutoPauseEnabled;
  bool get isPauseEnabled;
  TrackingMode get trackingMode;
  int get gazeFilter;
  int get fixationFilter;
  bool get isAssistiveTouchEnabled;
  bool get showTrackingDetails;
  bool get isHidEnabled;
  bool get isEthernetEnabled;

  set isStandbyEnabled(bool value);
  set isAutoPauseEnabled(bool value);
  set isPauseEnabled(bool value);
  set trackingMode(TrackingMode value);
  set gazeFilter(int value);
  set fixationFilter(int value);
  set isAssistiveTouchEnabled(bool value);
  set showTrackingDetails(bool value);
  set isHidEnabled(bool value);
  set isEthernetEnabled(bool value);

  set isAssistiveTouchAndHidEnabled(bool value);

  void defaultFilter();
}

/// Runs hash + native malloc+memcpy in a background isolate.
/// Must be top-level (not a closure or method) for [compute].
(int, Uint8List) _prepareUploadData(Uint8List fileData) {
  final hash = sha256.convert(fileData);
  final nativeData = malloc<Uint8>(fileData.length);
  if (nativeData == nullptr) return (0, Uint8List(0));
  nativeData.asTypedList(fileData.length).setAll(0, fileData);
  return (nativeData.address, Uint8List.fromList(hash.bytes));
}

/// High-level Skyle client for eye tracking device communication
///
/// Usage:
/// ```dart
/// final client = SkyleClient();
/// await client.initialize();
/// await client.connect();
///
/// // Listen to gaze data
/// client.gazeStream.listen((gaze) {
///   print('Gaze: ${gaze.gazeX}, ${gaze.gazeY}');
/// });
///
/// // Enable gaze streaming
/// await client.enableGaze(true);
/// ```
class SkyleClient
    implements SkyleControl, SkyleGaze, SkylePositioning, SkyleVideo, SkyleVersion, SkyleCalibration, SkyleFileUpload, SkyleDeviceLogging, SkyleDeviceInfoStream, SkylePositioningExtensionStream {
  final SkyleClientFfi _ffi = SkyleClientFfi();
  bool _initialized = false;
  DisplayInfo? _displayInfo;
  HostInfo? _hostInfo;
  TrackingPowerTier? _trackingPowerTier;
  StreamSubscription<ConnectionState>? _stateSub;

  // Survey recording lease: the parameters while a recording is wanted, re-sent every second.
  Timer? _recordingTimer;
  ({int intervalMs, int rateHz, int flags})? _recordingParams;
  StreamSubscription<ControlData>? _controlIngestSub;
  final StreamController<ControlData> _controlDataController = StreamController<ControlData>.broadcast();

  // True once the device has pushed a control message in the current link
  // session. Reset when the link drops so we never echo stale cached values
  // back to the device on reconnect (which would overwrite its persisted
  // state — the very bug this gate exists to prevent).
  bool _hasReceivedControl = false;

  // Writes issued before the device has pushed its current state are stored
  // here as field-level deltas (functions applied via ControlData.copyWith).
  // On the next ingest we fold them onto the device-fresh ControlData, emit
  // the merged view, and send one coalesced sendControl back. This preserves
  // user intent across reconnect races without risking the ControlData.empty()
  // clobber described above. Later writes to the same field supersede earlier
  // ones by insertion order.
  final List<ControlData Function(ControlData)> _pendingDeltas = [];

  // ==========================================================================
  // Public Streams
  // ==========================================================================

  /// Stream of gaze data (60 Hz when enabled)
  @override
  Stream<GazesData> get gazeDataStream => _ffi.gazeDataStream;

  /// Stream of positioning data (60 Hz when enabled)
  @override
  Stream<FaceData> get positioningDataStream => _ffi.positioningDataStream;

  /// Glasses and per-eye state per positioning frame, see [SkylePositioningExtensionStream].
  @override
  Stream<SkylePositioningExtension> get positioningExtensionStream => _ffi.positioningExtensionStream;

  /// Stream of video frames (raw JPEG/MJPEG data)
  @override
  Stream<VideoFrame> get videoDataStream => _ffi.videoDataStream;

  /// Stream of control state updates
  @override
  Stream<ControlData> get controlDataStream => _controlDataController.stream;

  /// Unified stream of calibration messages
  @override
  Stream<CalibrationMessage> get calibrationStream => _ffi.calibrationStream;

  /// Stream of file transfer status messages from the device
  @override
  Stream<FileUploadStatus> get fileStatusStream => _ffi.fileStatusStream;

  /// Stream of connection state changes
  Stream<ConnectionState> get stateStream => _ffi.stateStream;

  /// Current connection state read synchronously from the native client.
  /// Use to seed new listeners: [stateStream] only carries transitions, so a
  /// listener created after the link came up would otherwise never see a value.
  ConnectionState get currentState => _ffi.currentState;

  /// Stream of error messages
  Stream<String> get errorStream => _ffi.errorStream;

  /// Stream of diagnostic log messages emitted by the client (both the
  /// high-level API and the FFI layer). Useful for surfacing internal state
  /// transitions in an in-app log console.
  Stream<SkyleLogMessage> get logStream => _ffi.logStream;

  /// Log lines streamed from the firmware itself (source = `'device'`).
  /// Only delivered while [enableDeviceLogging] has been turned on.
  @override
  Stream<SkyleLogMessage> get deviceLogStream => _ffi.deviceLogStream;
  @override
  Stream<SkyleDeviceInfo> get deviceInfoStream => _ffi.deviceInfoStream;

  /// Skyle Link eye-control suspension changes (broadcast). Emits whenever a
  /// client takes or releases the suspension lease (or its connection dies).
  /// Sources per mode: hub owner - the hub's SUSPEND_CHANGED events;
  /// local-link client - the skyle_link suspend callback. On every fan-out
  /// platform (Android, macOS, Windows, Linux) the native layer fans both out
  /// to each engine's subscriber slot. Seed new listeners from
  /// [currentSuspensionState]; this stream only carries changes.
  Stream<SkyleLinkSuspendState> get suspensionStream => _ffi.suspensionStream;

  /// Current Skyle Link suspension state, read from the native cached state.
  /// Not suspended when Skyle Link is unused or unsupported.
  SkyleLinkSuspendState get currentSuspensionState => _ffi.currentSuspensionState;

  /// Skyle Link HOST_CONTROL commands received while this process serves the
  /// hub (broadcast). Only the hub owner receives them - a local-link client
  /// sends via [sendHostControl] instead. Commands, not state: there is no
  /// seed, nothing is cached, and the last writer wins at the receiver.
  Stream<SkyleLinkHostControl> get hostControlStream => _ffi.hostControlStream;

  /// Skyle Link hub client presence changes (broadcast). Only the hub owner
  /// receives them; the disconnect events carry the app id a
  /// restore-on-disconnect policy keys on. Events, not state - no seed.
  Stream<SkyleLinkClientEvent> get linkClientStream => _ffi.linkClientStream;

  /// The hub-hosting app's published control states (HOST_STATE) while this
  /// process is a link client - what Skyle X actually shows, not what was
  /// commanded. Emits on changes only, plus an unknown entry (value null) per
  /// control when the link to the hub is gone. Seed from [hostState].
  Stream<SkyleLinkHostState> get hostStateStream => _ffi.hostStateStream;

  /// Visibility changes of the hub-hosting app's overlays (menu bar, pointer
  /// overlay) as reported by that app. Emits on changes only; seed new
  /// listeners from [hostVisibility] / [isHostMenuBarVisible] /
  /// [isHostPointerVisible]. Never emits as hub owner or on direct USB.
  Stream<SkyleLinkHostVisibility> get hostVisibilityStream => _ffi.hostVisibilityStream;

  /// Last published value of a hub-hosting app control; null when unknown.
  Uint8List? hostState(int controlId) => _ffi.hostState(controlId);

  /// Reported visibility of a hub-hosting app overlay: true visible, false
  /// hidden, null unknown (not a link client, hub without HOST_STATE
  /// support - see [hubSupportsHostState] - nothing reported yet, or the link
  /// to the hub died).
  bool? hostVisibility(int controlId) => _ffi.hostVisibility(controlId);

  /// Reported visibility of the hub-hosting app's menu bar (null = unknown).
  bool? get isHostMenuBarVisible => hostVisibility(SkyleLinkHostControlId.menuBar);

  /// Reported visibility of the hub-hosting app's pointer overlay (null = unknown).
  bool? get isHostPointerVisible => hostVisibility(SkyleLinkHostControlId.pointerOverlay);

  /// True while linked to a hub that publishes HOST_STATE; false as hub
  /// owner, on direct USB, or against an older hub (visibility then stays
  /// unknown forever).
  bool get hubSupportsHostState => _ffi.hubSupportsHostState;

  void _log(LogLevel level, String message) {
    _ffi.emitLog(level, 'SkyleClient', message);
  }

  // ==========================================================================
  // Lifecycle
  // ==========================================================================

  /// Skyle Link identity used when [initialize] is called without an explicit
  /// `identity` (e.g. by the flutter_skyle_riverpod providers). Set it BEFORE
  /// the first initialize - typically early in main(). Only consulted on
  /// desktop (see [initialize]); null means the native defaults apply
  /// (third-party app id, default tier).
  static SkyleLinkIdentity? defaultIdentity;

  /// Initialize the client (call once at app startup).
  ///
  /// Transport selection (direct USB vs Skyle Link socket) is fully automatic:
  /// the native supervisor elects the hub owner among local apps, dials as a
  /// client otherwise, and swaps a running session live on handovers - the
  /// application only observes a DISCONNECTED -> LINK_SYNCED blip.
  ///
  /// [identity] is this app's Skyle Link identity (HELLO app id + priority
  /// tier). Resolution order: an explicit [identity] wins, else
  /// [defaultIdentity], else null (native defaults - third-party app id,
  /// default tier). Platform behavior:
  /// - Desktop (macOS/Windows/Linux): the resolved identity is published and
  ///   the supervisor is enabled.
  /// - Android: ignored - the Kotlin layer owns identity and supervisor
  ///   (SkyleUsbHost publishes skylex; SDK apps use manifest meta-data).
  /// - iOS: ignored - the supervisor is disabled there.
  void initialize({SkyleLinkIdentity? identity}) {
    if (_initialized) {
      return;
    }

    // Initialize FFI bindings
    SkyleClientFfi.initializeBindings();

    // Create native client
    _ffi.create();

    // Skyle Link automatic transport supervisor (desktop only - Android's
    // platform layer owns it, and a late Dart set_identity would clobber the
    // service-published skylex identity; iOS runs without a supervisor).
    // Runs once per engine under the subscriber fan-out: enable is idempotent,
    // and a sub-window engine initializing with a null identity skips
    // set_identity entirely, so it can never clobber the identity published
    // by the engine that supplied one.
    if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
      _ffi.configureLinkSupervisor(identity ?? defaultIdentity);
    }

    // Single ingest path for device control messages. Updates the cached
    // `_controlData`, marks the link as having received state, flushes any
    // deltas queued while gated, and forwards to the public broadcast stream.
    // Done here (not in the getter) so every control message is observed
    // exactly once regardless of how many subscribers the getter has.
    _controlIngestSub = _ffi.controlDataStream.listen((event) {
      final hadPending = _pendingDeltas.isNotEmpty;
      _log(
        LogLevel.information,
        'control stream: ingest at=${event.isAssistiveTouchEnabled} hid=${event.isHidEnabled} '
        'pause=${event.isPauseEnabled} mode=${event.trackingMode} pending=${_pendingDeltas.length} '
        'firstAfterReady=${!_hasReceivedControl}',
      );
      var effective = event;
      if (hadPending) {
        for (final delta in _pendingDeltas) {
          effective = delta(effective);
        }
        _pendingDeltas.clear();
        _log(
          LogLevel.information,
          'control stream: applied pending deltas -> at=${effective.isAssistiveTouchEnabled} '
          'hid=${effective.isHidEnabled}',
        );
      }

      _controlData = effective;
      _hasReceivedControl = true;
      _controlDataController.add(effective);

      // If the user (or a side-effect) issued writes while we were gated,
      // push the merged result back to the device. The device will echo its
      // now-updated state, which flows through this same listener.
      if (hadPending) {
        _log(LogLevel.information, 'control stream: sending merged state back to device');
        sendControl(effective);
      }
    });

    // Resend cached display info every time the link becomes ready so the
    // device always has the latest client display dimensions after connect
    // / reconnect / hot restart. Also drop the control-seen flag when the
    // link is not ready so we wait for the device to push its persisted
    // state again before accepting any setter writes.
    _stateSub = _ffi.stateStream.listen((state) {
      if (!state.isReady) {
        _hasReceivedControl = false;
      }
      if (state.isReady && _displayInfo != null) {
        try {
          _ffi.sendDisplayInfo(_displayInfo!);
        } catch (e) {
          _log(LogLevel.error, 'auto-send display info failed: $e');
        }
      }
      if (state.isReady && _hostInfo != null) {
        try {
          _ffi.sendHostInfo(_hostInfo!);
        } catch (e) {
          _log(LogLevel.error, 'auto-send host info failed: $e');
        }
      }
      if (state.isReady && _trackingPowerTier != null) {
        try {
          _ffi.sendTrackingPowerMode(_trackingPowerTier!);
        } catch (e) {
          _log(LogLevel.error, 'auto-send tracking power mode failed: $e');
        }
      }
    });

    _initialized = true;
  }

  /// Dispose the client and cleanup resources
  Future<void> dispose() async {
    if (!_initialized) return;

    _stopRecordingLease(sendDisable: true);

    try {
      // Fan-out engines share the process-wide native client, so an engine's
      // teardown must not stop the shared transport (destroy() below removes
      // only this engine's subscriber). Android keeps the call for plugin-only
      // runs; while the transport is host-owned the native layer no-ops it.
      if (Platform.isAndroid || !_ffi.sharesNativeClient) await disconnect();
    } catch (_) {}

    await _stateSub?.cancel();
    _stateSub = null;

    await _controlIngestSub?.cancel();
    _controlIngestSub = null;
    _pendingDeltas.clear();
    await _controlDataController.close();

    _ffi.destroy();
    _initialized = false;
  }

  void _checkInitialized() {
    if (!_initialized) {
      throw StateError('Client not initialized - call initialize() first');
    }
  }

  // ==========================================================================
  // Connection Control
  // ==========================================================================

  /// Connect to the device and start background thread
  Future<void> connect() async {
    _checkInitialized();

    // While the Skyle Link supervisor runs a local link (socket to another
    // process's hub), the USB connect path would replace that transport.
    if (_ffi.isLocalLink) {
      _log(LogLevel.debug, 'connect() skipped - local Skyle Link transport is active');
      return;
    }

    _log(LogLevel.information, 'Starting connect...');

    _log(LogLevel.debug, 'Calling FFI connect...');
    final result = _ffi.connect();
    _log(LogLevel.debug, 'FFI connect result: $result');
    if (result != 0) {
      final error = _ffi.getLastError() ?? 'Unknown error';
      throw SkyleException('Connect failed: $error (code: $result)');
    }
    _log(LogLevel.information, 'Connect complete');
  }

  /// Disconnect from the device
  Future<void> disconnect() async {
    _checkInitialized();

    final result = _ffi.disconnect();
    if (result != 0) {
      final error = _ffi.getLastError() ?? 'Unknown error';
      throw SkyleException('Disconnect failed: $error (code: $result)');
    }
  }

  /// Get current connection state
  ConnectionState get state {
    _checkInitialized();
    return _ffi.getState();
  }

  /// True if ready to send/receive messages (LinkSynced state)
  bool get isReady => state.isReady;

  /// True if connected (any state except disconnected/error)
  bool get isConnected => state.isConnected;

  // ==========================================================================
  // Skyle Link (multi-app sharing)
  // ==========================================================================

  /// Request ([suspended] = true) or release (false) the eye-control
  /// suspension lease. Local-link client mode only: returns false and does
  /// nothing when this process is the hub owner or not in local mode (the
  /// hub-hosting app suspends by reacting to [suspensionStream], not by
  /// leasing from itself). The result of the request arrives as a
  /// SUSPEND_STATE broadcast on [suspensionStream].
  Future<bool> setEyeControlSuspended(bool suspended) async {
    if (!_initialized) {
      return false;
    }
    if (_ffi.isHubOwner) {
      _log(LogLevel.warning, 'setEyeControlSuspended ignored - this process is the hub owner');
      return false;
    }
    if (!_ffi.isLocalLink) {
      _log(LogLevel.warning, 'setEyeControlSuspended ignored - not in local-link mode');
      return false;
    }
    final result = _ffi.setLinkSuspended(suspended);
    if (result != 0) {
      _log(LogLevel.warning, 'setEyeControlSuspended($suspended) failed (code $result)');
    }
    return result == 0;
  }

  /// Send a fire-and-forget HOST_CONTROL command to the app hosting the hub
  /// (Skyle X). Local-link client mode only: returns false and does nothing
  /// when this process is the hub owner or not in local mode. No reply, no
  /// lease - unknown control ids are ignored by the receiver and the last
  /// writer wins. [value] layout is per control id (see
  /// [SkyleLinkHostControlId]); the typed helpers below cover the well-known
  /// ids.
  Future<bool> sendHostControl(int controlId, [Uint8List? value]) async {
    if (!_initialized) {
      return false;
    }
    if (_ffi.isHubOwner) {
      _log(LogLevel.warning, 'sendHostControl ignored - this process is the hub owner');
      return false;
    }
    if (!_ffi.isLocalLink) {
      _log(LogLevel.warning, 'sendHostControl ignored - not in local-link mode');
      return false;
    }
    final result = _ffi.sendHostControl(controlId, value ?? Uint8List(0));
    if (result != 0) {
      _log(LogLevel.warning, 'sendHostControl($controlId) failed (code $result)');
    }
    return result == 0;
  }

  /// Show or completely hide the hub-hosting app's menu bar (hiding also
  /// disables its pause edge). The host restores a hidden menu bar when this
  /// app disconnects.
  Future<bool> setHostMenuBarVisible(bool visible) => sendHostControl(SkyleLinkHostControlId.menuBar, Uint8List.fromList([visible ? 1 : 0]));

  /// Show or hide the hub-hosting app's pointer overlay (hiding also disables
  /// snap-to-item and the left/right edges). The host restores a hidden
  /// overlay when this app disconnects.
  Future<bool> setHostPointerVisible(bool visible) => sendHostControl(SkyleLinkHostControlId.pointerOverlay, Uint8List.fromList([visible ? 1 : 0]));

  /// Bring the hub-hosting app to the foreground and start a calibration.
  /// [points] 0 sends no value byte (the host's default point count applies),
  /// otherwise pass a point count the host supports (5 or 9).
  Future<bool> startHostCalibration({int points = 0}) =>
      sendHostControl(SkyleLinkHostControlId.startCalibration, points > 0 ? Uint8List.fromList([points]) : null);

  /// Hosting-app side (Skyle X): publish the ACTUAL state of a control so
  /// link clients can read it back ([hostState] / [hostVisibility] there).
  /// Call it after applying, refusing, or restoring a host-control command
  /// and whenever the user changes the element in the app itself. Process-wide
  /// and mode independent: the value is stored natively, pushed to the hub
  /// while this process owns it, and seeded into every later hub - so it is
  /// safe to call at startup before the supervisor has elected an owner. Not a
  /// command: it changes nothing in other apps. Returns false only when the
  /// native library lacks HOST_STATE support or the value is out of bounds
  /// (max 64 bytes, max 16 distinct control ids).
  Future<bool> publishHostState(int controlId, [Uint8List? value]) async {
    if (!_initialized) {
      return false;
    }
    final result = _ffi.publishHostState(controlId, value ?? Uint8List(0));
    if (result != 0) {
      _log(LogLevel.warning, 'publishHostState($controlId) failed (code $result)');
    }
    return result == 0;
  }

  /// [publishHostState] with the u8 visible layout of the visibility controls.
  Future<bool> publishHostVisibility(int controlId, bool visible) => publishHostState(controlId, Uint8List.fromList([visible ? 1 : 0]));

  /// Report the hosting app's actual menu bar visibility to link clients.
  Future<bool> publishMenuBarVisibility(bool visible) => publishHostVisibility(SkyleLinkHostControlId.menuBar, visible);

  /// Report the hosting app's actual pointer overlay visibility to link clients.
  Future<bool> publishPointerVisibility(bool visible) => publishHostVisibility(SkyleLinkHostControlId.pointerOverlay, visible);

  /// Orderly Skyle Link handover for the app's quit path - call it BEFORE
  /// tearing the app down, then exit.
  ///
  /// Disables the Skyle Link supervisor: as hub owner it sends BYE(handover)
  /// to every link client, stops the hub and releases the USB device so a
  /// waiting app can take the tracker over; as link client it closes the local
  /// link. Android additionally stops the process-wide USB host
  /// (SkyleUsbHost.stop()) and clears native host ownership. Desktop
  /// (macOS/Windows/Linux) waits - bounded, default 2500 ms - until the
  /// supervisor reports DISABLED, so the tracker is free the moment this
  /// returns. Without this call a quitting hub owner just drops its TCP
  /// connections and USB handle with the process: clients still recover, but
  /// only through their loss detection instead of an announced handover.
  /// No-op on iOS (no supervisor). Eye tracking is off afterwards.
  static Future<void> stopUsbHost({Duration timeout = const Duration(milliseconds: 2500)}) => SkyleClientFfi.stopUsbHost(timeout: timeout);

  /// FOR TESTING ONLY - never call this from production code paths.
  ///
  /// iOS: makes the plugin treat its open EASession as dead, the same way a
  /// real stream error / end does: the session is closed (the connection state
  /// goes down to [ConnectionState.disconnected]) and the plugin reopens a
  /// fresh session after a short backoff (0.5s, 1s, 2s, 4s, then every 5s while
  /// the accessory stays attached), which brings the state back to
  /// [ConnectionState.linkSynced]. Lets you verify the recovery on a real
  /// device without unplugging the tracker.
  ///
  /// Returns true when a session was open and the failure was injected; false
  /// on every other platform (no-op), when no session is open, or on error.
  static Future<bool> debugSimulateTransportFailure() => SkyleClientFfi.debugSimulateTransportFailure();

  // ==========================================================================
  // Feature Control
  // ==========================================================================

  /// Enable or disable gaze streaming
  ///
  /// When enabled, [gazeStream] will emit data at 30-60 Hz
  @override
  Future<void> enableGaze(bool enable) async {
    _checkInitialized();
    if (!isReady) {
      _log(LogLevel.warning, 'Not ready to send/receive messages');
      return;
    }

    final result = _ffi.enableGaze(enable);
    if (result != 0) {
      final error = _ffi.getLastError() ?? 'Unknown error';
      throw SkyleException('Enable gaze failed: $error (code: $result)');
    }
  }

  /// Enable or disable video streaming
  @override
  Future<void> enableVideo(bool enable) async {
    _checkInitialized();
    if (!isReady) {
      _log(LogLevel.warning, 'Not ready to send/receive messages');
      return;
    }

    final result = _ffi.enableVideo(enable);
    if (result != 0) {
      final error = _ffi.getLastError() ?? 'Unknown error';
      throw SkyleException('Enable video failed: $error (code: $result)');
    }
  }

  bool get _supportsRecording => _initialized && _ffi.supportsRecording;

  bool get _isRecordingRequested => _recordingParams != null;

  Future<void> _setRecording({
    required bool enable,
    int fullFrameIntervalMs = 1000,
    int eyeDataRateHz = 30,
    bool syntheticEyeData = false,
  }) async {
    _checkInitialized();
    if (!enable) {
      _stopRecordingLease(sendDisable: true);
      return;
    }
    if (!_supportsRecording && isReady && !_ffi.isLocalLink) {
      // The capability comes from a VersionResponse. Desktop and Android heartbeat one every 500 ms; iOS push mode has
      // no tick, so nothing asks for one after the session opens: ask now (a timeout leaves support unknown = false).
      try {
        await _ffi.requestVersion();
      } catch (_) {}
    }
    if (!_supportsRecording) {
      _log(LogLevel.warning, 'setRecording(enable: true) ignored - the device does not report protocol >= 1.1.0 (or this is a local-link client)');
      return;
    }

    _recordingParams = (
      intervalMs: fullFrameIntervalMs.clamp(0, 0xFFFF),
      rateHz: eyeDataRateHz.clamp(0, 0xFF),
      flags: syntheticEyeData ? 1 : 0,
    );
    _sendRecordingRequest();
    _recordingTimer ??= Timer.periodic(const Duration(milliseconds: 1000), (_) => _sendRecordingRequest());
  }

  void _stopRecordingLease({required bool sendDisable}) {
    final wasRequested = _recordingParams != null;
    _recordingTimer?.cancel();
    _recordingTimer = null;
    _recordingParams = null;
    if (sendDisable && wasRequested && _initialized && isReady && _supportsRecording) {
      try {
        _ffi.sendRecordingRequest(enable: false, fullFrameIntervalMs: 0, eyeDataRateHz: 0, flags: 0);
      } catch (e) {
        _log(LogLevel.warning, 'recording disable failed: $e');
      }
    }
  }

  void _sendRecordingRequest() {
    final params = _recordingParams;
    if (params == null || !_initialized || !isReady || !_supportsRecording) return;
    try {
      final result = _ffi.sendRecordingRequest(
        enable: true,
        fullFrameIntervalMs: params.intervalMs,
        eyeDataRateHz: params.rateHz,
        flags: params.flags,
      );
      if (result != 0) {
        _log(LogLevel.warning, 'recording request failed (code $result)');
      }
    } catch (e) {
      _log(LogLevel.warning, 'recording request failed: $e');
    }
  }

  /// Enable or disable streaming of firmware log lines.
  ///
  /// When enabled, the device pushes its `ILogger`-emitted lines to
  /// [deviceLogStream] (severity Information and above, ~511-byte UTF-8 max).
  @override
  Future<void> enableDeviceLogging(bool enable) async {
    _checkInitialized();
    if (!isReady) {
      _log(LogLevel.warning, 'Not ready to send/receive messages');
      return;
    }

    final result = _ffi.enableLogging(enable);
    if (result != 0) {
      final error = _ffi.getLastError() ?? 'Unknown error';
      throw SkyleException('Enable device logging failed: $error (code: $result)');
    }
  }

  /// Enable or disable the DeviceInfo stream (protocol 1.2.0). The stream ends with the connection: enable it after
  /// every (re)connect. Firmware before 1.2.0 ignores the request and [deviceInfoStream] stays silent.
  @override
  Future<void> enableDeviceInfo(bool enable) async {
    _checkInitialized();
    if (!isReady) {
      _log(LogLevel.warning, 'Not ready to send/receive messages');
      return;
    }

    final result = _ffi.enableDeviceInfo(enable);
    if (result != 0) {
      final error = _ffi.getLastError() ?? 'Unknown error';
      throw SkyleException('Enable device info failed: $error (code: $result)');
    }
  }

  /// Enable or disable positioning streaming
  ///
  /// When enabled, [positioningStream] will emit data at 30 Hz
  @override
  Future<void> enablePositioning(bool enable) async {
    _checkInitialized();
    if (!isReady) {
      _log(LogLevel.warning, 'Not ready to send/receive messages');
      return;
    }

    final result = _ffi.enablePositioning(enable);
    if (result != 0) {
      final error = _ffi.getLastError() ?? 'Unknown error';
      throw SkyleException('Enable positioning failed: $error (code: $result)');
    }
  }

  /// Request device version string
  ///
  /// Result will be emitted on [versionStream]
  @override
  Future<VersionData> requestVersion() {
    _checkInitialized();
    if (!isReady) {
      _log(LogLevel.warning, 'Not ready to send/receive messages');
      return Future.value(
        VersionData(firmware: '', serial: BigInt.zero, isDemoDevice: false, deviceType: 0, devicePlatform: 0, deviceGeneration: 0, protocolVersion: ''),
      );
    }

    return _ffi.requestVersion();
  }

  /// Request control state
  ///
  /// When enabled, [controlStream] will emit control data
  @override
  Future<void> enableControl(bool enable) async {
    _checkInitialized();
    if (!isReady) {
      _log(LogLevel.warning, 'Not ready to send/receive messages');
      return;
    }

    final result = _ffi.enableControl(enable);
    if (result != 0) {
      final error = _ffi.getLastError() ?? 'Unknown error';
      throw SkyleException('Enable control stream failed: $error (code: $result)');
    }
  }

  @override
  Future<void> sendControl(ControlMessage message) async {
    _checkInitialized();
    if (!isReady) {
      _log(LogLevel.warning, 'Not ready to send/receive messages (isConnected=$isConnected, state=$state)');
      return;
    }

    final result = _ffi.sendControl(message);
    if (result != 0) {
      final error = _ffi.getLastError() ?? 'Unknown error';
      throw SkyleException('Send control request failed: $error (code: $result)');
    }
  }

  @override
  DisplayInfo? get displayInfo => _displayInfo;

  @override
  Future<void> sendDisplayInfo(DisplayInfo info) async {
    _checkInitialized();
    // Cache so we can auto-resend on (re)connect.
    _displayInfo = info;

    if (!isReady) {
      // Will be sent by the stateStream listener once the link is ready.
      return;
    }

    final result = _ffi.sendDisplayInfo(info);
    if (result != 0) {
      final error = _ffi.getLastError() ?? 'Unknown error';
      throw SkyleException('Send display info failed: $error (code: $result)');
    }
  }

  @override
  HostInfo? get hostInfo => _hostInfo;

  @override
  Future<void> sendHostInfo(HostInfo info) async {
    _checkInitialized();
    // Cache so we can auto-resend on (re)connect; the device drops the host
    // tier with the session.
    _hostInfo = info;

    if (!isReady) {
      // Will be sent by the stateStream listener once the link is ready.
      return;
    }

    final result = _ffi.sendHostInfo(info);
    if (result != 0) {
      final error = _ffi.getLastError() ?? 'Unknown error';
      throw SkyleException('Send host info failed: $error (code: $result)');
    }
  }

  @override
  TrackingPowerTier? get trackingPowerTier => _trackingPowerTier;

  @override
  Future<void> sendTrackingPowerMode(TrackingPowerTier tier) async {
    _checkInitialized();
    // Cache so we can auto-resend on (re)connect; the device drops the
    // explicit tier with the session.
    _trackingPowerTier = tier;

    if (!isReady) {
      // Will be sent by the stateStream listener once the link is ready.
      return;
    }

    final result = _ffi.sendTrackingPowerMode(tier);
    if (result != 0) {
      final error = _ffi.getLastError() ?? 'Unknown error';
      throw SkyleException('Send tracking power mode failed: $error (code: $result)');
    }
  }

  ControlData _controlData = ControlData.empty();

  @override
  ControlData get controlData => _controlData;

  @override
  bool get hasReceivedControl => _hasReceivedControl;

  @override
  bool get isStandbyEnabled => _controlData.isStandbyEnabled;

  @override
  bool get isAutoPauseEnabled => _controlData.isAutoPauseEnabled;

  @override
  bool get isPauseEnabled => _controlData.isPauseEnabled;

  @override
  TrackingMode get trackingMode => _controlData.trackingMode;

  @override
  int get gazeFilter => _controlData.gazeFilter;

  @override
  int get fixationFilter => _controlData.fixationFilter;

  @override
  bool get isAssistiveTouchEnabled => _controlData.isAssistiveTouchEnabled;

  @override
  bool get showTrackingDetails => _controlData.showTrackingDetails;

  @override
  bool get isHidEnabled => _controlData.isHidEnabled;

  @override
  bool get isEthernetEnabled => _controlData.isEthernetEnabled;

  // All setters funnel through _write, which either sends immediately (when
  // the device has already pushed its current state) or queues the delta for
  // the next ingest to fold onto a device-fresh ControlData. This prevents
  // the ControlData.empty() clobber: a write queued before first ingest never
  // becomes a full message built on top of the empty default.
  void _write(ControlData Function(ControlData) delta) {
    if (_hasReceivedControl) {
      _controlData = delta(_controlData);
      _log(
        LogLevel.information,
        'control write: send immediate at=${_controlData.isAssistiveTouchEnabled} '
        'hid=${_controlData.isHidEnabled} pause=${_controlData.isPauseEnabled} mode=${_controlData.trackingMode}',
      );
      sendControl(_controlData);
    } else {
      _pendingDeltas.add(delta);
      _log(
        LogLevel.information,
        'control write: queued delta (no device state yet) pendingCount=${_pendingDeltas.length}',
      );
    }
  }

  @override
  set isStandbyEnabled(bool value) => _write((c) => c.copyWith(isStandbyEnabled: value));

  @override
  set isAutoPauseEnabled(bool value) => _write((c) => c.copyWith(isAutoPauseEnabled: value));

  @override
  set isPauseEnabled(bool value) => _write((c) => c.copyWith(isPauseEnabled: value));

  @override
  set trackingMode(TrackingMode value) => _write((c) => c.copyWith(trackingMode: value));

  @override
  set gazeFilter(int value) => _write((c) => c.copyWith(gazeFilter: value));

  @override
  set fixationFilter(int value) => _write((c) => c.copyWith(fixationFilter: value));

  @override
  set isAssistiveTouchEnabled(bool value) => _write((c) => c.copyWith(isAssistiveTouchEnabled: value));

  @override
  set showTrackingDetails(bool value) => _write((c) => c.copyWith(showTrackingDetails: value));

  @override
  set isHidEnabled(bool value) => _write((c) => c.copyWith(isHidEnabled: value));

  @override
  set isEthernetEnabled(bool value) => _write((c) => c.copyWith(isEthernetEnabled: value));

  @override
  set isAssistiveTouchAndHidEnabled(bool value) => _write((c) => c.copyWith(isAssistiveTouchEnabled: value, isHidEnabled: value));

  @override
  void defaultFilter() => _write((c) => c.copyWith(gazeFilter: 5, fixationFilter: 30));

  // ==========================================================================
  // File Upload
  // ==========================================================================

  /// Upload a file to the device.
  ///
  /// Chunking, size validation, and the StartFile/FileData/EndFile sequence
  /// are all handled by the C library. Dart only needs to pass the raw bytes,
  /// compute the SHA-256 hash, and wait for the device's final status.
  ///
  /// [fileData] - Raw file bytes to upload.
  /// [devicePath] - Destination path on the device.
  ///
  /// Returns a stream of [FileUploadProgress] events.
  /// Listen to the stream to track progress; it completes when the device
  /// reports success or failure (or after a timeout scaled to file size).
  @override
  Stream<FileUploadProgress> uploadFile(Uint8List fileData, String devicePath) async* {
    _checkInitialized();
    if (!isReady) {
      throw SkyleException('Not connected to device');
    }

    // Offload hash computation + native memory copy to a background isolate
    // so the UI thread doesn't freeze for large files (500MB+ = ~300-500ms).
    // malloc uses the system allocator, so the pointer is valid across isolates.
    final prepared = await compute(_prepareUploadData, fileData);

    final (dataAddress, hashBytes) = prepared;
    if (dataAddress == 0) {
      throw SkyleException('Failed to allocate native memory for file data');
    }

    // Trivial main-thread work: pass the pointer to native (instant FFI call)
    final nativeData = Pointer<Uint8>.fromAddress(dataAddress);
    final nativeHash = calloc<Uint8>(32);
    if (nativeHash == nullptr) {
      malloc.free(nativeData);
      throw SkyleException('Failed to allocate memory for hash');
    }
    try {
      nativeHash.asTypedList(32).setAll(0, hashBytes);
      final result = _ffi.uploadFile(nativeData, fileData.length, devicePath, nativeHash);
      if (result != 0) {
        // Native did NOT take ownership — free here
        malloc.free(nativeData);
        throw SkyleException('File upload start failed (code: $result)');
      }
      // Native took ownership of nativeData — do NOT free it
    } finally {
      calloc.free(nativeHash);
    }

    // Scale timeout with file size: 3min base + 5s per MB
    final fileMb = (fileData.length / (1024 * 1024)).ceil();
    final timeoutDuration = Duration(seconds: 180 + fileMb * 5);

    // Wrap the broadcast fileStatusStream in a local single-subscription
    // controller so the timer can inject a synthetic FAILED event and close
    // the stream even after the upload thread has already exited (in which
    // case cancelUpload() is a no-op and the broadcast stream stays open).
    final localController = StreamController<FileUploadStatus>();
    final sub = fileStatusStream.listen(
      (status) {
        if (!localController.isClosed) localController.add(status);
      },
      onError: (Object e, StackTrace st) {
        if (!localController.isClosed) localController.addError(e, st);
      },
      cancelOnError: false,
    );

    bool timedOut = false;
    final timeout = Timer(timeoutDuration, () {
      timedOut = true;
      _ffi.cancelUpload(); // cancels upload thread if still running
      // Force-close the local stream so the await-for exits even if the
      // upload thread has already finished and no more events are coming.
      if (!localController.isClosed) {
        localController.add(FileUploadStatus(status: FileTransferStatus.failed, errorMessage: 'Upload timed out (${timeoutDuration.inSeconds}s)'));
        localController.close();
      }
    });

    try {
      await for (final status in localController.stream) {
        yield FileUploadProgress(
          bytesSent: status.isProgress ? (fileData.length * status.progress / 100).round() : fileData.length,
          totalBytes: fileData.length,
          chunksSent: 0,
          totalChunks: 0,
          deviceProgress: status.progress,
          deviceStatus: status.status,
          errorMessage: status.errorMessage,
        );

        if (status.isSuccess) {
          return;
        }

        if (status.isFailed) {
          if (timedOut) {
            throw SkyleException('Upload timed out waiting for device confirmation');
          }
          throw SkyleException('Upload failed: ${status.errorMessage}');
        }
      }
    } finally {
      timeout.cancel();
      await sub.cancel();
      if (!localController.isClosed) await localController.close();
    }
  }

  @override
  void cancelUpload() {
    _checkInitialized();
    _ffi.cancelUpload();
  }

  // ==========================================================================
  // Calibration Control
  // ==========================================================================

  /// Start calibration process
  ///
  /// [config] - Calibration configuration (point count, screen dimensions)
  ///
  /// Listen to [calibrationStream] for:
  /// - [NextCalibrationPointMessage] - points to display
  /// - [ProgressCalibrationPointMessage] - collection progress (0-255, 255 = point complete)
  /// - [PausedCalibrationMessage] - no usable frames for the current point, the next progress message means it resumed
  /// - [AbortCalibrationMessage] - the device aborted the calibration
  /// - [FinishedCalibrationMessage] - calibration complete with results; [CalibrationResult.details] (newer firmware)
  ///   says whether it succeeded and why not, without details every point at quality 0 means it failed. A refused
  ///   calibration (another client calibrates, invalid configuration) also ends in a failed [FinishedCalibrationMessage]
  ///
  /// Call [collectCalibrationPoints] when user is ready for each point
  ///
  /// Throws [SkyleNotReadyException] when the link is not ready, so no calibration was started and no message will
  /// arrive on [calibrationStream].
  @override
  Future<void> startCalibration(CalibrationConfig config) async {
    _checkInitialized();
    if (!isReady) {
      _log(LogLevel.warning, 'Not ready to send/receive messages - calibration not started');
      throw SkyleNotReadyException('Start calibration failed: eye tracker link not ready');
    }

    final result = _ffi.startCalibration(config);
    if (result != 0) {
      final error = _ffi.getLastError() ?? 'Unknown error';
      throw SkyleException('Start calibration failed: $error (code: $result)');
    }
  }

  /// Signal ready for next calibration point
  ///
  /// Call this after displaying the calibration point to the user. [index] is the [CalibrationPoint.index] of the
  /// [NextCalibrationPointMessage] being confirmed (its sequence index); newer firmware then rejects a stale
  /// confirmation for a different point, older firmware ignores the index. Without [index] the legacy message is sent.
  @override
  Future<void> collectCalibrationPoints({int? index}) async {
    _checkInitialized();
    if (!isReady) {
      _log(LogLevel.warning, 'Not ready to send/receive messages');
      return;
    }
    if (index != null && (index < 0 || index > 255)) {
      throw ArgumentError.value(index, 'index', 'must fit one byte (0-255)');
    }

    final result = _ffi.collectCalibrationPoints(index: index);
    if (result != 0) {
      final error = _ffi.getLastError() ?? 'Unknown error';
      throw SkyleException('Collect calibration points failed: $error (code: $result)');
    }
  }

  /// Abort calibration process
  @override
  Future<void> abortCalibration() async {
    _checkInitialized();
    if (!isReady) {
      _log(LogLevel.warning, 'Not ready to send/receive messages');
      return;
    }

    final result = _ffi.abortCalibration();
    if (result != 0) {
      final error = _ffi.getLastError() ?? 'Unknown error';
      throw SkyleException('Abort calibration failed: $error (code: $result)');
    }
  }
}

/// Exception thrown by SkyleClient operations
class SkyleException implements Exception {
  final String message;

  SkyleException(this.message);

  @override
  String toString() => 'SkyleException: $message';
}

/// Thrown when a request needs a ready link (see [SkyleClient.isReady]) but the eye tracker is not connected yet.
class SkyleNotReadyException extends SkyleException {
  SkyleNotReadyException(super.message);

  @override
  String toString() => 'SkyleNotReadyException: $message';
}
