import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter_skyle/flutter_skyle_internal.dart';
import 'package:flutter_skyle/src/ffi/ffi_structs.dart';
import 'package:flutter_test/flutter_test.dart';

class _FreeLog {
  final freed = <Pointer<Void>>[];
  void freeNow(Pointer<Void> p) {
    freed.add(p);
    malloc.free(p);
  }
}

Uint8List _envelope(int length) => Uint8List.fromList(List<int>.generate(length, (i) => (i * 31 + 7) & 0xFF));

SkyleRecordingData _wrap(Uint8List bytes, _FreeLog log, {int kind = 1, int transferId = 5}) {
  final pointer = malloc.allocate<Uint8>(bytes.length);
  pointer.asTypedList(bytes.length).setAll(0, bytes);
  return SkyleRecordingData.fromNative(kindValue: kind, transferId: transferId, data: pointer, length: bytes.length, freeFunction: malloc.nativeFree, freeNow: log.freeNow);
}

void main() {
  test('status struct matches the C bridge ABI', () {
    expect(sizeOf<FlutterSkyleRecordingStatus>(), 80);
  });

  test('withBytes hands out the envelope bytes and frees the buffer right after', () {
    final log = _FreeLog();
    final bytes = _envelope(500);
    final data = _wrap(bytes, log, kind: 2, transferId: 9);
    expect(data.kind, SkyleRecordingKind.fullFrame);
    expect(data.transferId, 9);
    expect(data.length, 500);
    expect(data.isReleased, isFalse);
    final copy = data.withBytes((view) => Uint8List.fromList(view));
    expect(copy, bytes);
    expect(data.isReleased, isTrue);
    expect(log.freed, hasLength(1));
    expect(() => data.withBytes((_) => 0), throwsStateError);
    data.release();
    expect(log.freed, hasLength(1), reason: 'release after withBytes is a no-op');
  });

  test('withBytes frees when the action throws and when a returned Future completes', () async {
    final log = _FreeLog();
    final thrown = _wrap(_envelope(64), log);
    expect(() => thrown.withBytes<void>((_) => throw StateError('boom')), throwsStateError);
    expect(thrown.isReleased, isTrue);
    expect(log.freed, hasLength(1));

    final completer = Completer<void>();
    final pending = _wrap(_envelope(64), log);
    final future = pending.withBytes((_) => completer.future);
    expect(pending.isReleased, isFalse, reason: 'held until the Future completes');
    completer.complete();
    await future;
    await Future<void>.delayed(Duration.zero);
    expect(pending.isReleased, isTrue);
    expect(log.freed, hasLength(2));

    final failing = _wrap(_envelope(64), log);
    final failed = failing.withBytes((_) => Future<void>.error(StateError('write failed')));
    await expectLater(failed, throwsStateError);
    await Future<void>.delayed(Duration.zero);
    expect(failing.isReleased, isTrue);
    expect(log.freed, hasLength(3));
  });

  test('release frees once; an empty envelope is fine', () {
    final log = _FreeLog();
    final data = _wrap(_envelope(1), log);
    data.release();
    data.release();
    expect(log.freed, hasLength(1));
    expect(data.toString(), contains('released'));
  });

  test('an unknown kind frees the buffer and throws', () {
    final log = _FreeLog();
    expect(() => _wrap(_envelope(16), log, kind: 3), throwsFormatException);
    expect(log.freed, hasLength(1));
  });
}
