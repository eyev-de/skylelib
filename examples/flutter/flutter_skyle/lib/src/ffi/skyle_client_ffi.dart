/// FFI wrapper for the Skyle client
/// Manages native client lifecycle and callbacks
library;

import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:ffi';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;
import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';

import 'skyle_client_bindings.dart';
import 'ffi_structs.dart';
import '../models/models.dart';
import '../models/recording/recording_data.dart';
import '../models/recording/recording_status.dart';

/// FFI wrapper for the native Skyle client
/// Handles native library loading, callback registration, and memory management
class SkyleClientFfi {
  static SkyleClientBindings? _bindings;
  static const _methodChannel = MethodChannel('flutter_skyle/usb');

  Pointer<SkyleClientNative>? _clientPtr;
  Pointer<FlutterSkyleCallbacks>? _callbacksPtr;

  // Track if we've been destroyed to prevent double-destroy
  bool _isDestroyed = false;

  // Multi-engine fan-out: this engine's native subscriber handle.
  // 0 = not registered via the subscriber API.
  int _subscriberHandle = 0;

  /// True when the multi-engine subscriber API is used: all pull-mode
  /// platforms (Android, macOS, Windows, Linux), where several Flutter
  /// engines (main window + overlays/sub-windows) share one process-wide
  /// native client and each registers its own callback subscriber. iOS stays
  /// single-slot push mode; a null lookup (older shim binary) degrades a
  /// desktop platform to the legacy single-slot flow.
  bool get _useSubscriberApi {
    if (Platform.isIOS) return false;
    final bindings = _bindings;
    if (bindings == null) return false;
    return Platform.isAndroid ? bindings.addCallbacks != null : bindings.addCallbacksEngine != null;
  }

  /// True when this engine shares the process-wide native client through the
  /// subscriber fan-out. Engine teardown must then only remove this engine's
  /// subscription, never stop the shared transport (see [SkyleClient.dispose]).
  bool get sharesNativeClient => _useSubscriberApi;

  /// Subscriber engine token: the native engine id, which identifies the
  /// ENGINE (not the Dart isolate) and therefore survives a hot restart -
  /// exactly the case where the native table still holds the previous
  /// isolate's dead subscriber. The token is passed to
  /// flutter_skyle_add_callbacks_engine on every fan-out platform, whose
  /// same-token re-add reaps that stale entry (Android reaps via Kotlin too).
  /// Falls back to 0 when no engine id is available (tests); the native side
  /// then skips reaping and behaves like a plain add.
  static int _engineToken() => PlatformDispatcher.instance.engineId ?? 0;

  // NativeCallable listeners (for callbacks from native threads)
  NativeCallable<DartGazeCallback>? _gazeCallable;
  NativeCallable<DartPositioningCallback>? _positioningCallable;
  NativeCallable<DartVersionCallback>? _versionCallable;
  NativeCallable<DartControlCallback>? _controlCallable;
  NativeCallable<DartCalibrationPointCallback>? _calibrationPointCallable;
  NativeCallable<DartCalibrationProgressCallback>? _calibrationProgressCallable;
  NativeCallable<DartCalibrationPausedCallback>? _calibrationPausedCallable;
  NativeCallable<DartCalibrationFinishedCallback>? _calibrationFinishedCallable;
  NativeCallable<DartCalibrationAbortedCallback>? _calibrationAbortedCallable;
  NativeCallable<DartVideoCallback>? _videoCallable;
  NativeCallable<DartFileStatusCallback>? _fileStatusCallable;
  NativeCallable<DartLoggingCallback>? _loggingCallable;
  NativeCallable<DartDeviceInfoCallback>? _deviceInfoCallable;
  NativeCallable<DartPositioningExtensionCallback>? _positioningExtensionCallable;
  NativeCallable<DartStateCallback>? _stateCallable;
  NativeCallable<DartErrorCallback>? _errorCallable;
  NativeCallable<DartSuspendStateCallback>? _suspendStateCallable;
  NativeCallable<DartHostControlCallback>? _hostControlCallable;
  NativeCallable<DartLinkClientCallback>? _linkClientCallable;
  NativeCallable<DartHostStateCallback>? _hostStateCallable;

  // Survey recording: a separate per-engine native subscription (not part of FlutterSkyleCallbacks), held while at
  // least one of the recording streams has a listener. The callables live as long as this instance (closed in
  // _cleanup, after the native removal): a data message already posted to a closed listener callable is dropped and
  // its native buffer would never be freed, so re-subscribing only re-registers the same function pointers.
  NativeCallable<DartRecordingDataCallback>? _recordingDataCallable;
  NativeCallable<DartRecordingStatusCallback>? _recordingStatusCallable;
  Pointer<FlutterSkyleRecordingCallbacks>? _recordingCallbacksPtr;
  int _recordingHandle = 0;
  bool _recordingWantsData = false;
  bool _recordingWantsStatus = false;

  // Stream controllers for callbacks
  final _gazeController = StreamController<GazesData>.broadcast();
  final _positioningController = StreamController<FaceData>.broadcast();
  final _controlController = StreamController<ControlData>.broadcast();
  final _calibrationController = StreamController<CalibrationMessage>.broadcast();
  final _videoController = StreamController<VideoFrame>.broadcast();
  final _fileStatusController = StreamController<FileUploadStatus>.broadcast();
  final _stateController = StreamController<ConnectionState>.broadcast();
  final _errorController = StreamController<String>.broadcast();
  final _logController = StreamController<SkyleLogMessage>.broadcast();
  final _deviceLogController = StreamController<SkyleLogMessage>.broadcast();
  final _deviceInfoController = StreamController<SkyleDeviceInfo>.broadcast();
  final _positioningExtensionController = StreamController<SkylePositioningExtension>.broadcast();
  final _suspensionController = StreamController<SkyleLinkSuspendState>.broadcast();
  final _hostControlController = StreamController<SkyleLinkHostControl>.broadcast();
  final _linkClientController = StreamController<SkyleLinkClientEvent>.broadcast();
  final _hostStateController = StreamController<SkyleLinkHostState>.broadcast();
  late final _recordingDataController = StreamController<SkyleRecordingData>.broadcast(
    onListen: _syncRecordingSubscription,
    onCancel: _syncRecordingSubscription,
  );
  late final _recordingStatusController = StreamController<SkyleRecordingStatus>.broadcast(
    onListen: _syncRecordingSubscription,
    onCancel: _syncRecordingSubscription,
  );

  // Skyle Link suspension state, mirrored from the native glue's cache so new
  // listeners can seed synchronously ([suspensionStream] only carries changes).
  SkyleLinkSuspendState _currentSuspension = const SkyleLinkSuspendState(suspended: false);

  // HOST_STATE values mirrored from skylelib's link-client cache (seeded in
  // [create] for the well-known ids, then kept current by the change callback;
  // an entry disappears when the state becomes unknown).
  final Map<int, Uint8List> _hostStates = {};

  // Completer for version request with timeout
  Completer<VersionData>? _versionCompleter;
  Timer? _versionTimeout;

  // Public streams
  Stream<GazesData> get gazeDataStream => _gazeController.stream;
  Stream<FaceData> get positioningDataStream => _positioningController.stream;
  Stream<ControlData> get controlDataStream => _controlController.stream;
  Stream<CalibrationMessage> get calibrationStream => _calibrationController.stream;
  Stream<VideoFrame> get videoDataStream => _videoController.stream;
  Stream<FileUploadStatus> get fileStatusStream => _fileStatusController.stream;
  Stream<ConnectionState> get stateStream => _stateController.stream;
  Stream<String> get errorStream => _errorController.stream;
  Stream<SkyleLogMessage> get logStream => _logController.stream;

  /// Reassembled recording transfers (sealed envelopes, opaque). The native per-engine subscription exists while this or
  /// [recordingStatusStream] has a listener; chunks arriving without one are dropped unallocated.
  Stream<SkyleRecordingData> get recordingDataStream => _recordingDataController.stream;

  /// Recording status (device counters + host counters), about once per second while recording.
  Stream<SkyleRecordingStatus> get recordingStatusStream => _recordingStatusController.stream;

  /// Current connection state read synchronously from the native client.
  /// Needed because [stateStream] only carries transitions: after an in-process
  /// engine recreation (hot restart, activity relaunch) the native client may
  /// already be LINK_SYNCED and will never emit again, so new listeners must
  /// seed from here. Returns disconnected before [create] has run.
  ConnectionState get currentState {
    final bindings = _bindings;
    final clientPtr = _clientPtr;
    if (bindings == null || clientPtr == null || _isDestroyed) return ConnectionState.disconnected;
    return ConnectionState.fromValue(bindings.getState(clientPtr));
  }

  /// Log lines streamed from the firmware. Distinct from [logStream],
  /// which carries diagnostics emitted by this Dart layer.
  Stream<SkyleLogMessage> get deviceLogStream => _deviceLogController.stream;
  Stream<SkyleDeviceInfo> get deviceInfoStream => _deviceInfoController.stream;
  Stream<SkylePositioningExtension> get positioningExtensionStream => _positioningExtensionController.stream;

  /// Skyle Link suspension changes. Sources per mode: hub owner - the hub's
  /// SUSPEND_CHANGED events; local-link client - the skyle_link suspend
  /// callback. Both are fanned out through this engine's subscriber slot
  /// (onSuspendState) on every fan-out platform; iOS never emits (no
  /// supervisor). Seed new listeners from [currentSuspensionState].
  Stream<SkyleLinkSuspendState> get suspensionStream => _suspensionController.stream;

  /// Current Skyle Link suspension state (seeded from the native glue cache
  /// in [create]; kept current by [suspensionStream] events).
  SkyleLinkSuspendState get currentSuspensionState => _currentSuspension;

  /// HOST_CONTROL commands received by the hub this process serves. Only the
  /// hub owner receives them; a local-link client sends via
  /// [sendHostControl]. Commands, not state - deliberately unseeded, nothing
  /// is cached, the last writer wins at the receiver. Never emits on iOS
  /// (no supervisor).
  Stream<SkyleLinkHostControl> get hostControlStream => _hostControlController.stream;

  /// Hub client presence changes (CLIENT_CONNECTED / CLIENT_DISCONNECTED)
  /// while this process serves the hub. Events, not state - deliberately
  /// unseeded; disconnects carry the app id a restore-on-disconnect policy
  /// keys on. Never emits on iOS (no supervisor).
  Stream<SkyleLinkClientEvent> get linkClientStream => _linkClientController.stream;

  /// The hub-hosting app's published control states (HOST_STATE), received
  /// while this process is a Skyle Link local-link client. Emits on changes
  /// only, plus an unknown entry (value null) per control when the link to the
  /// hub is gone. Seed new listeners from [hostState]. Never emits on iOS.
  Stream<SkyleLinkHostState> get hostStateStream => _hostStateController.stream;

  /// Typed view of [hostStateStream] for the visibility controls (menu bar,
  /// pointer overlay); seed from [hostVisibility].
  Stream<SkyleLinkHostVisibility> get hostVisibilityStream => _hostStateController.stream
      .where((state) => SkyleLinkHostControlId.isVisibilityControl(state.controlId))
      .map((state) => SkyleLinkHostVisibility(controlId: state.controlId, visible: state.visible));

  /// Last published value of a hub-hosting app control, or null when unknown.
  Uint8List? hostState(int controlId) => _hostStates[controlId];

  /// Reported visibility of a hub-hosting app overlay: true visible, false
  /// hidden, null unknown (not a link client, hub without HOST_STATE support,
  /// nothing reported yet, or the link to the hub died).
  bool? hostVisibility(int controlId) {
    final value = _hostStates[controlId];
    if (value == null || value.isEmpty) return null;
    return value[0] != 0;
  }

  /// True while linked to a hub that publishes HOST_STATE (HELLO_ACK capability
  /// bit 1). False as hub owner, on direct USB, or against an older hub - a
  /// null [hostVisibility] then never resolves.
  bool get hubSupportsHostState {
    final bindings = _bindings;
    final clientPtr = _clientPtr;
    final getCaps = bindings?.linkGetHubCapabilities;
    if (bindings == null || clientPtr == null || getCaps == null || _isDestroyed) return false;
    return (getCaps(clientPtr) & 0x2) != 0;
  }

  /// True while the automatic transport supervisor runs this client as a
  /// Skyle Link local-link client (SKYLE_LINK_SUPERVISOR_CLIENT == 3), i.e.
  /// the active transport is a socket to another process's hub. The
  /// supervisor may flip this at any time (live handovers).
  bool get isLocalLink => (_bindings?.getSupervisorMode?.call() ?? 0) == 3;

  /// True while the automatic transport supervisor runs this process as the
  /// Skyle Link hub owner (SKYLE_LINK_SUPERVISOR_OWNER == 2).
  bool get isHubOwner => (_bindings?.getSupervisorMode?.call() ?? 0) == 2;

  /// Emit a diagnostic message on [logStream].
  void emitLog(LogLevel level, String source, String message) {
    if (_logController.isClosed) return;
    _logController.add(SkyleLogMessage(level: level, source: source, message: message));
  }

  /// Static variant used by native-thread callbacks that only have access to
  /// the class, not an instance.
  static void _emitLog(LogLevel level, String source, String message) {
    final instance = _instance;
    if (instance == null) {
      // ignore: avoid_print
      print('[$source] $message');
      return;
    }
    instance.emitLog(level, source, message);
  }

  /// Initialize FFI bindings (call once at app startup)
  static void initializeBindings() {
    if (_bindings != null) return;

    final dylib = _loadLibrary();
    _bindings = SkyleClientBindings(dylib);
  }

  /// Load native library based on platform
  static DynamicLibrary _loadLibrary() {
    if (Platform.isAndroid) {
      return DynamicLibrary.open('libflutter_skyle.so');
    } else if (Platform.isIOS || Platform.isMacOS) {
      return DynamicLibrary.process();
    } else if (Platform.isWindows) {
      return DynamicLibrary.open('flutter_skyle_plugin.dll');
    } else {
      throw UnsupportedError('Platform ${Platform.operatingSystem} is not supported');
    }
  }

  /// Create the Skyle client with callbacks
  ///
  /// Handles hot restart gracefully: if a native client already exists (surviving
  /// from before the Dart VM restart), swaps Dart callback pointers without
  /// destroying the native client. This keeps the USB connection alive across
  /// hot restarts.
  ///
  /// Transport selection (USB vs Skyle Link socket) is fully automatic - the
  /// native supervisor owns it. Dart only installs the glue's link adapters
  /// (idempotent) and, on desktop, enables the supervisor via
  /// [configureLinkSupervisor] after this returns.
  void create() {
    if (_bindings == null) {
      throw StateError('Bindings not initialized - call initializeBindings()');
    }

    // Unregister any existing instance (from previous hot restart cycle)
    _unregisterInstance(hashCode);

    _isDestroyed = false;

    // Detect hot restart: check if bridge context exists BEFORE calling getInstance()
    // (getInstance creates on demand, so it always returns non-null)
    final isHotRestart = _bindings!.isInitialized();

    // Fan-out platforms use the subscriber path below and must NOT clear the
    // whole callback table here - other engines' subscriptions live in it
    // (a hot-restarted engine's stale subscriber is reaped by Kotlin on
    // Android and by the same-token re-add on desktop).
    if (isHotRestart && !_useSubscriberApi) {
      // HOT RESTART PATH (iOS single-slot): Native client is alive
      // (transport active). Just swap the Dart callback pointers.
      _emitLog(LogLevel.information, 'SkyleClientFfi', 'Hot restart detected - swapping callbacks (keeping connection alive)');

      // Clear stale Dart callbacks first (mutex-protected in C bridge).
      // The C adapter functions stay registered - they'll return early for
      // any callbacks that arrive between clear and set.
      final existingClientPtr = _bindings!.getInstance();
      _bindings!.clearCallbacks(existingClientPtr);
    }

    // Create new NativeCallable listeners for thread-safe callbacks
    _gazeCallable = NativeCallable<DartGazeCallback>.listener(_onGazeCallback);
    _positioningCallable = NativeCallable<DartPositioningCallback>.listener(_onPositioningCallback);
    _versionCallable = NativeCallable<DartVersionCallback>.listener(_onVersionCallback);
    _controlCallable = NativeCallable<DartControlCallback>.listener(_onControlCallback);
    _calibrationPointCallable = NativeCallable<DartCalibrationPointCallback>.listener(_onCalibrationPointCallback);
    _calibrationProgressCallable = NativeCallable<DartCalibrationProgressCallback>.listener(_onCalibrationProgressCallback);
    _calibrationPausedCallable = NativeCallable<DartCalibrationPausedCallback>.listener(_onCalibrationPausedCallback);
    _calibrationFinishedCallable = NativeCallable<DartCalibrationFinishedCallback>.listener(_onCalibrationFinishedCallback);
    _calibrationAbortedCallable = NativeCallable<DartCalibrationAbortedCallback>.listener(_onCalibrationAbortedCallback);
    _videoCallable = NativeCallable<DartVideoCallback>.listener(_onVideoCallback);
    _fileStatusCallable = NativeCallable<DartFileStatusCallback>.listener(_onFileStatusCallback);
    _loggingCallable = NativeCallable<DartLoggingCallback>.listener(_onLoggingCallback);
    _deviceInfoCallable = NativeCallable<DartDeviceInfoCallback>.listener(_onDeviceInfoCallback);
    _positioningExtensionCallable = NativeCallable<DartPositioningExtensionCallback>.listener(_onPositioningExtensionCallback);
    _stateCallable = NativeCallable<DartStateCallback>.listener(_onStateCallback);
    _errorCallable = NativeCallable<DartErrorCallback>.listener(_onErrorCallback);
    _suspendStateCallable = NativeCallable<DartSuspendStateCallback>.listener(_onSuspendStateCallback);
    _hostControlCallable = NativeCallable<DartHostControlCallback>.listener(_onHostControlCallback);
    _linkClientCallable = NativeCallable<DartLinkClientCallback>.listener(_onLinkClientCallback);
    _hostStateCallable = NativeCallable<DartHostStateCallback>.listener(_onHostStateCallback);

    // Allocate callbacks structure
    _callbacksPtr = calloc<FlutterSkyleCallbacks>();
    _callbacksPtr!.ref
      ..onGaze = _gazeCallable!.nativeFunction
      ..onPositioning = _positioningCallable!.nativeFunction
      ..onVersion = _versionCallable!.nativeFunction
      ..onControl = _controlCallable!.nativeFunction
      ..onCalibrationPoint = _calibrationPointCallable!.nativeFunction
      ..onCalibrationProgress = _calibrationProgressCallable!.nativeFunction
      ..onCalibrationPaused = _calibrationPausedCallable!.nativeFunction
      ..onCalibrationFinished = _calibrationFinishedCallable!.nativeFunction
      ..onVideo = _videoCallable!.nativeFunction
      ..onFileStatus = _fileStatusCallable!.nativeFunction
      ..onLogging = _loggingCallable!.nativeFunction
      ..onStateChange = _stateCallable!.nativeFunction
      ..onError = _errorCallable!.nativeFunction
      ..userData = Pointer.fromAddress(hashCode) // Use Dart object hash as ID
      // Appended fields (order is ABI) - dispatched by the fan-out (never fire on iOS)
      ..onSuspendState = _suspendStateCallable!.nativeFunction
      ..onHostControl = _hostControlCallable!.nativeFunction
      ..onLinkClient = _linkClientCallable!.nativeFunction
      ..onHostState = _hostStateCallable!.nativeFunction
      ..onCalibrationAborted = _calibrationAbortedCallable!.nativeFunction
      ..onDeviceInfo = _deviceInfoCallable!.nativeFunction
      ..onPositioningExtension = _positioningExtensionCallable!.nativeFunction;

    // Register this instance for callback lookup
    _registerInstance(hashCode, this);

    // Seed the Skyle Link suspension cache (the hub or an earlier local link
    // may have recorded a suspension before this engine subscribed). Change
    // events arrive through each subscriber's onSuspendState field.
    _seedSuspensionState();
    // Same for the host's published overlay visibility (a running local link
    // received the HOST_STATE seed long before this engine subscribed).
    _seedHostStates();

    if (_useSubscriberApi) {
      // MULTI-ENGINE FAN-OUT PATH (Android, macOS, Windows, Linux): register
      // this engine as an additional callback subscriber on the (possibly
      // already running) shared native client. Other engines' subscriptions
      // stay untouched.
      _clientPtr = _bindings!.getInstance();
      if (_clientPtr == null || _clientPtr!.address == 0) {
        _cleanup();
        throw StateError('Failed to get native client instance');
      }

      // Idempotent - the Android bridge already installed the glue when the
      // service-owned host created the context; this covers plugin-only runs
      // and the desktop engines.
      _bindings!.linkGlueInstall?.call(_clientPtr!);

      // Pass the engine token wherever the binary exports the engine variant:
      // a same-token re-add atomically reaps the previous isolate's subscriber
      // after a hot restart. Android ALSO reaps via Kotlin
      // (reportSubscriberHandle -> onDetachedFromEngine), which covers engine
      // teardown; the token covers the case where that async report never
      // reached the plugin instance.
      final addEngine = _bindings!.addCallbacksEngine;
      final handle = addEngine != null ? addEngine(_clientPtr!, _callbacksPtr!, _engineToken()) : _bindings!.addCallbacks!(_clientPtr!, _callbacksPtr!);
      if (handle <= 0) {
        _cleanup();
        // -2 is the native subscriber table being full: an earlier Flutter
        // engine was torn down without being destroyed, so its slot was never
        // released (the host embedder must destroy engines it discards).
        throw StateError(
          handle == -2
              ? 'Failed to add callback subscriber: native subscriber table full - a previous Flutter engine was discarded without being destroyed'
              : 'Failed to add callback subscriber (error: $handle)',
        );
      }
      _subscriberHandle = handle;
      _emitLog(LogLevel.information, 'SkyleClientFfi', 'Registered callback subscriber (handle=$handle)');

      if (Platform.isAndroid) {
        // Report the handle to the Kotlin plugin instance so onDetachedFromEngine
        // can remove exactly this engine's subscription (and reap a stale handle
        // from a previous isolate after hot restart).
        unawaited(_reportSubscriberHandle(handle));
      }

      // The transport may already be LINK_SYNCED (host-owned/running since
      // before this engine), in which case no state transition will ever reach
      // this fresh engine - seed the stream with the current state.
      final seededState = currentState;
      _emitLog(LogLevel.information, 'SkyleClientFfi', 'Seeding connection state after subscribe: $seededState');
      _stateController.add(seededState);

      // Idempotent everywhere: Android's Kotlin host guards USB bring-up, and
      // the desktop plugins configure the native transport only once per
      // process (a static isTransportConfigured flag), so later engines and
      // hot restarts no-op instead of resetting a live link.
      unawaited(_configureTransport());
      return;
    }

    if (isHotRestart) {
      // Reuse existing native client - just install new callbacks
      _clientPtr = _bindings!.getInstance();
      _bindings!.linkGlueInstall?.call(_clientPtr!);

      final result = _bindings!.setCallbacks(_clientPtr!, _callbacksPtr!);
      if (result != 0) {
        _cleanup();
        throw StateError('Failed to set callbacks on existing client (error: $result)');
      }

      _emitLog(LogLevel.information, 'SkyleClientFfi', 'Callbacks swapped successfully - connection preserved');
      // The native client may already be past its last state transition (e.g.
      // LINK_SYNCED with the heartbeat running), in which case no state
      // callback will ever fire for this new engine. Re-emit the current state
      // for already-subscribed listeners; late subscribers seed via [currentState].
      final seededState = currentState;
      _emitLog(LogLevel.information, 'SkyleClientFfi', 'Seeding connection state after swap: $seededState');
      _stateController.add(seededState);
      // Skip transport configuration - it's still running from before hot restart
      return;
    }

    // FRESH START PATH: No existing client, create everything from scratch
    _clientPtr = _bindings!.getInstance();

    if (_clientPtr == null || _clientPtr!.address == 0) {
      _cleanup();
      throw StateError('Failed to get native client instance');
    }

    // Install the Skyle Link glue adapters (supervisor hub events +
    // client-level link callbacks) once per process.
    _bindings!.linkGlueInstall?.call(_clientPtr!);

    // Set callbacks on the singleton client
    final result = _bindings!.setCallbacks(_clientPtr!, _callbacksPtr!);
    if (result != 0) {
      _cleanup();
      throw StateError('Failed to set callbacks (error: $result)');
    }

    // Signal native layer to configure transport now that Dart callbacks are
    // ready. This path is iOS (push mode) plus the legacy single-slot fallback
    // for desktop binaries without the fan-out exports.
    if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS || Platform.isWindows) {
      _configureTransport();
    }
  }

  /// Seed [_currentSuspension] from the native glue cache (the hub or an
  /// earlier local link may have recorded a suspension before this engine
  /// subscribed).
  void _seedSuspensionState() {
    final getState = _bindings?.getSuspensionState;
    if (getState == null) return;
    const bufLen = 129; // SKYLE_LINK_MAX_APP_ID + 1
    final suspendedPtr = calloc<Bool>();
    final holderBuf = calloc<Uint8>(bufLen);
    try {
      getState(suspendedPtr, holderBuf.cast(), bufLen);
      final suspended = suspendedPtr.value;
      final holder = suspended ? holderBuf.cast<Utf8>().toDartString() : '';
      _currentSuspension = SkyleLinkSuspendState(suspended: suspended, holderAppId: holder.isNotEmpty ? holder : null);
    } finally {
      calloc.free(suspendedPtr);
      calloc.free(holderBuf);
    }
  }

  /// Seed [_hostStates] for the well-known visibility controls from skylelib's
  /// link-client cache (generic ids are only learned from change events).
  void _seedHostStates() {
    final bindings = _bindings;
    final getState = bindings?.linkGetHostState;
    if (bindings == null || getState == null) return;
    final clientPtr = bindings.getInstance();
    if (clientPtr.address == 0) return;
    const cap = 64; // SKYLE_LINK_MAX_HOST_STATE_VALUE
    final buf = calloc<Uint8>(cap);
    try {
      _hostStates.clear();
      for (final id in [SkyleLinkHostControlId.menuBar, SkyleLinkHostControlId.pointerOverlay]) {
        final len = getState(clientPtr, id, buf, cap);
        if (len >= 0) {
          _hostStates[id] = Uint8List.fromList(buf.asTypedList(len < cap ? len : cap));
        }
      }
    } finally {
      calloc.free(buf);
    }
  }

  /// Hosting-app side: publish the actual state of a control (HOST_STATE).
  /// Returns the native skyle_result (0 = stored; pushed to the hub whenever
  /// this process serves one).
  int publishHostState(int controlId, Uint8List value) {
    final publish = _bindings?.linkPublishHostState;
    if (publish == null) return -1;
    if (value.isEmpty) {
      return publish(controlId, nullptr, 0);
    }
    final valuePtr = calloc<Uint8>(value.length);
    try {
      valuePtr.asTypedList(value.length).setAll(0, value);
      return publish(controlId, valuePtr, value.length);
    } finally {
      calloc.free(valuePtr);
    }
  }

  /// Enable the automatic Skyle Link transport supervisor (desktop only -
  /// SkyleClient.initialize gates the platforms). Publishes [identity] first
  /// when one was supplied (usb_capable is always true on desktop: the
  /// built-in transports need no platform permission); with a null identity
  /// the native defaults apply (third-party app id, default tier). Safe to
  /// call repeatedly (hot restart re-initialize).
  void configureLinkSupervisor(SkyleLinkIdentity? identity) {
    final bindings = _bindings;
    if (bindings == null || bindings.setSupervisorEnabled == null) {
      _emitLog(LogLevel.warning, 'SkyleLink', 'Native library has no supervisor support - staying on direct USB');
      return;
    }
    if (identity != null) {
      final appIdPtr = identity.appId.toNativeUtf8();
      try {
        bindings.setLinkIdentity?.call(appIdPtr, identity.priorityTier, true);
      } finally {
        calloc.free(appIdPtr);
      }
    }
    bindings.setSupervisorEnabled!(true);
    _emitLog(LogLevel.information, 'SkyleLink', 'Transport supervisor enabled${identity != null ? ' as "${identity.appId}" (tier ${identity.priorityTier})' : ' with native default identity'}');
  }

  /// Request or release eye-control suspension (local-link client mode only).
  /// Returns the native skyle_result (0 = accepted by the hub layer).
  int setLinkSuspended(bool suspended) {
    _checkClient();
    final setSuspended = _bindings!.linkSetSuspended;
    if (setSuspended == null) return -1;
    return setSuspended(_clientPtr!, suspended);
  }

  /// Send a fire-and-forget HOST_CONTROL command to the app hosting the hub
  /// (local-link client mode only). Returns the native skyle_result
  /// (0 = handed to the link send path; there is never a reply).
  int sendHostControl(int controlId, Uint8List value) {
    _checkClient();
    final send = _bindings!.linkSendHostControl;
    if (send == null) return -1;
    if (value.isEmpty) {
      return send(_clientPtr!, controlId, nullptr, 0);
    }
    final valuePtr = calloc<Uint8>(value.length);
    try {
      valuePtr.asTypedList(value.length).setAll(0, value);
      return send(_clientPtr!, controlId, valuePtr, value.length);
    } finally {
      calloc.free(valuePtr);
    }
  }

  /// Report this engine's native subscriber handle to its Kotlin plugin
  /// instance. Kotlin removes the subscription in onDetachedFromEngine (engine
  /// death) and reaps a stale handle when a hot-restarted isolate re-registers.
  Future<void> _reportSubscriberHandle(int handle) async {
    try {
      await _methodChannel.invokeMethod<bool>('reportSubscriberHandle', handle);
    } catch (e) {
      _emitLog(LogLevel.warning, 'SkyleClientFfi', 'Failed to report subscriber handle: $e');
    }
  }

  /// Orderly Skyle Link handover before the process quits.
  ///
  /// Android: asks the Kotlin host to stop the process-wide USB transport +
  /// hub (see SkyleUsbHost.stop). Desktop (macOS/Windows/Linux): disables the
  /// transport supervisor - a deliberate stop that, as hub owner, sends
  /// BYE(handover) to every link client, stops the hub (freeing the port) and
  /// releases the USB device through the platform ownership callback (the
  /// WinUSB/IOKit claim closes, so a waiting peer can take the tracker over);
  /// as link client it closes the local link. The disable itself is
  /// non-blocking; this waits (bounded by [timeout], default 2500 ms - the
  /// supervisor bounds the release at ~2 s) until the supervisor thread
  /// reports DISABLED so callers can exit right after. Eye tracking is off
  /// afterwards: the engines' shared transport is gone until the process
  /// restarts. iOS: no-op (no supervisor).
  static Future<void> stopUsbHost({Duration timeout = const Duration(milliseconds: 2500)}) async {
    if (Platform.isAndroid) {
      try {
        await _methodChannel.invokeMethod<bool>('stopUsbHost');
      } catch (e) {
        _emitLog(LogLevel.error, 'SkyleClientFfi', 'stopUsbHost failed: $e');
      }
      return;
    }
    if (!(Platform.isMacOS || Platform.isWindows || Platform.isLinux)) return;
    final bindings = _bindings;
    final setEnabled = bindings?.setSupervisorEnabled;
    final getMode = bindings?.getSupervisorMode;
    if (setEnabled == null || getMode == null) {
      _emitLog(LogLevel.warning, 'SkyleClientFfi', 'stopUsbHost: native library has no supervisor support - nothing to hand over');
      return;
    }
    if (getMode() == 0) {
      _emitLog(LogLevel.debug, 'SkyleClientFfi', 'stopUsbHost: supervisor already disabled');
      return;
    }
    _emitLog(LogLevel.information, 'SkyleClientFfi', 'stopUsbHost: disabling Skyle Link supervisor (BYE(handover) + USB release)');
    setEnabled(false);
    final deadline = DateTime.now().add(timeout);
    while (getMode() != 0) {
      if (DateTime.now().isAfter(deadline)) {
        _emitLog(LogLevel.warning, 'SkyleClientFfi', 'stopUsbHost: supervisor still stopping after ${timeout.inMilliseconds} ms (mode ${getMode()})');
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    _emitLog(LogLevel.information, 'SkyleClientFfi', 'stopUsbHost: supervisor disabled, tracker released');
  }

  /// Testing only (iOS): makes the plugin treat its open EASession as dead,
  /// exactly like a stream error or end - it closes the session (the client
  /// goes DISCONNECTED) and reopens a fresh one after a short backoff.
  /// Returns false on other platforms, when no session is open, or on error.
  static Future<bool> debugSimulateTransportFailure() async {
    if (!Platform.isIOS) return false;
    try {
      final result = await _methodChannel.invokeMethod<bool>('debugSimulateTransportFailure');
      _emitLog(LogLevel.warning, 'SkyleClientFfi', 'debugSimulateTransportFailure: ${result == true ? 'session closed, reopen scheduled' : 'no session open'}');
      return result == true;
    } catch (e) {
      _emitLog(LogLevel.error, 'SkyleClientFfi', 'debugSimulateTransportFailure failed: $e');
      return false;
    }
  }

  /// Signal Kotlin to configure native transport
  /// This must be called AFTER callbacks are set to prevent race condition
  Future<void> _configureTransport() async {
    try {
      final success = await _methodChannel.invokeMethod<bool>('configureTransport');
      if (success == true) {
        _emitLog(LogLevel.information, 'SkyleClientFfi', 'Transport configured successfully');
      } else {
        _emitLog(LogLevel.warning, 'SkyleClientFfi', 'Failed to configure transport');
      }
    } catch (e) {
      _emitLog(LogLevel.error, 'SkyleClientFfi', 'Error configuring transport: $e');
    }
  }

  /// Get native client pointer (for passing to Kotlin/Swift via method channel)
  int getClientPointer() {
    _checkClient();
    return _clientPtr!.address;
  }

  /// Destroy client and cleanup resources
  ///
  /// CRITICAL: Order of operations matters to prevent "Callback invoked after deleted":
  /// 1. Clear callbacks in native code (stops background thread from calling them)
  /// 2. Destroy native client (stops background thread and waits for it to finish)
  /// 3. Only then close NativeCallable listeners
  void destroy() {
    if (_isDestroyed) {
      _emitLog(LogLevel.debug, 'SkyleClientFfi', 'Already destroyed, skipping');
      return;
    }
    _unsubscribeRecording();
    _isDestroyed = true;

    _emitLog(LogLevel.information, 'SkyleClientFfi', 'destroy() called - starting cleanup');

    if (_useSubscriberApi && _subscriberHandle != 0) {
      // MULTI-ENGINE FAN-OUT PATH: remove only this engine's subscriber.
      // The removal is mutex-synchronized with the dispatch thread, so after
      // it returns no native thread can invoke our NativeCallables. The
      // shared client itself is never destroyed from a subscriber engine
      // (on Android the native flutter_skyle_destroy is a no-op while
      // host-owned anyway; on desktop the process owns the transport).
      if (_clientPtr != null && _bindings != null) {
        _bindings!.removeCallbacks!(_clientPtr!, _subscriberHandle);
        _emitLog(LogLevel.debug, 'SkyleClientFfi', 'Removed callback subscriber (handle=$_subscriberHandle)');
      }
      _subscriberHandle = 0;
      _clientPtr = null;
      if (Platform.isAndroid) {
        // Tell Kotlin the handle is gone so onDetachedFromEngine won't remove it again.
        unawaited(_methodChannel.invokeMethod<bool>('clearSubscriberHandle').catchError((_) => false));
      }

      _unregisterInstance(hashCode);
      _cleanup();
      _emitLog(LogLevel.information, 'SkyleClientFfi', 'destroy() complete (subscriber removed)');
      return;
    }

    // Step 1: Clear callbacks in native code FIRST
    // This prevents the native background thread from invoking Dart callbacks
    if (_clientPtr != null && _bindings != null) {
      _emitLog(LogLevel.debug, 'SkyleClientFfi', 'Clearing native callbacks');
      _bindings!.clearCallbacks(_clientPtr!);
    }

    // Step 2: Destroy native client (this stops background thread and waits for it)
    if (_clientPtr != null && _bindings != null) {
      // Deliberate supervisor stop BEFORE the client goes away: as OWNER it
      // sends BYE(handover) and stops the hub (which taps the client's raw
      // message path), as CLIENT it closes the local link. No-op when the
      // supervisor was never enabled (iOS) or the shim lacks support.
      _bindings!.setSupervisorEnabled?.call(false);
      _emitLog(LogLevel.debug, 'SkyleClientFfi', 'Destroying native client');
      _bindings!.destroy(_clientPtr!);
      _clientPtr = null;
    }

    // Step 3: Unregister instance (makes any stray callbacks no-op)
    _unregisterInstance(hashCode);

    // Step 4: Now it's safe to close NativeCallable listeners
    _emitLog(LogLevel.debug, 'SkyleClientFfi', 'Cleaning up Dart resources');
    _cleanup();

    _emitLog(LogLevel.information, 'SkyleClientFfi', 'destroy() complete');
  }

  void _cleanup() {
    // Cancel version timeout and completer
    _versionTimeout?.cancel();
    _versionTimeout = null;
    if (_versionCompleter != null && !_versionCompleter!.isCompleted) {
      _versionCompleter!.completeError(StateError('Client destroyed'));
    }
    _versionCompleter = null;

    if (_callbacksPtr != null) {
      calloc.free(_callbacksPtr!);
      _callbacksPtr = null;
    }

    // Close NativeCallable listeners
    _gazeCallable?.close();
    _positioningCallable?.close();
    _versionCallable?.close();
    _controlCallable?.close();
    _calibrationPointCallable?.close();
    _calibrationProgressCallable?.close();
    _calibrationPausedCallable?.close();
    _calibrationFinishedCallable?.close();
    _calibrationAbortedCallable?.close();
    _videoCallable?.close();
    _fileStatusCallable?.close();
    _loggingCallable?.close();
    _deviceInfoCallable?.close();
    _positioningExtensionCallable?.close();
    _stateCallable?.close();
    _errorCallable?.close();
    _suspendStateCallable?.close();
    _hostControlCallable?.close();
    _linkClientCallable?.close();
    _hostStateCallable?.close();

    _gazeCallable = null;
    _positioningCallable = null;
    _versionCallable = null;
    _controlCallable = null;
    _calibrationPointCallable = null;
    _calibrationProgressCallable = null;
    _calibrationPausedCallable = null;
    _calibrationFinishedCallable = null;
    _calibrationAbortedCallable = null;
    _videoCallable = null;
    _fileStatusCallable = null;
    _loggingCallable = null;
    _deviceInfoCallable = null;
    _positioningExtensionCallable = null;
    _stateCallable = null;
    _errorCallable = null;
    _suspendStateCallable = null;
    _hostControlCallable = null;
    _linkClientCallable = null;
    _hostStateCallable = null;
    _releaseRecordingCallables();
    _hostStates.clear();

    // Close stream controllers
    _gazeController.close();
    _positioningController.close();
    _controlController.close();
    _calibrationController.close();
    _videoController.close();
    _fileStatusController.close();
    _stateController.close();
    _errorController.close();
    _logController.close();
    _deviceLogController.close();
    _deviceInfoController.close();
    _positioningExtensionController.close();
    _suspensionController.close();
    _hostControlController.close();
    _linkClientController.close();
    _hostStateController.close();
    _recordingDataController.close();
    _recordingStatusController.close();
  }

  // ==========================================================================
  // Public API Methods
  // ==========================================================================

  int connect() {
    _checkClient();
    return _bindings!.connect(_clientPtr!);
  }

  int disconnect() {
    _checkClient();
    return _bindings!.disconnect(_clientPtr!);
  }

  int enableGaze(bool enable) {
    _checkClient();
    return _bindings!.enableGaze(_clientPtr!, enable);
  }

  int enablePositioning(bool enable) {
    _checkClient();
    return _bindings!.enablePositioning(_clientPtr!, enable);
  }

  /// Request version and return a Future with 200ms timeout
  Future<VersionData> requestVersion() async {
    _checkClient();

    // If a request is already in progress, return the existing future
    if (_versionCompleter != null && !_versionCompleter!.isCompleted) {
      return _versionCompleter!.future;
    }

    // Cancel any existing timeout
    _versionTimeout?.cancel();

    // Create new completer
    _versionCompleter = Completer<VersionData>();

    // Set up timeout (2000ms - Windows USB needs more time)
    _versionTimeout = Timer(const Duration(milliseconds: 2000), () {
      if (_versionCompleter != null && !_versionCompleter!.isCompleted) {
        _versionCompleter!.completeError(TimeoutException('Version request timed out after 2000ms'));
        _versionCompleter = null;
      }
    });

    // Send request to native code
    final result = _bindings!.requestVersion(_clientPtr!);
    if (result != 0) {
      _versionTimeout?.cancel();
      _versionTimeout = null;
      final error = StateError('Failed to request version (error code: $result)');
      _versionCompleter!.completeError(error);
      _versionCompleter = null;
      throw error;
    }

    return _versionCompleter!.future;
  }

  int enableControl(bool enable) {
    _checkClient();
    return _bindings!.enableControl(_clientPtr!, enable);
  }

  int sendControl(ControlMessage message) {
    _checkClient();
    final ptr = calloc<SkyleControlMessage>();
    ptr.ref
      ..isStandbyEnabled = message.isStandbyEnabled
      ..isAutoPauseEnabled = message.isAutoPauseEnabled
      ..isPauseEnabled = message.isPauseEnabled
      ..trackingMode = message.trackingMode.value
      ..gazeFilter = message.gazeFilter
      ..fixationFilter = message.fixationFilter
      ..isAssistiveTouchEnabled = message.isAssistiveTouchEnabled
      ..showTrackingDetails = message.showTrackingDetails
      ..isHidEnabled = message.isHidEnabled
      ..isEthernetEnabled = message.isEthernetEnabled;
    final ret = _bindings!.sendControl(_clientPtr!, ptr);
    calloc.free(ptr);
    return ret;
  }

  int sendDisplayInfo(DisplayInfo info) {
    _checkClient();
    final ptr = calloc<SkyleSetDisplayInfo>();
    ptr.ref.resolution.width = info.resolution.width;
    ptr.ref.resolution.height = info.resolution.height;
    ptr.ref.sizeMm.width = info.sizeMm.width;
    ptr.ref.sizeMm.height = info.sizeMm.height;
    final ret = _bindings!.sendDisplayInfo(_clientPtr!, ptr);
    calloc.free(ptr);
    return ret;
  }

  int sendHostInfo(HostInfo info) {
    _checkClient();
    final ptr = calloc<SkyleSetHostInfo>();
    ptr.ref.deviceType = info.deviceType.value;
    // calloc zero-fills, so the NUL terminator after the copied bytes is already in place.
    final bytes = utf8.encode(info.model);
    final n = bytes.length < HostInfo.maxModelBytes ? bytes.length : HostInfo.maxModelBytes;
    for (var i = 0; i < n; i++) {
      ptr.ref.model[i] = bytes[i];
    }
    final ret = _bindings!.sendHostInfo(_clientPtr!, ptr);
    calloc.free(ptr);
    return ret;
  }

  int sendTrackingPowerMode(TrackingPowerTier tier) {
    _checkClient();
    final ptr = calloc<SkyleSetTrackingPowerMode>();
    ptr.ref.tier = tier.value;
    final ret = _bindings!.sendTrackingPowerMode(_clientPtr!, ptr);
    calloc.free(ptr);
    return ret;
  }

  int startCalibration(CalibrationConfig config) {
    _checkClient();
    final ptr = calloc<SkyleConfigureCalibration>();

    // Allocate and populate points array
    final pointsPtr = calloc<Uint8>(config.points.length);
    for (var i = 0; i < config.points.length; i++) {
      pointsPtr[i] = config.points[i];
    }

    // Allocate and populate coordinates array
    final coordinatesPtr = calloc<SkylePointf>(config.coordinates.length);
    for (var i = 0; i < config.coordinates.length; i++) {
      coordinatesPtr[i].x = config.coordinates[i].x;
      coordinatesPtr[i].y = config.coordinates[i].y;
    }

    // Populate the calibration config struct
    ptr.ref
      ..pointsCount = config.points.length
      ..points = pointsPtr
      ..coordinatesCount = config.coordinates.length
      ..coordinates = coordinatesPtr;

    // Set resolution (Sizeu -> SkyleSizeu)
    ptr.ref.resolution.width = config.resolution.width;
    ptr.ref.resolution.height = config.resolution.height;

    // Set size (Size2d -> SkyleSizef)
    ptr.ref.size.width = config.size.width;
    ptr.ref.size.height = config.size.height;

    ptr.ref.improve = config.improve;

    final ret = _bindings!.startCalibration(_clientPtr!, ptr);

    // Clean up allocated memory
    calloc.free(ptr);
    calloc.free(pointsPtr);
    calloc.free(coordinatesPtr);
    return ret;
  }

  /// Sends an indexed StartCollectingCalibrationPoints when [index] is given and the native shim supports it,
  /// otherwise the legacy message without an index.
  int collectCalibrationPoints({int? index}) {
    _checkClient();
    final indexed = _bindings!.collectCalibrationPointsAt;
    if (index != null && indexed != null) {
      return indexed(_clientPtr!, index);
    }
    return _bindings!.collectCalibrationPoints(_clientPtr!);
  }

  int abortCalibration() {
    _checkClient();
    return _bindings!.abortCalibration(_clientPtr!);
  }

  int enableVideo(bool enable) {
    _checkClient();
    return _bindings!.enableVideo(_clientPtr!, enable);
  }

  /// True when the loaded native library has the recording exports and reports protocol >= 1.1.0 from the last
  /// VersionResponse, and the client is not fed by a Skyle Link hub (the hub does not route recording in v1).
  bool get supportsRecording {
    final supports = _bindings?.supportsRecording;
    final clientPtr = _clientPtr;
    if (supports == null || clientPtr == null || _isDestroyed) return false;
    return supports(clientPtr);
  }

  /// Send one RecordingRequest (skyle_result; 0 = queued). Throws when the library lacks the export.
  int sendRecordingRequest({
    required bool enable,
    required int fullFrameIntervalMs,
    required int eyeDataRateHz,
    required int flags,
  }) {
    _checkClient();
    final send = _bindings!.sendRecordingRequest;
    if (send == null) {
      throw StateError('The native library does not support recording');
    }
    return send(_clientPtr!, enable ? 1 : 0, fullFrameIntervalMs, eyeDataRateHz, flags);
  }

  /// Align the native subscription with the listeners of the recording streams: register while either has a
  /// listener, with only the callbacks somebody listens to (a status-only listener never triggers data copies).
  void _syncRecordingSubscription() {
    if (_isDestroyed) return;
    final bindings = _bindings;
    final clientPtr = _clientPtr;
    final add = bindings?.addRecordingCallbacks;
    if (bindings == null || clientPtr == null || add == null || bindings.removeRecordingCallbacks == null) return;

    final wantData = _recordingDataController.hasListener;
    final wantStatus = _recordingStatusController.hasListener;
    if (wantData == _recordingWantsData && wantStatus == _recordingWantsStatus && (_recordingHandle != 0 || (!wantData && !wantStatus))) return;

    _unsubscribeRecording();
    if (!wantData && !wantStatus) return;

    final dataCallable = _recordingDataCallable ??= NativeCallable<DartRecordingDataCallback>.listener(_onRecordingDataCallback);
    final statusCallable = _recordingStatusCallable ??= NativeCallable<DartRecordingStatusCallback>.listener(_onRecordingStatusCallback);
    final callbacks = _recordingCallbacksPtr ??= calloc<FlutterSkyleRecordingCallbacks>();
    callbacks.ref
      ..onData = wantData ? dataCallable.nativeFunction : nullptr
      ..onStatus = wantStatus ? statusCallable.nativeFunction : nullptr
      ..userData = nullptr;

    final handle = add(clientPtr, callbacks, _engineToken());
    if (handle <= 0) {
      _emitLog(LogLevel.error, 'SkyleClientFfi', 'Recording subscription failed (error: $handle)');
      return;
    }
    _recordingHandle = handle;
    _recordingWantsData = wantData;
    _recordingWantsStatus = wantStatus;
  }

  void _unsubscribeRecording() {
    final handle = _recordingHandle;
    final clientPtr = _clientPtr;
    if (handle != 0 && clientPtr != null) {
      // Synchronized with the native dispatch: once this returns, the callables can no longer be invoked.
      _bindings?.removeRecordingCallbacks?.call(clientPtr, handle);
    }
    _recordingHandle = 0;
    _recordingWantsData = false;
    _recordingWantsStatus = false;
  }

  /// Close the recording callables for good (instance teardown, after the native removal).
  void _releaseRecordingCallables() {
    _recordingDataCallable?.close();
    _recordingStatusCallable?.close();
    _recordingDataCallable = null;
    _recordingStatusCallable = null;
    final callbacks = _recordingCallbacksPtr;
    if (callbacks != null) {
      calloc.free(callbacks);
      _recordingCallbacksPtr = null;
    }
  }

  int enableLogging(bool enable) {
    _checkClient();
    return _bindings!.enableLogging(_clientPtr!, enable);
  }

  int enableDeviceInfo(bool enable) {
    _checkClient();
    return _bindings!.enableDeviceInfo(_clientPtr!, enable);
  }

  int uploadFile(Pointer<Uint8> data, int dataLen, String path, Pointer<Uint8> sha256Hash) {
    _checkClient();
    final pathPtr = path.toNativeUtf8();
    try {
      return _bindings!.uploadFile(_clientPtr!, pathPtr, data, dataLen, sha256Hash);
    } finally {
      calloc.free(pathPtr);
    }
  }

  /// Upload file directly from a Uint8List.
  /// Uses malloc (no zero-fill) to avoid wasting time on large buffers.
  /// Native takes ownership of the buffer on success (frees it when upload
  /// thread finishes). On error, we free it here.
  int uploadFileFromTypedData(Uint8List fileData, String path, Pointer<Uint8> sha256Hash) {
    _checkClient();
    final nativeData = malloc<Uint8>(fileData.length);
    if (nativeData == nullptr) return -1;
    nativeData.asTypedList(fileData.length).setAll(0, fileData);
    final pathPtr = path.toNativeUtf8();
    try {
      final result = _bindings!.uploadFile(_clientPtr!, pathPtr, nativeData, fileData.length, sha256Hash);
      if (result != 0) {
        // Native did NOT take ownership — free here
        malloc.free(nativeData);
      }
      return result;
    } catch (e) {
      malloc.free(nativeData);
      rethrow;
    } finally {
      calloc.free(pathPtr);
    }
  }

  int cancelUpload() {
    _checkClient();
    return _bindings!.cancelUpload(_clientPtr!);
  }

  ConnectionState getState() {
    _checkClient();
    final stateValue = _bindings!.getState(_clientPtr!);
    return ConnectionState.fromValue(stateValue);
  }

  String? getLastError() {
    _checkClient();
    final errorPtr = _bindings!.getLastError(_clientPtr!);
    if (errorPtr.address == 0) {
      return null;
    }
    return errorPtr.toDartString();
  }

  void _checkClient() {
    if (_clientPtr == null) {
      throw StateError('Client not created - call create() first');
    }
    if (_bindings == null) {
      throw StateError('Bindings not initialized');
    }
  }

  // ==========================================================================
  // Static Callback Handlers (called from C)
  // ==========================================================================

  static SkyleClientFfi? _instance;

  /// Free memory allocated by the C bridge using the correct allocator.
  /// On Windows, Dart's malloc.free() calls CoTaskMemFree (COM heap) but the
  /// C bridge allocates with CRT malloc -- different heaps, instant crash.
  /// This calls the bridge's own free() when available, falling back to
  /// malloc.free() on platforms where the heaps match (macOS, Linux, etc).
  static void _nativeFree(Pointer<Void> ptr) {
    final free = _bindings?.nativeFree;
    if (free != null) {
      free(ptr);
    } else {
      malloc.free(ptr);
    }
  }

  static void _registerInstance(int hash, SkyleClientFfi instance) {
    _instance = instance;
  }

  static void _unregisterInstance(int hash) {
    _instance = null;
  }

  static void _onGazeCallback(SkyleGazeResponse gaze, Pointer<Void> userData) {
    final instance = _instance;
    if (instance == null) {
      _emitLog(LogLevel.warning, 'SkyleClientFfi', '_onGazeCallback: No instance found');
      return;
    }

    // Struct is passed by value from C, so we have our own copy that can't be corrupted
    try {
      instance._gazeController.add(GazesData.fromSkyleGazeResponse(gaze));
    } catch (e) {
      _emitLog(LogLevel.error, 'SkyleClientFfi', 'Error parsing gaze: $e');
    }
  }

  static void _onPositioningCallback(SkylePositioningResponse positioning, Pointer<Void> userData) {
    final instance = _instance;
    if (instance == null) {
      _emitLog(LogLevel.warning, 'SkyleClientFfi', '_onPositioningCallback: No instance found');
      return;
    }

    // Struct is passed by value from C, so we have our own copy that can't be corrupted
    try {
      instance._positioningController.add(FaceData.fromSkylePositioningResponse(positioning));
    } catch (e) {
      _emitLog(LogLevel.error, 'SkyleClientFfi', 'Error parsing positioning: $e');
    }
  }

  static void _onVersionCallback(SkyleVersionResponse version, Pointer<Void> userData) {
    final instance = _instance;
    if (instance == null) return;

    try {
      final versionData = VersionData.fromSkyleVersionResponse(version);

      // Complete the future if there's a pending request
      if (instance._versionCompleter != null && !instance._versionCompleter!.isCompleted) {
        instance._versionTimeout?.cancel();
        instance._versionTimeout = null;
        instance._versionCompleter!.complete(versionData);
        instance._versionCompleter = null;
      }
    } catch (e) {
      _emitLog(LogLevel.error, 'SkyleClientFfi', 'Error parsing version: $e');
      // Must fail the completer so skyleVersionDataProvider does not hang forever.
      if (instance._versionCompleter != null && !instance._versionCompleter!.isCompleted) {
        instance._versionTimeout?.cancel();
        instance._versionTimeout = null;
        instance._versionCompleter!.completeError(e);
        instance._versionCompleter = null;
      }
    }
  }

  static void _onControlCallback(SkyleControlMessage control, Pointer<Void> userData) {
    final instance = _instance;
    if (instance == null) return;

    // Struct is passed by value from C, so we have our own copy that can't be corrupted
    try {
      final msg = ControlMessage(
        isStandbyEnabled: control.isStandbyEnabled,
        isAutoPauseEnabled: control.isAutoPauseEnabled,
        isPauseEnabled: control.isPauseEnabled,
        trackingMode: TrackingMode.fromValue(control.trackingMode),
        gazeFilter: control.gazeFilter,
        fixationFilter: control.fixationFilter,
        isAssistiveTouchEnabled: control.isAssistiveTouchEnabled,
        showTrackingDetails: control.showTrackingDetails,
        isHidEnabled: control.isHidEnabled,
        isEthernetEnabled: control.isEthernetEnabled,
      );
      _emitLog(LogLevel.debug, 'SkyleClientFfi', 'Control received: $msg');
      instance._controlController.add(msg);
    } catch (e) {
      _emitLog(LogLevel.error, 'SkyleClientFfi', 'Error parsing control: $e');
    }
  }

  static void _onCalibrationPointCallback(SkyleNextCalibrationPoint point, Pointer<Void> userData) {
    final instance = _instance;
    if (instance == null) return;

    // Struct is passed by value from C, so we have our own copy that can't be corrupted
    instance._calibrationController.add(
      NextCalibrationPointMessage(point: CalibrationPoint(index: point.index, coordinates: Point2d(point.point.x, point.point.y))),
    );
  }

  static void _onCalibrationProgressCallback(SkyleCollectingCalibrationPoints progress, Pointer<Void> userData) {
    final instance = _instance;
    if (instance == null) return;

    // Struct is passed by value from C, so we have our own copy that can't be corrupted
    instance._calibrationController.add(ProgressCalibrationPointMessage(progress: CalibrationProgress(index: progress.index, progress: progress.progress)));
  }

  static void _onCalibrationPausedCallback(Pointer<Void> userData) {
    final instance = _instance;
    if (instance == null) return;

    instance._calibrationController.add(PausedCalibrationMessage());
  }

  static void _onCalibrationAbortedCallback(Pointer<Void> userData) {
    final instance = _instance;
    if (instance == null) return;

    instance._calibrationController.add(AbortCalibrationMessage());
  }

  static void _onCalibrationFinishedCallback(SkyleFinishedCalibration result, Pointer<Void> userData) {
    final instance = _instance;
    if (instance == null) return;

    final leftQualityPoints = <CalibrationQualityPoint>[];
    final rightQualityPoints = <CalibrationQualityPoint>[];

    for (var i = 0; i < result.leftCount; i++) {
      final qualityPoint = (result.left + i).ref;
      leftQualityPoints.add(
        CalibrationQualityPoint(
          index: qualityPoint.index,
          accuracy: Point2d.fromSkylePointf(qualityPoint.accuracy),
          precision: qualityPoint.precision,
          quality: qualityPoint.quality,
          flags: qualityPoint.flags,
          sampleCount: qualityPoint.sampleCount,
        ),
      );
    }

    for (var i = 0; i < result.rightCount; i++) {
      final qualityPoint = (result.right + i).ref;
      rightQualityPoints.add(
        CalibrationQualityPoint(
          index: qualityPoint.index,
          accuracy: Point2d.fromSkylePointf(qualityPoint.accuracy),
          precision: qualityPoint.precision,
          quality: qualityPoint.quality,
          flags: qualityPoint.flags,
          sampleCount: qualityPoint.sampleCount,
        ),
      );
    }

    instance._calibrationController.add(
      FinishedCalibrationMessage(
        result: CalibrationResult(
          left: leftQualityPoints,
          right: rightQualityPoints,
          details: result.hasDetails
              ? CalibrationDetails(
                  success: result.success,
                  reason: CalibrationFailureReason.fromValue(result.reason),
                  zeroQualityAccuracyDeg: result.zeroQualityAccuracyDeg,
                )
              : null,
        ),
      ),
    );
  }

  static void _onVideoCallback(Pointer<Uint8> data, int length, int width, int height, int channels, Pointer<Void> userData) {
    final instance = _instance;
    if (instance == null) {
      _nativeFree(data.cast());
      return;
    }

    // Drop incomplete frames (e.g. missing chunks in chunked transfer)
    if (length < width * height * channels) {
      _emitLog(LogLevel.warning, 'SkyleClientFfi', 'Video frame dropped: incomplete ${width}x$height x$channels, got $length bytes');
      _nativeFree(data.cast());
      return;
    }

    try {
      // Zero-copy: create a Dart Uint8List view backed by the C-allocated
      // buffer. A NativeFinalizer calls flutter_skyle_free() when the Dart
      // GC collects the list, so no manual free and no memcpy.
      final finalizer = _bindings?.nativeFreeFinalizer;
      final Uint8List pixelData;
      if (finalizer != null) {
        pixelData = data.asTypedList(length, finalizer: finalizer);
      } else {
        // Fallback: copy if finalizer unavailable (should not happen)
        pixelData = Uint8List.fromList(data.asTypedList(length));
        _nativeFree(data.cast());
      }
      instance._videoController.add(VideoFrame(width: width, height: height, channels: channels, pixelData: pixelData));
    } catch (e) {
      _emitLog(LogLevel.error, 'SkyleClientFfi', 'Error parsing video frame: $e');
      _nativeFree(data.cast());
    }
  }

  static void _onRecordingDataCallback(int kind, int transferId, Pointer<Uint8> data, int length, Pointer<Void> userData) {
    final instance = _instance;
    final finalizer = _bindings?.recordingFreeFinalizer;
    final freeNow = _bindings?.recordingFree;
    final controller = instance?._recordingDataController;
    if (instance == null || finalizer == null || freeNow == null || controller == null || controller.isClosed || !controller.hasListener) {
      // Nobody can take ownership: release the bridge buffer right away.
      _bindings?.recordingFree?.call(data.cast());
      return;
    }
    final SkyleRecordingData transfer;
    try {
      transfer = SkyleRecordingData.fromNative(kindValue: kind, transferId: transferId, data: data, length: length, freeFunction: finalizer, freeNow: freeNow);
    } catch (e) {
      // fromNative frees the buffer itself when it throws
      _emitLog(LogLevel.error, 'SkyleClientFfi', 'Error reading recording transfer (kind $kind): $e');
      return;
    }
    controller.add(transfer);
  }


  static void _onRecordingStatusCallback(FlutterSkyleRecordingStatus status, Pointer<Void> userData) {
    final instance = _instance;
    if (instance == null || instance._recordingStatusController.isClosed) return;
    try {
      instance._recordingStatusController.add(SkyleRecordingStatus.fromNative(status));
    } catch (e) {
      _emitLog(LogLevel.error, 'SkyleClientFfi', 'Error parsing recording status: $e');
    }
  }

  static void _onFileStatusCallback(int status, int progress, Pointer<Utf8> errorMessage, Pointer<Void> userData) {
    final instance = _instance;
    if (instance == null) return;

    // errorMessage is heap-allocated (_strdup/malloc) by the bridge -- free after reading.
    // Must use _nativeFree (CRT free) instead of malloc.free (CoTaskMemFree) on Windows.
    String? error;
    if (errorMessage.address != 0) {
      error = errorMessage.toDartString();
      _nativeFree(errorMessage.cast());
    }

    instance._fileStatusController.add(FileUploadStatus(status: FileTransferStatus.fromValue(status), progress: progress, errorMessage: error));
  }

  static void _onLoggingCallback(int level, Pointer<Utf8> message, int timestampMs, Pointer<Void> userData) {
    final instance = _instance;
    if (instance == null) {
      // No instance — still need to free the heap-allocated message.
      if (message.address != 0) _nativeFree(message.cast());
      return;
    }

    String text = '';
    if (message.address != 0) {
      text = message.toDartString();
      _nativeFree(message.cast());
    }

    final lvl = (level >= 0 && level < LogLevel.values.length) ? LogLevel.values[level] : LogLevel.information;

    instance._deviceLogController.add(SkyleLogMessage(level: lvl, source: 'device', message: text, timestamp: DateTime.fromMillisecondsSinceEpoch(timestampMs)));
  }

  static void _onDeviceInfoCallback(Pointer<Uint8> payload, int length, int timestampMs, Pointer<Void> userData) {
    if (payload.address == 0) return;
    final bytes = Uint8List.fromList(payload.asTypedList(length));
    _nativeFree(payload.cast());
    final instance = _instance;
    if (instance == null) return;

    final info = SkyleDeviceInfo.parse(bytes, timestamp: DateTime.fromMillisecondsSinceEpoch(timestampMs));
    if (info != null) instance._deviceInfoController.add(info);
  }

  static void _onPositioningExtensionCallback(Pointer<Uint8> tail, int length, int timestampMs, Pointer<Void> userData) {
    final bytes = (tail.address == 0 || length <= 0) ? Uint8List(0) : Uint8List.fromList(tail.asTypedList(length));
    if (tail.address != 0) _nativeFree(tail.cast());
    final instance = _instance;
    if (instance == null) return;
    instance._positioningExtensionController.add(SkylePositioningExtension.parse(bytes, timestamp: DateTime.fromMillisecondsSinceEpoch(timestampMs)));
  }


  static void _onStateCallback(int state, Pointer<Void> userData) {
    final instance = _instance;
    if (instance == null) {
      _emitLog(LogLevel.warning, 'SkyleClientFfi', '_onStateCallback: No instance found');
      return;
    }

    final stateObj = ConnectionState.fromValue(state);
    _emitLog(LogLevel.information, 'SkyleClientFfi', 'State changed: $stateObj');
    instance._stateController.add(stateObj);
  }

  static void _onSuspendStateCallback(bool suspended, Pointer<Utf8> holder, Pointer<Void> userData) {
    // holder is a per-delivery heap copy from the glue/bridge - free it even
    // when no instance is around to consume the event.
    String? holderAppId;
    if (holder.address != 0) {
      holderAppId = holder.toDartString();
      _nativeFree(holder.cast());
    }

    final instance = _instance;
    if (instance == null) return;

    final state = SkyleLinkSuspendState(suspended: suspended, holderAppId: suspended ? holderAppId : null);
    instance._currentSuspension = state;
    _emitLog(LogLevel.information, 'SkyleLink', 'Suspension changed: $state');
    if (!instance._suspensionController.isClosed) {
      instance._suspensionController.add(state);
    }
  }

  static void _onHostControlCallback(int controlId, Pointer<Uint8> value, int valueLen, Pointer<Utf8> senderAppId, Pointer<Void> userData) {
    // value and senderAppId are per-delivery heap copies from the fan-out -
    // free them even when no instance is around to consume the event.
    var valueBytes = Uint8List(0);
    if (value.address != 0) {
      if (valueLen > 0) {
        valueBytes = Uint8List.fromList(value.asTypedList(valueLen));
      }
      _nativeFree(value.cast());
    }
    String? sender;
    if (senderAppId.address != 0) {
      sender = senderAppId.toDartString();
      _nativeFree(senderAppId.cast());
    }

    final instance = _instance;
    if (instance == null) return;

    final control = SkyleLinkHostControl(controlId: controlId, value: valueBytes, senderAppId: sender);
    _emitLog(LogLevel.information, 'SkyleLink', 'Host control received: $control');
    if (!instance._hostControlController.isClosed) {
      instance._hostControlController.add(control);
    }
  }

  static void _onLinkClientCallback(bool connected, Pointer<Utf8> appId, int clientCount, Pointer<Void> userData) {
    // appId is a per-delivery heap copy from the fan-out - free it even when
    // no instance is around to consume the event.
    String? appIdString;
    if (appId.address != 0) {
      appIdString = appId.toDartString();
      _nativeFree(appId.cast());
    }

    final instance = _instance;
    if (instance == null) return;

    final event = SkyleLinkClientEvent(connected: connected, appId: appIdString ?? '', clientCount: clientCount);
    _emitLog(LogLevel.information, 'SkyleLink', 'Link client changed: $event');
    if (!instance._linkClientController.isClosed) {
      instance._linkClientController.add(event);
    }
  }

  static void _onHostStateCallback(int controlId, Pointer<Uint8> value, int valueLen, Pointer<Void> userData) {
    // value is a per-delivery heap copy from the fan-out - free it even when
    // no instance is around to consume the event. valueLen -1 = unknown.
    Uint8List? bytes;
    if (valueLen >= 0) {
      bytes = value.address != 0 && valueLen > 0 ? Uint8List.fromList(value.asTypedList(valueLen)) : Uint8List(0);
    }
    if (value.address != 0) _nativeFree(value.cast());

    final instance = _instance;
    if (instance == null) return;

    if (bytes == null) {
      instance._hostStates.remove(controlId);
    } else {
      instance._hostStates[controlId] = bytes;
    }
    final state = SkyleLinkHostState(controlId: controlId, value: bytes);
    _emitLog(LogLevel.information, 'SkyleLink', 'Host state changed: $state');
    if (!instance._hostStateController.isClosed) {
      instance._hostStateController.add(state);
    }
  }

  static void _onErrorCallback(Pointer<Utf8> errorMessage, Pointer<Void> userData) {
    final instance = _instance;
    if (instance == null) return;

    instance._errorController.add(errorMessage.toDartString());
  }
}
