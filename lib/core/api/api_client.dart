import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../storage/secure_storage.dart';
import 'api_config.dart';
import 'api_exception.dart';

/// A live response body. [close] aborts the request and frees the connection.
class ApiStream {
  const ApiStream({
    required this.headers,
    required this.bytes,
    required this.close,
  });

  final Map<String, String> headers;
  final Stream<List<int>> bytes;
  final void Function() close;
}

/// Minimal JSON client for the Cloud API: attaches the bearer token to
/// every authenticated request and normalizes failures into [ApiException].
class ApiClient {
  ApiClient({http.Client? httpClient, SecureStorage? storage})
    : _http = httpClient ?? http.Client(),
      _storage = storage ?? SecureStorage();

  final http.Client _http;
  final SecureStorage _storage;

  Uri _uri(String path, [Map<String, String>? query]) {
    final normalized = path.startsWith('/') ? path.substring(1) : path;
    return Uri.parse('${ApiConfig.baseUrl}/$normalized').replace(
      queryParameters: query != null && query.isNotEmpty ? query : null,
    );
  }

  Future<Map<String, String>> _headers({bool authenticated = true}) async {
    final headers = {'Content-Type': 'application/json'};
    if (authenticated) {
      final token = await _storage.readToken();
      if (token != null) headers['Authorization'] = 'Bearer $token';
    }
    return headers;
  }

  Future<dynamic> _send(Future<http.Response> Function() request) async {
    late http.Response response;
    try {
      response = await request();
    } on SocketException {
      throw const ApiException(ApiErrorKind.network);
    } on http.ClientException {
      throw const ApiException(ApiErrorKind.network);
    }

    if (response.statusCode == 204) return null;

    if (response.statusCode >= 200 && response.statusCode < 300) {
      if (response.body.isEmpty) return null;
      return jsonDecode(response.body);
    }

    throw _failure(response.statusCode, () => response.body);
  }

  /// The exception for a non-2xx status, shared by every authenticated call.
  ApiException _failure(int status, String Function() body) {
    if (status == 401) {
      return const ApiException(ApiErrorKind.sessionExpired, statusCode: 401);
    }
    return ApiException(_classifyFailure(status, body), statusCode: status);
  }

  /// Maps a non-2xx, non-401 response to an [ApiErrorKind]. The body is read
  /// only to classify it; its text is discarded and never stored on the
  /// exception, so server wording cannot reach the UI.
  ApiErrorKind _classifyFailure(int status, String Function() body) {
    if (status == 502 || status == 503 || status == 504) {
      return ApiErrorKind.edgeUnreachable;
    }
    if (status == 400 &&
        _errorText(body()).toLowerCase().contains('edgeurl not configured')) {
      return ApiErrorKind.edgeNotConfigured;
    }
    return ApiErrorKind.generic;
  }

  /// Extracts the server's error text from `{"error": "..."}` or the Nest
  /// `{"message": "..."}` / `{"message": ["..."]}` shapes. Returns an empty
  /// string for empty, non-JSON or unexpectedly shaped bodies.
  String _errorText(String body) {
    if (body.isEmpty) return '';
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) return '';
      final error = decoded['error'];
      if (error is String) return error;
      final message = decoded['message'];
      if (message is String) return message;
      if (message is List && message.isNotEmpty && message.first is String) {
        return message.first as String;
      }
    } on FormatException {
      return '';
    }
    return '';
  }

  Future<Map<String, dynamic>> login(String email, String password) async {
    late http.Response response;
    try {
      response = await _http.post(
        _uri('auth/login'),
        headers: await _headers(authenticated: false),
        body: jsonEncode({'email': email, 'password': password}),
      );
    } on SocketException {
      throw const ApiException(ApiErrorKind.network);
    } on http.ClientException {
      throw const ApiException(ApiErrorKind.network);
    }

    if (response.statusCode == 200) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    if (response.statusCode == 401) {
      throw const ApiException(
        ApiErrorKind.invalidCredentials,
        statusCode: 401,
      );
    }
    throw ApiException(ApiErrorKind.generic, statusCode: response.statusCode);
  }

  Future<List<dynamic>> getList(
    String path, [
    Map<String, String>? query,
  ]) async {
    final result = await _send(
      () async => _http.get(_uri(path, query), headers: await _headers()),
    );
    return (result as List<dynamic>?) ?? const [];
  }

  Future<Map<String, dynamic>> getOne(
    String path, [
    Map<String, String>? query,
  ]) async {
    final result = await _send(
      () async => _http.get(_uri(path, query), headers: await _headers()),
    );
    return result as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> postOne(
    String path,
    Map<String, dynamic> body,
  ) async {
    final result = await _send(
      () async => _http.post(
        _uri(path),
        headers: await _headers(),
        body: jsonEncode(body),
      ),
    );
    return (result as Map<String, dynamic>?) ?? const {};
  }

  /// Opens an authenticated streaming GET. The response must have a content
  /// type starting with [contentType]. Completing [abortTrigger] aborts the
  /// request at any point.
  Future<ApiStream> openStream(
    String path, {
    required String contentType,
    Future<void>? abortTrigger,
  }) async {
    final closed = Completer<void>();
    late http.StreamedResponse response;
    try {
      final request = http.AbortableRequest(
        'GET',
        _uri(path),
        abortTrigger: abortTrigger == null
            ? closed.future
            : Future.any([abortTrigger, closed.future]),
      );
      // The bearer token never follows a redirect, and compression would
      // hold frames back while a proxy buffers them.
      request.followRedirects = false;
      request.headers.addAll(
        await _headers()
          ..remove('Content-Type'),
      );
      request.headers['Accept-Encoding'] = 'identity';
      response = await _http.send(request);
    } on SocketException {
      throw const ApiException(ApiErrorKind.network);
    } on http.ClientException {
      throw const ApiException(ApiErrorKind.network);
    }

    final status = response.statusCode;
    if (status < 200 || status >= 300) {
      final body = await _readErrorBody(response.stream);
      throw _failure(status, () => body);
    }
    final type = response.headers['content-type']?.toLowerCase() ?? '';
    if (!type.startsWith(contentType)) {
      // Listen, then cancel: that is what closes the connection.
      unawaited(response.stream.listen(null, onError: (_) {}).cancel());
      throw ApiException(ApiErrorKind.generic, statusCode: status);
    }
    return _relay(response, closed);
  }

  static const _maxErrorBytes = 8 * 1024;

  /// Reads at most [_maxErrorBytes] of an error response.
  Future<String> _readErrorBody(Stream<List<int>> body) async {
    final bytes = <int>[];
    try {
      await for (final chunk in body) {
        bytes.addAll(chunk);
        if (bytes.length >= _maxErrorBytes) break;
      }
    } on SocketException {
      // The status code still classifies the failure.
    } on http.ClientException {
      // Same as above, including an aborted request.
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  /// Subscribes at once, so [ApiStream.close] frees the connection even when
  /// the caller never listens. package:http 1.6.0 keeps it open if a request
  /// is aborted before anyone reads the body.
  ApiStream _relay(http.StreamedResponse response, Completer<void> closed) {
    final relay = StreamController<List<int>>(sync: true);
    final source = response.stream.listen(
      relay.add,
      onError: relay.addError,
      onDone: relay.close,
    )..pause();
    relay
      ..onListen = source.resume
      ..onPause = source.pause
      ..onResume = source.resume
      ..onCancel = source.cancel;
    return ApiStream(
      headers: response.headers,
      bytes: relay.stream,
      close: () {
        unawaited(source.cancel());
        if (!closed.isCompleted) closed.complete();
      },
    );
  }

  Future<Map<String, dynamic>> uploadImages(
    String path, {
    required String name,
    required List<List<int>> images,
  }) async {
    final result = await _send(() async {
      final request = http.MultipartRequest('POST', _uri(path));
      final headers = await _headers()
        ..remove('Content-Type');
      request.headers.addAll(headers);
      request.followRedirects = false;
      request.fields['name'] = name;
      for (var i = 0; i < images.length; i++) {
        request.files.add(
          http.MultipartFile.fromBytes(
            'images',
            images[i],
            filename: 'sample-${i + 1}.jpg',
          ),
        );
      }
      return http.Response.fromStream(await _http.send(request));
    });
    return result as Map<String, dynamic>;
  }
}
