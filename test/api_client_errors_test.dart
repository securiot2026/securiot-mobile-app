import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:securiot_mobile/core/api/api_client.dart';
import 'package:securiot_mobile/core/api/api_exception.dart';
import 'package:securiot_mobile/core/api/device_control_repository.dart';
import 'package:securiot_mobile/core/i18n/app_localizations.dart';
import 'package:securiot_mobile/core/i18n/error_localizer.dart';
import 'package:securiot_mobile/core/storage/secure_storage.dart';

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

ApiClient _clientAnswering(int status, String body) {
  return ApiClient(
    httpClient: MockClient((request) async => http.Response(body, status)),
    storage: _FakeStorage(),
  );
}

Future<ApiException> _thrownBy(ApiClient client) async {
  try {
    await client.getOne('devices/abc/frame');
  } on ApiException catch (e) {
    return e;
  }
  fail('Expected an ApiException');
}

/// A repository whose stream request is answered by [answer].
DeviceControlRepository _streamingRepository(
  Future<http.StreamedResponse> Function(http.BaseRequest request) answer,
) {
  return DeviceControlRepository(
    apiClient: ApiClient(
      httpClient: MockClient.streaming((request, _) => answer(request)),
      storage: _FakeStorage(),
    ),
  );
}

const _liveHeaders = {
  // Production sends no space after the semicolon.
  'content-type': 'multipart/x-mixed-replace;boundary=securiot-frame',
  'x-camera-rotation': '90',
};

List<int> _streamPart(List<int> frame) => [
  ...latin1.encode(
    '--securiot-frame\r\nContent-Type: image/jpeg\r\n'
    'Content-Length: ${frame.length}\r\n\r\n',
  ),
  ...frame,
  ...latin1.encode('\r\n'),
];

Future<ApiException> _streamFailure(
  Future<http.StreamedResponse> Function(http.BaseRequest request) answer,
) async {
  try {
    await _streamingRepository(answer).openCameraStream('camera');
  } on ApiException catch (e) {
    return e;
  }
  fail('Expected an ApiException');
}

void main() {
  group('camera stream request', () {
    test('is an authenticated abortable GET on the device stream route', () async {
      late http.BaseRequest sent;
      final repository = _streamingRepository((request) async {
        sent = request;
        return http.StreamedResponse(
          const Stream.empty(),
          200,
          headers: _liveHeaders,
        );
      });

      final stream = await repository.openCameraStream('camera');
      stream.close();

      expect(sent.method, 'GET');
      expect(sent.url.path, endsWith('/devices/camera/stream'));
      expect(sent.headers['authorization'], 'Bearer test-token');
      expect(
        sent.headers.keys.map((key) => key.toLowerCase()),
        isNot(contains('content-type')),
      );
      expect(sent, isA<http.AbortableRequest>());
      // The bearer token must never follow a redirect to another host.
      expect(sent.followRedirects, isFalse);
    });

    test('parses frames and reads the rotation', () async {
      final repository = _streamingRepository(
        (_) async => http.StreamedResponse(
          Stream.fromIterable([
            _streamPart([0xFF, 0xD8, 1, 0xFF, 0xD9]),
            _streamPart([0xFF, 0xD8, 2, 0xFF, 0xD9]),
          ]),
          200,
          headers: _liveHeaders,
        ),
      );

      final stream = await repository.openCameraStream('camera');
      final frames = await stream.frames.toList();
      stream.close();

      expect(stream.quarterTurns, 3);
      expect(frames, [
        Uint8List.fromList([0xFF, 0xD8, 1, 0xFF, 0xD9]),
        Uint8List.fromList([0xFF, 0xD8, 2, 0xFF, 0xD9]),
      ]);
    });

    final rotations = <String?, int>{
      '0': 0,
      '90': 3,
      '180': 2,
      '270': 1,
      ' 90 ': 3,
      null: 0,
      '': 0,
      '45': 0,
      '-90': 0,
      '450': 0,
      '90.0': 0,
      'left': 0,
    };
    for (final entry in rotations.entries) {
      test('rotation header "${entry.key}" maps to ${entry.value} quarter turns', () async {
        final repository = _streamingRepository(
          (_) async => http.StreamedResponse(
            const Stream.empty(),
            200,
            headers: {
              'content-type': 'multipart/x-mixed-replace; boundary=securiot-frame',
              if (entry.key != null) 'x-camera-rotation': entry.key!,
            },
          ),
        );

        final stream = await repository.openCameraStream('camera');
        stream.close();

        expect(stream.quarterTurns, entry.value);
      });
    }

    test('401 maps to session expired', () async {
      final e = await _streamFailure(
        (_) async => http.StreamedResponse(const Stream.empty(), 401),
      );

      expect(e.kind, ApiErrorKind.sessionExpired);
      expect(e.isAuthError, isTrue);
    });

    test('a busy stream (503) maps to edgeUnreachable with its status', () async {
      final e = await _streamFailure(
        (_) async => http.StreamedResponse(const Stream.empty(), 503),
      );

      expect(e.kind, ApiErrorKind.edgeUnreachable);
      expect(e.statusCode, 503);
    });

    test('shares the failure classification of the JSON calls', () async {
      final e = await _streamFailure(
        (_) async => http.StreamedResponse(
          Stream.value(
            utf8.encode(jsonEncode({'error': 'edgeUrl not configured'})),
          ),
          400,
        ),
      );

      expect(e.kind, ApiErrorKind.edgeNotConfigured);
      expect(e.statusCode, 400);
    });

    test('stops reading an oversized error body', () async {
      var chunks = 0;
      Stream<List<int>> endless() async* {
        while (true) {
          chunks++;
          yield List.filled(1024, 0x61);
        }
      }

      final e = await _streamFailure(
        (_) async => http.StreamedResponse(endless(), 500),
      );

      expect(e.kind, ApiErrorKind.generic);
      expect(chunks, lessThan(32));
    });

    for (final contentType in [null, 'text/html', 'image/jpeg', 'multipart/form-data']) {
      test('a 200 with content type $contentType is rejected and released', () async {
        var cancelled = false;
        final body = StreamController<List<int>>(
          onCancel: () => cancelled = true,
        );

        final e = await _streamFailure(
          (_) async => http.StreamedResponse(
            body.stream,
            200,
            headers: {if (contentType != null) 'content-type': contentType},
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(e.kind, ApiErrorKind.generic);
        expect(e.statusCode, 200);
        expect(cancelled, isTrue);
      });
    }

    test('socket and client failures map to network', () async {
      for (final failure in <Exception>[
        const SocketException('offline'),
        http.ClientException('reset'),
        http.RequestAbortedException(),
      ]) {
        final e = await _streamFailure((_) async => throw failure);
        expect(e.kind, ApiErrorKind.network, reason: '$failure');
      }
    });

    test('close releases a body that nobody listened to and aborts', () async {
      var cancelled = false;
      var aborted = false;
      final body = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      final repository = _streamingRepository((request) async {
        (request as http.AbortableRequest).abortTrigger!.then(
          (_) => aborted = true,
        );
        return http.StreamedResponse(body.stream, 200, headers: _liveHeaders);
      });

      final stream = await repository.openCameraStream('camera');
      stream.close();
      await Future<void>.delayed(Duration.zero);

      expect(cancelled, isTrue);
      expect(aborted, isTrue);
    });

    test('the caller abort trigger reaches the request', () async {
      final abort = Completer<void>();
      var aborted = false;
      final repository = _streamingRepository((request) async {
        (request as http.AbortableRequest).abortTrigger!.then(
          (_) => aborted = true,
        );
        return http.StreamedResponse(
          const Stream.empty(),
          200,
          headers: _liveHeaders,
        );
      });

      await repository.openCameraStream('camera', abortTrigger: abort.future);
      expect(aborted, isFalse);
      abort.complete();
      await Future<void>.delayed(Duration.zero);

      expect(aborted, isTrue);
    });
  });

  test('face enrollment uploads thirty images with the current bearer token', () async {
    final client = ApiClient(
      httpClient: MockClient((request) async {
        expect(request.method, 'POST');
        expect(request.url.path, endsWith('/devices/camera/faces'));
        expect(request.headers['authorization'], 'Bearer test-token');
        expect(request.headers['content-type'], startsWith('multipart/form-data;'));
        expect(request.body, contains('Synthetic Test'));
        expect(RegExp(r'name="images"').allMatches(request.body), hasLength(30));
        return http.Response('{"accepted_images":27}', 201);
      }),
      storage: _FakeStorage(),
    );
    final result = await client.uploadImages(
      'devices/camera/faces',
      name: 'Synthetic Test',
      images: List.generate(30, (index) => [index]),
    );
    expect(result['accepted_images'], 27);
  });

  group('ApiClient error mapping', () {
    test('400 with "edgeUrl not configured" maps to edgeNotConfigured', () async {
      final e = await _thrownBy(
        _clientAnswering(400, jsonEncode({'error': 'edgeUrl not configured for this device'})),
      );
      expect(e.kind, ApiErrorKind.edgeNotConfigured);
      expect(e.statusCode, 400);
    });

    test('400 detection is case-insensitive and accepts the Nest message shape', () async {
      final e = await _thrownBy(
        _clientAnswering(400, jsonEncode({'statusCode': 400, 'message': 'EDGEURL NOT CONFIGURED'})),
      );
      expect(e.kind, ApiErrorKind.edgeNotConfigured);
    });

    test('400 detection reads the first element of a message list', () async {
      final e = await _thrownBy(
        _clientAnswering(
          400,
          jsonEncode({
            'statusCode': 400,
            'message': ['edgeUrl not configured for this device', 'other'],
          }),
        ),
      );
      expect(e.kind, ApiErrorKind.edgeNotConfigured);
    });

    test('502 with the error body shape maps to edgeUnreachable', () async {
      final e = await _thrownBy(
        _clientAnswering(502, jsonEncode({'error': 'Edge API rejected the admin credential'})),
      );
      expect(e.kind, ApiErrorKind.edgeUnreachable);
      expect(e.statusCode, 502);
    });

    test('502 with the Nest message shape maps to edgeUnreachable', () async {
      final e = await _thrownBy(
        _clientAnswering(
          502,
          jsonEncode({'statusCode': 502, 'message': 'Could not reach the device Edge API'}),
        ),
      );
      expect(e.kind, ApiErrorKind.edgeUnreachable);
      expect(e.statusCode, 502);
    });

    test('502 with an unparseable body still maps to edgeUnreachable', () async {
      final e = await _thrownBy(_clientAnswering(502, '<html>Bad gateway</html>'));
      expect(e.kind, ApiErrorKind.edgeUnreachable);
      expect(e.statusCode, 502);
    });

    test('503 and 504 map to edgeUnreachable', () async {
      for (final status in [503, 504]) {
        final e = await _thrownBy(_clientAnswering(status, ''));
        expect(e.kind, ApiErrorKind.edgeUnreachable, reason: 'status $status');
        expect(e.statusCode, status);
      }
    });

    test('400 with any other text stays generic with its status code', () async {
      final e = await _thrownBy(
        _clientAnswering(400, jsonEncode({'error': 'actuator must be one of light, buzzer'})),
      );
      expect(e.kind, ApiErrorKind.generic);
      expect(e.statusCode, 400);
    });

    test('400 with an empty or non-JSON body never throws a parsing error', () async {
      for (final body in ['', 'not json at all', '[1, 2', 'null', '"edgeUrl not configured"']) {
        final e = await _thrownBy(_clientAnswering(400, body));
        expect(e.kind, ApiErrorKind.generic, reason: 'body "$body"');
        expect(e.statusCode, 400);
      }
    });

    test('404 keeps kind generic and statusCode 404', () async {
      final e = await _thrownBy(_clientAnswering(404, jsonEncode({'error': 'no frame'})));
      expect(e.kind, ApiErrorKind.generic);
      expect(e.statusCode, 404);
    });

    test('500 stays generic with its status code', () async {
      final e = await _thrownBy(_clientAnswering(500, jsonEncode({'error': 'boom'})));
      expect(e.kind, ApiErrorKind.generic);
      expect(e.statusCode, 500);
    });

    test('401 still maps to sessionExpired', () async {
      final e = await _thrownBy(_clientAnswering(401, jsonEncode({'error': 'Unauthorized'})));
      expect(e.kind, ApiErrorKind.sessionExpired);
      expect(e.isAuthError, isTrue);
    });

    test('successful JSON and 204 responses behave as before', () async {
      final ok = await _clientAnswering(200, jsonEncode({'a': 1})).getOne('x');
      expect(ok, {'a': 1});

      final client = ApiClient(
        httpClient: MockClient((request) async => http.Response('', 204)),
        storage: _FakeStorage(),
      );
      expect(await client.postOne('x', {}), isEmpty);
    });

    test('the thrown exception never carries response-body text', () async {
      const secret = 'EDGE_ADMIN_KEY=sk-super-secret-hint';
      final cases = <int, String>{
        400: jsonEncode({'error': 'edgeUrl not configured: $secret'}),
        502: jsonEncode({'error': 'Edge API rejected the admin credential $secret'}),
        500: jsonEncode({'error': secret}),
      };
      for (final entry in cases.entries) {
        final e = await _thrownBy(_clientAnswering(entry.key, entry.value));
        expect(e.toString(), isNot(contains(secret)));
        expect(e.toString(), isNot(contains('edgeUrl not configured')));
        expect(e.toString(), isNot(contains('admin credential')));
      }
    });
  });

  group('messageFor new kinds', () {
    test('edgeNotConfigured and edgeUnreachable are localized in en and es', () {
      final en = AppLocalizations(const Locale('en', 'US'));
      final es = AppLocalizations(const Locale('es', 'PE'));

      for (final kind in [ApiErrorKind.edgeNotConfigured, ApiErrorKind.edgeUnreachable]) {
        expect(en.messageFor(kind).trim(), isNotEmpty);
        expect(es.messageFor(kind).trim(), isNotEmpty);
        expect(en.messageFor(kind), isNot(es.messageFor(kind)));
      }
      expect(en.messageFor(ApiErrorKind.edgeNotConfigured), contains('Web App'));
    });

    test('new control error keys exist in both languages', () {
      final tables = AppLocalizations.debugStringTables;
      const keys = [
        'controlErrorEdgeNotConfigured',
        'controlErrorEdgeUnreachable',
        'controlErrorCommandFailed',
        'controlErrorCommandNotDelivered',
        'controlFeedNoFrameYet',
        'controlErrorDismiss',
      ];
      for (final lang in ['en', 'es']) {
        for (final key in keys) {
          expect(tables[lang]!.containsKey(key), isTrue, reason: '$lang missing $key');
        }
      }
    });
  });
}
