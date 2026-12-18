// Manual FFI bindings for flutter_skyle bridge
// Based on flutter_skyle_bridge.h

import 'dart:ffi';
import 'package:ffi/ffi.dart';
import 'ffi_structs.dart';

// Opaque type for skyle_client pointer
final class SkyleClientNative extends Opaque {}

// =============================================================================
// Dart Callback Type Definitions (matching C function pointers)
// Now using structs passed by value to prevent stack corruption
// =============================================================================

typedef DartGazeCallback = Void Function(SkyleGazeResponse gaze, Pointer<Void> userData);

typedef DartPositioningCallback = Void Function(SkylePositioningResponse positioning, Pointer<Void> userData);

typedef DartVersionCallback = Void Function(SkyleVersionResponse version, Pointer<Void> userData);

typedef DartControlCallback = Void Function(SkyleControlMessage control, Pointer<Void> userData);

typedef DartCalibrationPointCallback = Void Function(SkyleNextCalibrationPoint point, Pointer<Void> userData);

typedef DartCalibrationProgressCallback = Void Function(SkyleCollectingCalibrationPoints progress, Pointer<Void> userData);

typedef DartCalibrationPausedCallback = Void Function(Pointer<Void> userData);

typedef DartCalibrationFinishedCallback = Void Function(SkyleFinishedCalibration result, Pointer<Void> userData);

// Device-initiated AbortCalibration (0x00C1).
typedef DartCalibrationAbortedCallback = Void Function(Pointer<Void> userData);

typedef DartVideoCallback = Void Function(Pointer<Uint8> data, Uint32 length, Uint16 width, Uint16 height, Uint8 channels, Pointer<Void> userData);

typedef DartFileStatusCallback = Void Function(Uint16 status, Uint16 progress, Pointer<Utf8> errorMessage, Pointer<Void> userData);

typedef DartLoggingCallback = Void Function(Uint8 level, Pointer<Utf8> message, Int64 timestampMs, Pointer<Void> userData);

// DeviceInfo stream snapshot (0x00F3): `payload` is a heap-allocated copy of the layout-1 payload that Dart must free
// with flutter_skyle_free.
typedef DartDeviceInfoCallback = Void Function(Pointer<Uint8> payload, Int32 length, Int64 timestampMs, Pointer<Void> userData);

// Extension tail of one positioning frame (0x00B1, the bytes after the face), right before its positioning callback.
// `tail` is a heap copy Dart must free with flutter_skyle_free (null when length is 0).
typedef DartPositioningExtensionCallback = Void Function(Pointer<Uint8> tail, Int32 length, Int64 timestampMs, Pointer<Void> userData);

typedef DartStateCallback = Void Function(Int32 state, Pointer<Void> userData);

typedef DartErrorCallback = Void Function(Pointer<Utf8> errorMessage, Pointer<Void> userData);

// Skyle Link: suspension state changed. `holder` is a heap-allocated copy
// (or nullptr when not suspended) that Dart must free with flutter_skyle_free.
typedef DartSuspendStateCallback = Void Function(Bool suspended, Pointer<Utf8> holder, Pointer<Void> userData);

// Skyle Link: HOST_CONTROL command received by the hub this process serves.
// `value` (nullptr when valueLen is 0) and `senderAppId` are heap-allocated
// copies that Dart must free with flutter_skyle_free.
typedef DartHostControlCallback = Void Function(Uint16 controlId, Pointer<Uint8> value, Int32 valueLen, Pointer<Utf8> senderAppId, Pointer<Void> userData);

// Skyle Link: a client connected to / disconnected from the hub this process
// serves. `appId` is a heap-allocated copy that Dart must free with
// flutter_skyle_free.
typedef DartLinkClientCallback = Void Function(Bool connected, Pointer<Utf8> appId, Int32 clientCount, Pointer<Void> userData);

// Skyle Link: the hub-hosting app's published state of one control changed
// (HOST_STATE; delivered to link clients only). `value` is a heap-allocated
// copy that Dart must free with flutter_skyle_free (nullptr when valueLen <= 0);
// valueLen -1 means the state became unknown (link to the hub gone).
typedef DartHostStateCallback = Void Function(Uint16 controlId, Pointer<Uint8> value, Int32 valueLen, Pointer<Void> userData);

// =============================================================================
// Callbacks Structure (matches flutter_skyle_callbacks from C)
// =============================================================================

final class FlutterSkyleCallbacks extends Struct {
  external Pointer<NativeFunction<DartGazeCallback>> onGaze;
  external Pointer<NativeFunction<DartPositioningCallback>> onPositioning;
  external Pointer<NativeFunction<DartVersionCallback>> onVersion;
  external Pointer<NativeFunction<DartControlCallback>> onControl;
  external Pointer<NativeFunction<DartCalibrationPointCallback>> onCalibrationPoint;
  external Pointer<NativeFunction<DartCalibrationProgressCallback>> onCalibrationProgress;
  external Pointer<NativeFunction<DartCalibrationPausedCallback>> onCalibrationPaused;
  external Pointer<NativeFunction<DartCalibrationFinishedCallback>> onCalibrationFinished;
  external Pointer<NativeFunction<DartVideoCallback>> onVideo;
  external Pointer<NativeFunction<DartFileStatusCallback>> onFileStatus;
  external Pointer<NativeFunction<DartLoggingCallback>> onLogging;
  external Pointer<NativeFunction<DartStateCallback>> onStateChange;
  external Pointer<NativeFunction<DartErrorCallback>> onError;
  external Pointer<Void> userData;

  // Appended fields ONLY below this line: the layout above is ABI shared with
  // the native flutter_skyle_callbacks struct (single source of truth:
  // native/fanout/flutter_skyle_fanout.h; the darwin header keeps a
  // field-identical iOS copy) - field order must stay identical.
  // onSuspendState is dispatched by the subscriber fan-out on all pull-mode
  // platforms; it never fires on iOS (no Skyle Link supervisor there).
  external Pointer<NativeFunction<DartSuspendStateCallback>> onSuspendState;

  // onHostControl then onLinkClient (this order is ABI): HOST_CONTROL
  // commands and hub client presence, delivered to the hub owner only; like
  // onSuspendState they never fire on iOS.
  external Pointer<NativeFunction<DartHostControlCallback>> onHostControl;
  external Pointer<NativeFunction<DartLinkClientCallback>> onLinkClient;

  // onHostState (appended after onLinkClient - order is ABI): HOST_STATE
  // changes, delivered while this process is a link client; never fires on iOS.
  external Pointer<NativeFunction<DartHostStateCallback>> onHostState;

  // onCalibrationAborted (appended after onHostState - order is ABI): the
  // device aborted the running calibration; fires on every platform.
  external Pointer<NativeFunction<DartCalibrationAbortedCallback>> onCalibrationAborted;

  // onDeviceInfo (appended after onCalibrationAborted - order is ABI): DeviceInfo stream snapshots; fires on every
  // platform.
  external Pointer<NativeFunction<DartDeviceInfoCallback>> onDeviceInfo;

  // onPositioningExtension (appended after onDeviceInfo - order is ABI): the PositioningExtension (glasses state) of
  // every positioning frame; fires on every platform.
  external Pointer<NativeFunction<DartPositioningExtensionCallback>> onPositioningExtension;
}

// =============================================================================
// Survey recording (native/fanout/flutter_skyle_recording_fanout.h). A separate
// subscriber table, NOT a field of FlutterSkyleCallbacks.
// =============================================================================

// One reassembled transfer (a sealed envelope, opaque): `length` bytes at `data`, bridge-allocated and owned by Dart; free
// it with flutter_skyle_recording_free (the finalizer of SkyleRecordingData).
typedef DartRecordingDataCallback = Void Function(Uint8 kind, Uint16 transferId, Pointer<Uint8> data, Uint32 length, Pointer<Void> userData);

typedef DartRecordingStatusCallback = Void Function(FlutterSkyleRecordingStatus status, Pointer<Void> userData);

final class FlutterSkyleRecordingCallbacks extends Struct {
  external Pointer<NativeFunction<DartRecordingDataCallback>> onData;
  external Pointer<NativeFunction<DartRecordingStatusCallback>> onStatus;
  external Pointer<Void> userData;
}

// =============================================================================
// C Function Signatures
// =============================================================================

// Client lifecycle (new singleton API)
typedef FlutterSkyleIsInitializedNative = Bool Function();
typedef FlutterSkyleIsInitialized = bool Function();

typedef FlutterSkyleGetInstanceNative = Pointer<SkyleClientNative> Function();
typedef FlutterSkyleGetInstance = Pointer<SkyleClientNative> Function();

typedef FlutterSkyleSetCallbacksNative = Int32 Function(Pointer<SkyleClientNative> client, Pointer<FlutterSkyleCallbacks> callbacks);
typedef FlutterSkyleSetCallbacks = int Function(Pointer<SkyleClientNative> client, Pointer<FlutterSkyleCallbacks> callbacks);

typedef FlutterSkyleClearCallbacksNative = Void Function(Pointer<SkyleClientNative> client);
typedef FlutterSkyleClearCallbacks = void Function(Pointer<SkyleClientNative> client);

// Multi-engine callback fan-out (all pull-mode platforms: Android, macOS,
// Windows; iOS stays single-slot push mode): each Flutter engine registers
// its own subscriber and receives every callback independently.
typedef FlutterSkyleAddCallbacksNative = Int64 Function(Pointer<SkyleClientNative> client, Pointer<FlutterSkyleCallbacks> callbacks);
typedef FlutterSkyleAddCallbacks = int Function(Pointer<SkyleClientNative> client, Pointer<FlutterSkyleCallbacks> callbacks);

// Desktop variant with an engine token (PlatformDispatcher.engineId): a
// re-add with the same non-zero token atomically reaps the previous
// subscriber carrying it - the hot-restart path where no host-side (Kotlin)
// bookkeeping exists. Android keeps the plain add + reportSubscriberHandle.
typedef FlutterSkyleAddCallbacksEngineNative = Int64 Function(Pointer<SkyleClientNative> client, Pointer<FlutterSkyleCallbacks> callbacks, Int64 engineToken);
typedef FlutterSkyleAddCallbacksEngine = int Function(Pointer<SkyleClientNative> client, Pointer<FlutterSkyleCallbacks> callbacks, int engineToken);

typedef FlutterSkyleRemoveCallbacksNative = Int32 Function(Pointer<SkyleClientNative> client, Int64 handle);
typedef FlutterSkyleRemoveCallbacks = int Function(Pointer<SkyleClientNative> client, int handle);

typedef FlutterSkyleDestroyNative = Void Function(Pointer<SkyleClientNative> client);
typedef FlutterSkyleDestroy = void Function(Pointer<SkyleClientNative> client);

// Connection control
typedef FlutterSkyleConnectNative = Int32 Function(Pointer<SkyleClientNative> client);
typedef FlutterSkyleConnect = int Function(Pointer<SkyleClientNative> client);

typedef FlutterSkyleDisconnectNative = Int32 Function(Pointer<SkyleClientNative> client);
typedef FlutterSkyleDisconnect = int Function(Pointer<SkyleClientNative> client);

// Feature control
typedef FlutterSkyleEnableStreamNative = Int32 Function(Pointer<SkyleClientNative> client, Bool enable);
typedef FlutterSkyleEnableStream = int Function(Pointer<SkyleClientNative> client, bool enable);

typedef FlutterSkyleRequestVersionNative = Int32 Function(Pointer<SkyleClientNative> client);
typedef FlutterSkyleRequestVersion = int Function(Pointer<SkyleClientNative> client);

// Calibration control
typedef FlutterSkyleStartCalibrationNative = Int32 Function(Pointer<SkyleClientNative> client, Pointer<SkyleConfigureCalibration> config);
typedef FlutterSkyleStartCalibration = int Function(Pointer<SkyleClientNative> client, Pointer<SkyleConfigureCalibration> config);

typedef FlutterSkyleCollectCalibrationPointsNative = Int32 Function(Pointer<SkyleClientNative> client);
typedef FlutterSkyleCollectCalibrationPoints = int Function(Pointer<SkyleClientNative> client);

typedef FlutterSkyleAbortCalibrationNative = Int32 Function(Pointer<SkyleClientNative> client);
typedef FlutterSkyleAbortCalibration = int Function(Pointer<SkyleClientNative> client);

typedef FlutterSkyleCollectCalibrationPointsAtNative = Int32 Function(Pointer<SkyleClientNative> client, Uint8 index);
typedef FlutterSkyleCollectCalibrationPointsAt = int Function(Pointer<SkyleClientNative> client, int index);

typedef FlutterSkyleSendControlNative = Int32 Function(Pointer<SkyleClientNative> client, Pointer<SkyleControlMessage> message);
typedef FlutterSkyleSendControl = int Function(Pointer<SkyleClientNative> client, Pointer<SkyleControlMessage> message);

typedef FlutterSkyleSendDisplayInfoNative = Int32 Function(Pointer<SkyleClientNative> client, Pointer<SkyleSetDisplayInfo> info);
typedef FlutterSkyleSendDisplayInfo = int Function(Pointer<SkyleClientNative> client, Pointer<SkyleSetDisplayInfo> info);

typedef FlutterSkyleSendHostInfoNative = Int32 Function(Pointer<SkyleClientNative> client, Pointer<SkyleSetHostInfo> info);
typedef FlutterSkyleSendHostInfo = int Function(Pointer<SkyleClientNative> client, Pointer<SkyleSetHostInfo> info);

typedef FlutterSkyleSendTrackingPowerModeNative = Int32 Function(Pointer<SkyleClientNative> client, Pointer<SkyleSetTrackingPowerMode> mode);
typedef FlutterSkyleSendTrackingPowerMode = int Function(Pointer<SkyleClientNative> client, Pointer<SkyleSetTrackingPowerMode> mode);

// USB data feeding functions REMOVED - now handled by Kotlin via JNI callbacks
// feedUsbData, getPendingWrite, clearPendingWrite no longer exist

// File transfer
typedef FlutterSkyleUploadFileNative = Int32 Function(Pointer<SkyleClientNative> client, Pointer<Utf8> path, Pointer<Uint8> data, Uint32 dataLen, Pointer<Uint8> sha256Hash);
typedef FlutterSkyleUploadFile = int Function(Pointer<SkyleClientNative> client, Pointer<Utf8> path, Pointer<Uint8> data, int dataLen, Pointer<Uint8> sha256Hash);

typedef FlutterSkyleCancelUploadNative = Int32 Function(Pointer<SkyleClientNative> client);
typedef FlutterSkyleCancelUpload = int Function(Pointer<SkyleClientNative> client);

// State query
typedef FlutterSkyleGetStateNative = Int32 Function(Pointer<SkyleClientNative> client);
typedef FlutterSkyleGetState = int Function(Pointer<SkyleClientNative> client);

typedef FlutterSkyleGetLastErrorNative = Pointer<Utf8> Function(Pointer<SkyleClientNative> client);
typedef FlutterSkyleGetLastError = Pointer<Utf8> Function(Pointer<SkyleClientNative> client);

// Survey recording
typedef FlutterSkyleAddRecordingCallbacksNative = Int64 Function(
  Pointer<SkyleClientNative> client,
  Pointer<FlutterSkyleRecordingCallbacks> callbacks,
  Int64 engineToken,
);
typedef FlutterSkyleAddRecordingCallbacks = int Function(Pointer<SkyleClientNative> client, Pointer<FlutterSkyleRecordingCallbacks> callbacks, int engineToken);

typedef FlutterSkyleRemoveRecordingCallbacksNative = Int32 Function(Pointer<SkyleClientNative> client, Int64 handle);
typedef FlutterSkyleRemoveRecordingCallbacks = int Function(Pointer<SkyleClientNative> client, int handle);

typedef FlutterSkyleSendRecordingRequestNative = Int32 Function(
  Pointer<SkyleClientNative> client,
  Uint8 enable,
  Uint16 fullFrameIntervalMs,
  Uint8 eyeDataRateHz,
  Uint8 flags,
);
typedef FlutterSkyleSendRecordingRequest = int Function(
  Pointer<SkyleClientNative> client,
  int enable,
  int fullFrameIntervalMs,
  int eyeDataRateHz,
  int flags,
);

typedef FlutterSkyleSupportsRecordingNative = Bool Function(Pointer<SkyleClientNative> client);
typedef FlutterSkyleSupportsRecording = bool Function(Pointer<SkyleClientNative> client);

// Memory management (Windows: CRT free vs CoTaskMemFree mismatch)
typedef FlutterSkyleFreeNative = Void Function(Pointer<Void> ptr);
typedef FlutterSkyleFree = void Function(Pointer<Void> ptr);

// =============================================================================
// Skyle Link (multi-app sharing) - exported by the shared link glue that is
// compiled into every platform shim (flutter_skyle_link_glue.c). All symbols
// resolve from the SAME library the rest of the bindings use; they are
// nullable because an older prebuilt shim may not export them yet.
// =============================================================================

typedef FlutterSkyleLinkGlueInstallNative = Void Function(Pointer<SkyleClientNative> client);
typedef FlutterSkyleLinkGlueInstall = void Function(Pointer<SkyleClientNative> client);

typedef FlutterSkyleSetIdentityNative = Void Function(Pointer<Utf8> appId, Uint8 tier, Bool usbCapable);
typedef FlutterSkyleSetIdentity = void Function(Pointer<Utf8> appId, int tier, bool usbCapable);

typedef FlutterSkyleSetSupervisorEnabledNative = Void Function(Bool enabled);
typedef FlutterSkyleSetSupervisorEnabled = void Function(bool enabled);

// skyle_link_supervisor_mode: 0 disabled, 1 deciding, 2 owner, 3 client, 4 usb fallback.
typedef FlutterSkyleGetSupervisorModeNative = Int32 Function();
typedef FlutterSkyleGetSupervisorMode = int Function();

typedef FlutterSkyleLinkSetSuspendedNative = Int32 Function(Pointer<SkyleClientNative> client, Bool suspended);
typedef FlutterSkyleLinkSetSuspended = int Function(Pointer<SkyleClientNative> client, bool suspended);

typedef FlutterSkyleGetSuspensionStateNative = Void Function(Pointer<Bool> suspended, Pointer<Utf8> holderBuf, Size bufLen);
typedef FlutterSkyleGetSuspensionState = void Function(Pointer<Bool> suspended, Pointer<Utf8> holderBuf, int bufLen);

typedef FlutterSkyleLinkSendHostControlNative = Int32 Function(Pointer<SkyleClientNative> client, Uint16 controlId, Pointer<Uint8> value, Uint16 valueLen);
typedef FlutterSkyleLinkSendHostControl = int Function(Pointer<SkyleClientNative> client, int controlId, Pointer<Uint8> value, int valueLen);

// HOST_STATE read-back (link client): full value length >= 0, or -1 when unknown.
typedef FlutterSkyleLinkGetHostStateNative = Int32 Function(Pointer<SkyleClientNative> client, Uint16 controlId, Pointer<Uint8> value, Uint16 valueCap);
typedef FlutterSkyleLinkGetHostState = int Function(Pointer<SkyleClientNative> client, int controlId, Pointer<Uint8> value, int valueCap);

// 1 visible, 0 hidden, -1 unknown.
typedef FlutterSkyleLinkGetHostVisibilityNative = Int32 Function(Pointer<SkyleClientNative> client, Uint16 controlId);
typedef FlutterSkyleLinkGetHostVisibility = int Function(Pointer<SkyleClientNative> client, int controlId);

// Hosting-app side publish (process-wide, mode independent); skyle_result.
typedef FlutterSkyleLinkPublishHostStateNative = Int32 Function(Uint16 controlId, Pointer<Uint8> value, Uint16 valueLen);
typedef FlutterSkyleLinkPublishHostState = int Function(int controlId, Pointer<Uint8> value, int valueLen);

// HELLO_ACK capability bits of the linked hub; 0 when not a link client.
typedef FlutterSkyleLinkGetHubCapabilitiesNative = Uint32 Function(Pointer<SkyleClientNative> client);
typedef FlutterSkyleLinkGetHubCapabilities = int Function(Pointer<SkyleClientNative> client);


// =============================================================================
// Bindings Class
// =============================================================================

/// Low-level FFI bindings to flutter_skyle C library
/// Do not use directly - use SkyleClient instead
class SkyleClientBindings {
  final DynamicLibrary _dylib;

  late final FlutterSkyleIsInitialized isInitialized;
  late final FlutterSkyleGetInstance getInstance;
  late final FlutterSkyleSetCallbacks setCallbacks;
  late final FlutterSkyleClearCallbacks clearCallbacks;
  late final FlutterSkyleDestroy destroy;
  late final FlutterSkyleConnect connect;
  late final FlutterSkyleDisconnect disconnect;
  late final FlutterSkyleEnableStream enableGaze;
  late final FlutterSkyleEnableStream enablePositioning;
  late final FlutterSkyleRequestVersion requestVersion;
  late final FlutterSkyleEnableStream enableControl;
  late final FlutterSkyleSendControl sendControl;
  late final FlutterSkyleSendDisplayInfo sendDisplayInfo;
  late final FlutterSkyleSendHostInfo sendHostInfo;
  late final FlutterSkyleSendTrackingPowerMode sendTrackingPowerMode;
  late final FlutterSkyleStartCalibration startCalibration;
  late final FlutterSkyleCollectCalibrationPoints collectCalibrationPoints;
  late final FlutterSkyleAbortCalibration abortCalibration;

  /// Indexed StartCollecting (separate lookup: null against a shim that
  /// predates it; the caller then sends the legacy message).
  late final FlutterSkyleCollectCalibrationPointsAt? collectCalibrationPointsAt;
  late final FlutterSkyleEnableStream enableVideo;
  late final FlutterSkyleEnableStream enableLogging;
  late final FlutterSkyleEnableStream enableDeviceInfo;
  late final FlutterSkyleUploadFile uploadFile;
  late final FlutterSkyleCancelUpload cancelUpload;
  // feedUsbData, getPendingWrite, clearPendingWrite REMOVED
  late final FlutterSkyleGetState getState;
  late final FlutterSkyleGetLastError getLastError;

  /// Multi-engine callback fan-out (all pull-mode platform bridges export
  /// these; null on iOS and against older single-slot desktop binaries).
  late final FlutterSkyleAddCallbacks? addCallbacks;
  late final FlutterSkyleAddCallbacksEngine? addCallbacksEngine;
  late final FlutterSkyleRemoveCallbacks? removeCallbacks;
  late final FlutterSkyleFree? nativeFree;

  /// Skyle Link symbols (shared link glue, all platforms). Null when the
  /// loaded shim predates Skyle Link support.
  late final FlutterSkyleLinkGlueInstall? linkGlueInstall;
  late final FlutterSkyleSetIdentity? setLinkIdentity;
  late final FlutterSkyleSetSupervisorEnabled? setSupervisorEnabled;
  late final FlutterSkyleGetSupervisorMode? getSupervisorMode;
  late final FlutterSkyleLinkSetSuspended? linkSetSuspended;
  late final FlutterSkyleGetSuspensionState? getSuspensionState;

  /// Host-control send (separate lookup: an older shim exports the other
  /// Skyle Link symbols but predates HOST_CONTROL support).
  late final FlutterSkyleLinkSendHostControl? linkSendHostControl;

  /// HOST_STATE symbols (separate lookup: a shim may export host-control
  /// send but predate host-state read-back / publish).
  late final FlutterSkyleLinkGetHostState? linkGetHostState;
  late final FlutterSkyleLinkGetHostVisibility? linkGetHostVisibility;
  late final FlutterSkyleLinkPublishHostState? linkPublishHostState;
  late final FlutterSkyleLinkGetHubCapabilities? linkGetHubCapabilities;

  /// Survey recording (separate lookup block: null against a shim that predates it,
  /// which then reports recording as unsupported).
  late final FlutterSkyleAddRecordingCallbacks? addRecordingCallbacks;
  late final FlutterSkyleRemoveRecordingCallbacks? removeRecordingCallbacks;
  late final FlutterSkyleSendRecordingRequest? sendRecordingRequest;
  late final FlutterSkyleSupportsRecording? supportsRecording;

  /// Frees a recording data buffer (flutter_skyle_recording_free) when it was not handed to a typed list.
  late final FlutterSkyleFree? recordingFree;

  /// flutter_skyle_recording_free as a finalizer target for SkyleRecordingData / Pointer.asTypedList.
  late final Pointer<NativeFinalizerFunction>? recordingFreeFinalizer;

  /// Native function pointer for flutter_skyle_free, suitable for
  /// [NativeFinalizer] / [Pointer.asTypedList] finalizer parameter.
  late final Pointer<NativeFinalizerFunction>? nativeFreeFinalizer;

  SkyleClientBindings(this._dylib) {
    isInitialized = _dylib.lookup<NativeFunction<FlutterSkyleIsInitializedNative>>('flutter_skyle_is_initialized').asFunction();

    getInstance = _dylib.lookup<NativeFunction<FlutterSkyleGetInstanceNative>>('flutter_skyle_get_instance').asFunction();

    setCallbacks = _dylib.lookup<NativeFunction<FlutterSkyleSetCallbacksNative>>('flutter_skyle_set_callbacks').asFunction();

    clearCallbacks = _dylib.lookup<NativeFunction<FlutterSkyleClearCallbacksNative>>('flutter_skyle_clear_callbacks').asFunction();

    destroy = _dylib.lookup<NativeFunction<FlutterSkyleDestroyNative>>('flutter_skyle_destroy').asFunction();

    connect = _dylib.lookup<NativeFunction<FlutterSkyleConnectNative>>('flutter_skyle_connect').asFunction();

    disconnect = _dylib.lookup<NativeFunction<FlutterSkyleDisconnectNative>>('flutter_skyle_disconnect').asFunction();

    enableGaze = _dylib.lookup<NativeFunction<FlutterSkyleEnableStreamNative>>('flutter_skyle_enable_gaze').asFunction();

    enablePositioning = _dylib.lookup<NativeFunction<FlutterSkyleEnableStreamNative>>('flutter_skyle_enable_positioning').asFunction();

    requestVersion = _dylib.lookup<NativeFunction<FlutterSkyleRequestVersionNative>>('flutter_skyle_request_version').asFunction();

    enableControl = _dylib.lookup<NativeFunction<FlutterSkyleEnableStreamNative>>('flutter_skyle_enable_control').asFunction();

    sendControl = _dylib.lookup<NativeFunction<FlutterSkyleSendControlNative>>('flutter_skyle_send_control').asFunction();

    sendDisplayInfo = _dylib.lookup<NativeFunction<FlutterSkyleSendDisplayInfoNative>>('flutter_skyle_send_display_info').asFunction();

    sendHostInfo = _dylib.lookup<NativeFunction<FlutterSkyleSendHostInfoNative>>('flutter_skyle_send_host_info').asFunction();

    sendTrackingPowerMode = _dylib.lookup<NativeFunction<FlutterSkyleSendTrackingPowerModeNative>>('flutter_skyle_send_tracking_power_mode').asFunction();

    startCalibration = _dylib.lookup<NativeFunction<FlutterSkyleStartCalibrationNative>>('flutter_skyle_start_calibration').asFunction();

    collectCalibrationPoints = _dylib.lookup<NativeFunction<FlutterSkyleCollectCalibrationPointsNative>>('flutter_skyle_collect_calibration_points').asFunction();

    abortCalibration = _dylib.lookup<NativeFunction<FlutterSkyleAbortCalibrationNative>>('flutter_skyle_abort_calibration').asFunction();

    try {
      collectCalibrationPointsAt = _dylib
          .lookup<NativeFunction<FlutterSkyleCollectCalibrationPointsAtNative>>('flutter_skyle_collect_calibration_points_at')
          .asFunction();
    } catch (_) {
      collectCalibrationPointsAt = null;
    }

    enableVideo = _dylib.lookup<NativeFunction<FlutterSkyleEnableStreamNative>>('flutter_skyle_enable_video').asFunction();

    enableLogging = _dylib.lookup<NativeFunction<FlutterSkyleEnableStreamNative>>('flutter_skyle_enable_logging').asFunction();
    enableDeviceInfo = _dylib.lookup<NativeFunction<FlutterSkyleEnableStreamNative>>('flutter_skyle_enable_device_info').asFunction();

    uploadFile = _dylib.lookup<NativeFunction<FlutterSkyleUploadFileNative>>('flutter_skyle_upload_file').asFunction();

    cancelUpload = _dylib.lookup<NativeFunction<FlutterSkyleCancelUploadNative>>('flutter_skyle_cancel_upload').asFunction();

    // feedUsbData, getPendingWrite, clearPendingWrite lookups REMOVED

    getState = _dylib.lookup<NativeFunction<FlutterSkyleGetStateNative>>('flutter_skyle_get_state').asFunction();

    getLastError = _dylib.lookup<NativeFunction<FlutterSkyleGetLastErrorNative>>('flutter_skyle_get_last_error').asFunction();

    // Free memory allocated by the C bridge. Exported on all platforms so that
    // Dart can attach a NativeFinalizer for zero-copy video frame ownership.
    // On Windows this is critical (CRT free != CoTaskMemFree); on other
    // platforms it wraps the standard free().
    try {
      nativeFree = _dylib.lookup<NativeFunction<FlutterSkyleFreeNative>>('flutter_skyle_free').asFunction();
      nativeFreeFinalizer = _dylib.lookup<NativeFinalizerFunction>('flutter_skyle_free');
    } catch (_) {
      nativeFree = null;
      nativeFreeFinalizer = null;
    }

    // Multi-engine fan-out symbols (all pull-mode platform bridges; absent on
    // iOS and in older single-slot desktop binaries).
    try {
      addCallbacks = _dylib.lookup<NativeFunction<FlutterSkyleAddCallbacksNative>>('flutter_skyle_add_callbacks').asFunction();
      removeCallbacks = _dylib.lookup<NativeFunction<FlutterSkyleRemoveCallbacksNative>>('flutter_skyle_remove_callbacks').asFunction();
    } catch (_) {
      addCallbacks = null;
      removeCallbacks = null;
    }

    // Engine-token add (separate try block: an intermediate Android binary
    // exports the plain add but predates the engine variant).
    try {
      addCallbacksEngine = _dylib.lookup<NativeFunction<FlutterSkyleAddCallbacksEngineNative>>('flutter_skyle_add_callbacks_engine').asFunction();
    } catch (_) {
      addCallbacksEngine = null;
    }

    // Survey recording (own try block: an older shim predates all of it).
    try {
      addRecordingCallbacks = _dylib.lookup<NativeFunction<FlutterSkyleAddRecordingCallbacksNative>>('flutter_skyle_add_recording_callbacks').asFunction();
      removeRecordingCallbacks = _dylib
          .lookup<NativeFunction<FlutterSkyleRemoveRecordingCallbacksNative>>('flutter_skyle_remove_recording_callbacks')
          .asFunction();
      sendRecordingRequest = _dylib.lookup<NativeFunction<FlutterSkyleSendRecordingRequestNative>>('flutter_skyle_send_recording_request').asFunction();
      supportsRecording = _dylib.lookup<NativeFunction<FlutterSkyleSupportsRecordingNative>>('flutter_skyle_supports_recording').asFunction();
      recordingFree = _dylib.lookup<NativeFunction<FlutterSkyleFreeNative>>('flutter_skyle_recording_free').asFunction();
      recordingFreeFinalizer = _dylib.lookup<NativeFinalizerFunction>('flutter_skyle_recording_free');
    } catch (_) {
      addRecordingCallbacks = null;
      removeRecordingCallbacks = null;
      sendRecordingRequest = null;
      supportsRecording = null;
      recordingFree = null;
      recordingFreeFinalizer = null;
    }

    // Skyle Link glue symbols - ship in every current platform shim, but stay
    // nullable so the Dart layer degrades gracefully against an older binary
    // (all Skyle Link features then report unavailable instead of crashing).
    try {
      linkGlueInstall = _dylib.lookup<NativeFunction<FlutterSkyleLinkGlueInstallNative>>('flutter_skyle_link_glue_install').asFunction();
      setLinkIdentity = _dylib.lookup<NativeFunction<FlutterSkyleSetIdentityNative>>('flutter_skyle_set_identity').asFunction();
      setSupervisorEnabled = _dylib.lookup<NativeFunction<FlutterSkyleSetSupervisorEnabledNative>>('flutter_skyle_set_supervisor_enabled').asFunction();
      getSupervisorMode = _dylib.lookup<NativeFunction<FlutterSkyleGetSupervisorModeNative>>('flutter_skyle_get_supervisor_mode').asFunction();
      linkSetSuspended = _dylib.lookup<NativeFunction<FlutterSkyleLinkSetSuspendedNative>>('flutter_skyle_link_set_suspended').asFunction();
      getSuspensionState = _dylib.lookup<NativeFunction<FlutterSkyleGetSuspensionStateNative>>('flutter_skyle_get_suspension_state').asFunction();
    } catch (_) {
      linkGlueInstall = null;
      setLinkIdentity = null;
      setSupervisorEnabled = null;
      getSupervisorMode = null;
      linkSetSuspended = null;
      getSuspensionState = null;
    }

    // Host-control send (own try block, pattern of addCallbacksEngine: an
    // older shim exports the block above but predates this symbol - only
    // host control then reports unavailable).
    try {
      linkSendHostControl = _dylib.lookup<NativeFunction<FlutterSkyleLinkSendHostControlNative>>('flutter_skyle_link_send_host_control').asFunction();
    } catch (_) {
      linkSendHostControl = null;
    }

    // HOST_STATE (own try block: an older shim may export host-control send
    // but predate the state read-back / publish symbols).
    try {
      linkGetHostState = _dylib.lookup<NativeFunction<FlutterSkyleLinkGetHostStateNative>>('flutter_skyle_link_get_host_state').asFunction();
      linkGetHostVisibility = _dylib.lookup<NativeFunction<FlutterSkyleLinkGetHostVisibilityNative>>('flutter_skyle_link_get_host_visibility').asFunction();
      linkPublishHostState = _dylib.lookup<NativeFunction<FlutterSkyleLinkPublishHostStateNative>>('flutter_skyle_link_publish_host_state').asFunction();
      linkGetHubCapabilities = _dylib.lookup<NativeFunction<FlutterSkyleLinkGetHubCapabilitiesNative>>('flutter_skyle_link_get_hub_capabilities').asFunction();
    } catch (_) {
      linkGetHostState = null;
      linkGetHostVisibility = null;
      linkPublishHostState = null;
      linkGetHubCapabilities = null;
    }
  }
}
