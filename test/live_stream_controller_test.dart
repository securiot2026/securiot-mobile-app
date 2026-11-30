import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:securiot_mobile/core/api/api_exception.dart';
import 'package:securiot_mobile/core/api/device_control_repository.dart';
import 'package:securiot_mobile/screens/devices/live_stream_controller.dart';

class _Camera {
  _Camera({bool sync = false})
    : frames = StreamController<Uint8List>(sync: sync);

  final StreamController<Uint8List> frames;
  bool closed = false;
  bool aborted = false;
  int quarterTurns = 3;

  CameraStream get stream => CameraStream(
    frames: frames.stream,
    close: () => closed = true,
    quarterTurns: quarterTurns,
  );

  void send(int id) => frames.add(Uint8List.fromList([id]));
}

/// Controller plus scripted camera and decoder. Every open call gets a new
/// [_Camera] unless [openError] is set.
class _Harness {
  _Harness(this.base) {
    controller = LiveStreamController(
      open: _open,
      onStateChanged: () => changes++,
      onSessionExpired: () => expirations++,
      decode: _decode,
    );
  }

  static Future<_Harness> create(WidgetTester tester) async => _Harness(
    (await tester.runAsync(() => createTestImage(width: 4, height: 3)))!,
  );

  final ui.Image base;
  late final LiveStreamController controller;
  final cameras = <_Camera>[];
  Object? openError;

  /// Delivers frames synchronously, like several parsed from one network chunk.
  bool burst = false;

  /// When set, open calls wait for this before they resolve.
  Completer<void>? openGate;

  /// When true, decodes wait until [finishDecode] is called.
  bool holdDecodes = false;
  bool corrupt = false;
  final decoded = <int>[];
  final images = <ui.Image>[];
  Completer<void>? _pendingDecode;

  int opens = 0;
  int changes = 0;
  int expirations = 0;

  _Camera get camera => cameras.last;

  Future<CameraStream> _open(Future<void> abort) async {
    opens++;
    final camera = _Camera(sync: burst);
    abort.then((_) => camera.aborted = true);
    cameras.add(camera);
    await openGate?.future;
    final error = openError;
    if (error != null) throw error;
    return camera.stream;
  }

  Future<ui.Image> _decode(Uint8List bytes) async {
    decoded.add(bytes.first);
    if (holdDecodes) {
      _pendingDecode = Completer<void>();
      await _pendingDecode!.future;
    }
    if (corrupt) throw Exception('Invalid image data');
    final image = base.clone();
    images.add(image);
    return image;
  }

  void finishDecode() => _pendingDecode!.complete();

  void dispose() {
    controller.dispose();
    base.dispose();
  }
}

/// Flushes stream events and runs the frame that disposes replaced images.
Future<void> _flush(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
}

Future<void> _wait(WidgetTester tester, Duration duration) async {
  await tester.pump(duration);
  await tester.pump();
}

const _almost = Duration(milliseconds: 100);

void main() {
  Future<_Harness> started(WidgetTester tester) async {
    final harness = await _Harness.create(tester);
    harness.controller.ensureRunning();
    await _flush(tester);
    return harness;
  }

  testWidgets('goes live on the first decoded frame with its rotation', (
    tester,
  ) async {
    final h = await started(tester);
    expect(h.controller.isLive, isFalse);

    h.camera.send(1);
    await _flush(tester);

    expect(h.controller.isLive, isTrue);
    expect(h.controller.quarterTurns, 3);
    expect(h.controller.image.value, same(h.images.single));
    expect(h.changes, 1);

    h.camera.send(2);
    await _flush(tester);
    // Frames update the image only; the state does not change again.
    expect(h.controller.image.value, same(h.images.last));
    expect(h.changes, 1);
    h.dispose();
  });

  testWidgets('keeps one decode in flight and drops stale frames', (
    tester,
  ) async {
    final h = await _Harness.create(tester);
    h.holdDecodes = true;
    h.controller.ensureRunning();
    await _flush(tester);

    h.camera.send(1);
    await _flush(tester);
    for (final id in [2, 3, 4]) {
      h.camera.send(id);
    }
    await _flush(tester);
    expect(h.decoded, [1]);

    h.finishDecode();
    await _flush(tester);
    expect(h.decoded, [1, 4]);

    h.holdDecodes = false;
    h.finishDecode();
    await _flush(tester);
    expect(h.decoded, [1, 4]);
    expect(h.controller.image.value, same(h.images.last));
    h.dispose();
  });

  testWidgets('decodes only the newest frame of one network chunk', (
    tester,
  ) async {
    final h = await _Harness.create(tester);
    h.burst = true;
    h.controller.ensureRunning();
    await _flush(tester);

    for (final id in [1, 2, 3]) {
      h.camera.send(id);
    }
    await _flush(tester);

    expect(h.decoded, [3]);
    h.dispose();
  });

  testWidgets('disposes every replaced frame so memory stays flat', (
    tester,
  ) async {
    final h = await started(tester);

    for (var id = 0; id < 100; id++) {
      h.camera.send(id);
      await _flush(tester);
      expect(
        h.images.where((image) => !image.debugDisposed).length,
        lessThanOrEqualTo(2),
      );
    }
    await _flush(tester);

    expect(h.images, hasLength(100));
    expect(h.images.where((image) => !image.debugDisposed), [h.images.last]);

    h.controller.stop();
    await _flush(tester);
    expect(h.images.every((image) => image.debugDisposed), isTrue);
    h.dispose();
  });

  testWidgets('without a first frame in 7 s it aborts and retries in 15 s', (
    tester,
  ) async {
    final h = await started(tester);

    await _wait(tester, const Duration(seconds: 7) - _almost);
    expect(h.camera.closed, isFalse);
    await _wait(tester, _almost);

    expect(h.camera.closed, isTrue);
    expect(h.camera.aborted, isTrue);
    expect(h.changes, 1);

    await _wait(tester, const Duration(seconds: 15) - _almost);
    expect(h.opens, 1);
    await _wait(tester, _almost);
    expect(h.opens, 2);
    h.dispose();
  });

  testWidgets('the 7 s deadline also covers a request that never answers', (
    tester,
  ) async {
    final h = await _Harness.create(tester);
    h.openGate = Completer<void>();
    h.controller.ensureRunning();

    await _wait(tester, const Duration(seconds: 7));

    expect(h.camera.aborted, isTrue);
    expect(h.changes, 1);

    // The late answer belongs to a dead session, so the stream gets closed.
    h.openGate!.complete();
    await _flush(tester);
    expect(h.camera.closed, isTrue);
    expect(h.controller.isLive, isFalse);
    h.dispose();
  });

  testWidgets('a 5 s stall after delivery falls back and retries in 2 s', (
    tester,
  ) async {
    final h = await started(tester);
    h.camera.send(1);
    await _flush(tester);

    await _wait(tester, const Duration(seconds: 4));
    h.camera.send(2);
    await _flush(tester);
    await _wait(tester, const Duration(seconds: 5) - _almost);
    expect(h.controller.isLive, isTrue);
    await _wait(tester, _almost);

    expect(h.controller.isLive, isFalse);
    expect(h.controller.image.value, isNull);
    expect(h.camera.closed, isTrue);
    expect(h.camera.aborted, isTrue);

    await _wait(tester, const Duration(seconds: 2) - _almost);
    expect(h.opens, 1);
    await _wait(tester, _almost);
    expect(h.opens, 2);
    h.dispose();
  });

  for (final ending in ['ends', 'fails']) {
    testWidgets('a delivered stream that $ending retries in 2 s', (
      tester,
    ) async {
      final h = await started(tester);
      h.camera.send(1);
      await _flush(tester);

      if (ending == 'ends') {
        unawaited(h.camera.frames.close());
      } else {
        h.camera.frames.addError(const FormatException('bad part'));
      }
      await _flush(tester);

      expect(h.controller.isLive, isFalse);
      expect(h.camera.closed, isTrue);
      await _wait(tester, const Duration(seconds: 2));
      expect(h.opens, 2);
      h.dispose();
    });
  }

  testWidgets('a stream that ends before any frame retries in 15 s', (
    tester,
  ) async {
    final h = await started(tester);

    unawaited(h.camera.frames.close());
    await _flush(tester);

    await _wait(tester, const Duration(seconds: 15) - _almost);
    expect(h.opens, 1);
    await _wait(tester, _almost);
    expect(h.opens, 2);
    h.dispose();
  });

  testWidgets('a busy stream (503) retries in 15 s', (tester) async {
    final h = await _Harness.create(tester);
    h.openError = const ApiException(
      ApiErrorKind.edgeUnreachable,
      statusCode: 503,
    );
    h.controller.ensureRunning();
    await _flush(tester);
    expect(h.changes, 1);

    // Asking again during the wait does not shortcut the delay.
    h.controller.ensureRunning();
    await _wait(tester, const Duration(seconds: 15) - _almost);
    expect(h.opens, 1);
    await _wait(tester, _almost);
    expect(h.opens, 2);
    h.dispose();
  });

  testWidgets('an expired session is reported once and never retried', (
    tester,
  ) async {
    final h = await _Harness.create(tester);
    h.openError = const ApiException(
      ApiErrorKind.sessionExpired,
      statusCode: 401,
    );
    h.controller.ensureRunning();
    await _flush(tester);

    await _wait(tester, const Duration(minutes: 1));

    expect(h.expirations, 1);
    expect(h.opens, 1);
    h.dispose();
  });

  testWidgets('a corrupt frame is skipped and the stream goes on', (
    tester,
  ) async {
    final h = await started(tester);
    h.corrupt = true;
    h.camera.send(1);
    await _flush(tester);
    expect(h.controller.isLive, isFalse);

    h.corrupt = false;
    h.camera.send(2);
    await _flush(tester);

    expect(h.controller.isLive, isTrue);
    h.dispose();
  });

  testWidgets('only corrupt frames still hit the deadline', (tester) async {
    final h = await started(tester);
    h.corrupt = true;

    for (var second = 0; second < 7; second++) {
      h.camera.send(second);
      await _wait(tester, const Duration(seconds: 1));
    }

    expect(h.camera.closed, isTrue);
    h.dispose();
  });

  testWidgets('stop aborts the request and cancels the retry', (tester) async {
    final h = await started(tester);
    h.camera.send(1);
    await _flush(tester);

    h.controller.stop();
    await _flush(tester);

    expect(h.camera.closed, isTrue);
    expect(h.camera.aborted, isTrue);
    expect(h.camera.frames.hasListener, isFalse);
    expect(h.controller.isLive, isFalse);
    expect(h.controller.image.value, isNull);
    await _wait(tester, const Duration(minutes: 1));
    expect(h.opens, 1);

    h.controller.ensureRunning();
    await _flush(tester);
    expect(h.opens, 2);
    h.dispose();
  });

  testWidgets('stop can keep the last picture until it gets replaced', (
    tester,
  ) async {
    final h = await started(tester);
    h.camera.send(1);
    await _flush(tester);
    final frozen = h.images.single;

    h.controller.stop(keepFrame: true);
    await _flush(tester);

    expect(h.controller.isLive, isFalse);
    expect(h.controller.image.value, same(frozen));
    expect(frozen.debugDisposed, isFalse);

    h.controller.discardFrame();
    await _flush(tester);
    expect(h.controller.image.value, isNull);
    expect(frozen.debugDisposed, isTrue);
    h.dispose();
  });

  testWidgets('a stream that opens after stop gets closed', (tester) async {
    final h = await _Harness.create(tester);
    h.openGate = Completer<void>();
    h.controller.ensureRunning();
    h.controller.stop();

    h.openGate!.complete();
    await _flush(tester);

    expect(h.camera.closed, isTrue);
    expect(h.camera.aborted, isTrue);
    expect(h.camera.frames.hasListener, isFalse);
    h.dispose();
  });

  testWidgets('a decode that finishes after stop gets disposed', (
    tester,
  ) async {
    final h = await _Harness.create(tester);
    h.holdDecodes = true;
    h.controller.ensureRunning();
    await _flush(tester);
    h.camera.send(1);
    await _flush(tester);

    h.controller.stop();
    h.finishDecode();
    await _flush(tester);

    expect(h.images.single.debugDisposed, isTrue);
    expect(h.controller.image.value, isNull);
    h.dispose();
  });

  testWidgets('dispose releases everything and ignores later calls', (
    tester,
  ) async {
    final h = await started(tester);
    h.camera.send(1);
    await _flush(tester);

    h.controller.dispose();
    h.controller.ensureRunning();
    await _flush(tester);

    expect(h.camera.closed, isTrue);
    expect(h.opens, 1);
    expect(h.images.single.debugDisposed, isTrue);
    h.base.dispose();
  });
}
