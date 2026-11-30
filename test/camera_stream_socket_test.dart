import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/io_client.dart';
import 'package:securiot_mobile/core/api/api_client.dart';
import 'package:securiot_mobile/core/api/api_exception.dart';
import 'package:securiot_mobile/core/api/device_control_repository.dart';
import 'package:securiot_mobile/core/storage/secure_storage.dart';

// Plain tests on purpose: no widget binding, so the real dart:io client and
// real sockets run. The stream allows one viewer at a time, so every way of
// leaving it must free the connection on the server side.

class _FakeStorage implements SecureStorage {
  @override
  Future<String?> readToken() async => 'test-token';

  @override
  Future<void> saveToken(String token) async {}

  @override
  Future<void> clearToken() async {}

  @override
  Future<void> saveLanguage(String languageCode) async {}

  @override
  Future<String?> readLanguage() async => null;
}

const _frame = [0xFF, 0xD8, 1, 2, 3, 0xFF, 0xD9];

const _liveHead =
    'HTTP/1.1 200 OK\r\n'
    'Content-Type: multipart/x-mixed-replace;boundary=securiot-frame\r\n'
    'X-Camera-Rotation: 90\r\n'
    'Connection: close\r\n'
    '\r\n';

/// A raw TCP server standing in for the Cloud. [disconnected] completes when
/// the app closes its side of the connection.
class _Server {
  _Server._(this._socket);

  final ServerSocket _socket;
  final request = Completer<String>();
  final disconnected = Completer<void>();
  Timer? _writer;

  static Future<_Server> start({String? head, bool sendFrames = true}) async {
    final server = _Server._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    server._socket.listen((client) {
      final received = BytesBuilder();
      void gone() {
        server._writer?.cancel();
        if (!server.disconnected.isCompleted) server.disconnected.complete();
        client.destroy();
      }

      client.done.catchError((_) {});
      client.listen(
        (data) {
          received.add(data);
          final text = latin1.decode(received.toBytes());
          if (server.request.isCompleted || !text.contains('\r\n\r\n')) return;
          server.request.complete(text);
          if (head == null) return;
          client.add(latin1.encode(head));
          if (!sendFrames) return;
          server._writer = Timer.periodic(const Duration(milliseconds: 10), (
            _,
          ) {
            client.add(
              latin1.encode(
                '--securiot-frame\r\nContent-Length: ${_frame.length}\r\n\r\n',
              ),
            );
            client.add(_frame);
            client.add(latin1.encode('\r\n'));
          });
        },
        onDone: gone,
        onError: (_) => gone(),
      );
    });
    return server;
  }

  /// The app talks to this server as its HTTP proxy, whatever the base URL.
  DeviceControlRepository repository() => DeviceControlRepository(
    apiClient: ApiClient(
      httpClient: IOClient(
        HttpClient()..findProxy = (_) => 'PROXY 127.0.0.1:${_socket.port}',
      ),
      storage: _FakeStorage(),
    ),
  );

  Future<void> stop() async {
    _writer?.cancel();
    await _socket.close();
  }
}

const _patience = Duration(seconds: 5);

void main() {
  late _Server server;
  tearDown(() => server.stop());

  test('frames arrive and close() disconnects from the server', () async {
    server = await _Server.start(head: _liveHead);
    final stream = await server.repository().openCameraStream('camera');
    final first = Completer<Uint8List>();
    stream.frames.listen((frame) {
      if (!first.isCompleted) first.complete(frame);
    }, onError: (_) {});

    expect(await first.future.timeout(_patience), _frame);
    expect(stream.quarterTurns, 3);
    final request = await server.request.future;
    expect(request, contains('/api/v1/devices/camera/stream'));
    expect(request.toLowerCase(), contains('authorization: bearer test-token'));

    stream.close();

    await server.disconnected.future.timeout(_patience);
  });

  test('close() disconnects even when nobody listened to the frames', () async {
    server = await _Server.start(head: _liveHead);
    final stream = await server.repository().openCameraStream('camera');

    stream.close();

    await server.disconnected.future.timeout(_patience);
  });

  test('cancelling the frame subscription disconnects', () async {
    server = await _Server.start(head: _liveHead);
    final stream = await server.repository().openCameraStream('camera');
    final subscription = stream.frames.listen((_) {});

    await subscription.cancel();

    await server.disconnected.future.timeout(_patience);
  });

  test('the abort trigger disconnects while the server stays silent', () async {
    server = await _Server.start();
    final abort = Completer<void>();
    final opening = server.repository().openCameraStream(
      'camera',
      abortTrigger: abort.future,
    );
    final failure = expectLater(opening, throwsA(isA<ApiException>()));
    await server.request.future.timeout(_patience);

    abort.complete();

    await failure.timeout(_patience);
    await server.disconnected.future.timeout(_patience);
  });

  test('the abort trigger ends a stream that is already playing', () async {
    server = await _Server.start(head: _liveHead);
    final abort = Completer<void>();
    final stream = await server.repository().openCameraStream(
      'camera',
      abortTrigger: abort.future,
    );
    final ended = Completer<void>();
    stream.frames.listen(
      (_) {},
      onError: (_) {},
      onDone: () => ended.complete(),
    );

    abort.complete();

    await ended.future.timeout(_patience);
    await server.disconnected.future.timeout(_patience);
  });

  test('a rejected content type disconnects from an endless body', () async {
    server = await _Server.start(
      head:
          'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n'
          'Connection: close\r\n\r\n',
    );

    await expectLater(
      server.repository().openCameraStream('camera'),
      throwsA(isA<ApiException>()),
    );

    await server.disconnected.future.timeout(_patience);
  });
}
