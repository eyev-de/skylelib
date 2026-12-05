import 'dart:ffi';
import 'dart:typed_data';

import 'recording_kind.dart';

/// One reassembled recording transfer: a sealed envelope, end-to-end encrypted on the device for the eyeV recording key.
///
/// The bytes are opaque on the host: store or forward them unchanged (only the decryption tool in the firmware repo's tag
/// viewer can open them). skylelib only checked the envelope header (version, wrapped key length, minimum size).
///
/// The bytes live in a native buffer owned by this object and are exposed as a zero-copy view, so their lifetime needs care:
/// - [withBytes] (preferred): the view is valid inside the closure only, the buffer is freed right after it (also when it
///   throws, and for a returned Future when that completes). Copy what you keep, e.g. into a `TransferableTypedData`. Call
///   at most once.
/// - [release]: free the buffer now without reading it. Idempotent.
/// - If neither is called, a native finalizer frees the buffer when this object is garbage collected (GC timing, up to
///   ~100 MB can be held until then); do not rely on it for the capture path.
/// A view used after [release] / the end of [withBytes] is a use-after-free; a stored view cannot be revoked.
final class SkyleRecordingData implements Finalizable {
  SkyleRecordingData._(this.kind, this.transferId, this.length, Pointer<Uint8> pointer, Pointer<NativeFinalizerFunction> freeFunction, this._freeNow)
    : _pointer = pointer {
    final finalizer = _finalizer ??= NativeFinalizer(freeFunction);
    finalizer.attach(this, pointer.cast<Void>(), externalSize: length, detach: this);
  }

  /// Take ownership of a bridge buffer (`length` bytes at [data], freed by [freeNow] / the [freeFunction] finalizer). An
  /// unknown [kindValue] frees the buffer and throws a [FormatException].
  factory SkyleRecordingData.fromNative({
    required int kindValue,
    required int transferId,
    required Pointer<Uint8> data,
    required int length,
    required Pointer<NativeFinalizerFunction> freeFunction,
    required void Function(Pointer<Void>) freeNow,
  }) {
    final kind = SkyleRecordingKind.fromValue(kindValue);
    if (kind == null) {
      freeNow(data.cast());
      throw FormatException('unknown recording kind $kindValue');
    }
    return SkyleRecordingData._(kind, transferId, length, data, freeFunction, freeNow);
  }

  static NativeFinalizer? _finalizer;

  /// What the envelope carries (eye data or a full frame); also authenticated inside the envelope.
  final SkyleRecordingKind kind;

  /// Device transfer id (wraps at 65536; one counter for both kinds).
  final int transferId;

  /// Envelope length in bytes.
  final int length;

  Pointer<Uint8>? _pointer;
  final void Function(Pointer<Void>) _freeNow;

  /// True after [withBytes] ended or [release] was called.
  bool get isReleased => _pointer == null;

  /// Run [action] with a zero-copy view of the envelope bytes and free the native buffer right after it returns (also when
  /// it throws; for a returned Future, when that completes). Do not store the view. Throws a [StateError] when the buffer was
  /// already released.
  T withBytes<T>(T Function(Uint8List bytes) action) {
    final pointer = _pointer;
    if (pointer == null) {
      throw StateError('The recording bytes were already released (withBytes ended or release() was called)');
    }
    final T result;
    try {
      result = action(pointer.asTypedList(length));
    } catch (_) {
      release();
      rethrow;
    }
    if (result is Future) {
      result.then<void>((_) => release(), onError: (Object _) => release());
    } else {
      release();
    }
    return result;
  }

  /// Free the native buffer now without reading it. Idempotent.
  void release() {
    final pointer = _pointer;
    if (pointer == null) return;
    _pointer = null;
    _finalizer?.detach(this);
    _freeNow(pointer.cast<Void>());
  }

  @override
  String toString() => 'SkyleRecordingData(${kind.name}, id=$transferId, $length bytes${isReleased ? ', released' : ''})';
}
