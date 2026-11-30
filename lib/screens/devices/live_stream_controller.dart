import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../../core/api/api_exception.dart';
import '../../core/api/device_control_repository.dart';

typedef CameraStreamOpener =
    Future<CameraStream> Function(Future<void> abortTrigger);
typedef FrameDecoder = Future<ui.Image> Function(Uint8List bytes);

Future<ui.Image> decodeCameraFrame(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  try {
    return (await codec.getNextFrame()).image;
  } finally {
    codec.dispose();
  }
}

class _Session {
  final abort = Completer<void>();
  Timer? deadline;
  CameraStream? stream;
  StreamSubscription<Uint8List>? frames;

  /// The newest frame that still waits for the decoder.
  Uint8List? pending;
  bool delivered = false;
}

/// Owns the live video session of one camera: it connects, keeps only the
/// newest frame, notices stalls, retries, and disposes every image it replaces.
///
/// Frames reach the UI through [image], so only the video repaints per frame.
/// [onStateChanged] fires when the stream turns live or gives up on its own,
/// never because the owner called [stop].
class LiveStreamController {
  LiveStreamController({
    required this.open,
    required this.onStateChanged,
    required this.onSessionExpired,
    this.decode = decodeCameraFrame,
  });

  static const firstFrameTimeout = Duration(seconds: 7);
  static const stallTimeout = Duration(seconds: 5);

  /// The Cloud ends every session after a few minutes, so a stream that did
  /// deliver comes back quickly. One that never delivered (busy or offline)
  /// waits longer.
  static const retryAfterDelivery = Duration(seconds: 2);
  static const retryAfterFailure = Duration(seconds: 15);

  final CameraStreamOpener open;
  final VoidCallback onStateChanged;
  final VoidCallback onSessionExpired;
  final FrameDecoder decode;

  final ValueNotifier<ui.Image?> _image = ValueNotifier(null);
  _Session? _session;
  Timer? _retry;
  bool _decoding = false;
  bool _live = false;
  bool _disposed = false;
  int _quarterTurns = 0;

  /// The picture on screen: the latest live frame, or the one kept by [stop].
  ValueListenable<ui.Image?> get image => _image;

  /// Whether the current session is showing frames.
  bool get isLive => _live;

  /// Clockwise quarter turns for [image].
  int get quarterTurns => _quarterTurns;

  /// Connects unless a session or a scheduled retry already exists.
  void ensureRunning() {
    if (_disposed || _session != null || (_retry?.isActive ?? false)) return;
    final session = _session = _Session();
    session.deadline = Timer(firstFrameTimeout, () => _fail(session));
    _connect(session);
  }

  /// Aborts the request and cancels every timer. [keepFrame] leaves the last
  /// picture on screen, for a paused video.
  void stop({bool keepFrame = false}) {
    _retry?.cancel();
    _retry = null;
    _closeSession();
    _live = false;
    if (!keepFrame) _replaceImage(null);
  }

  /// Drops a kept picture once something newer replaces it.
  void discardFrame() {
    if (!_live) _replaceImage(null);
  }

  void dispose() {
    if (_disposed) return;
    stop();
    _disposed = true;
    _image.dispose();
  }

  Future<void> _connect(_Session session) async {
    try {
      final stream = await open(session.abort.future);
      if (!identical(_session, session)) {
        stream.close();
        return;
      }
      session.stream = stream;
      session.frames = stream.frames.listen(
        (bytes) {
          session.pending = bytes;
          // Frames parsed from one chunk arrive back to back: decide which
          // one to decode after the last of them.
          scheduleMicrotask(_decodePending);
        },
        onError: (Object _) => _fail(session),
        onDone: () => _fail(session),
        cancelOnError: true,
      );
    } on ApiException catch (error) {
      if (!identical(_session, session)) return;
      if (error.isAuthError) {
        stop();
        onSessionExpired();
      } else {
        _fail(session);
      }
    } on Exception {
      _fail(session);
    }
  }

  /// At most one decode runs at a time. Frames that arrive meanwhile overwrite
  /// each other, so a slow phone drops frames instead of falling behind.
  Future<void> _decodePending() async {
    if (_decoding) return;
    _decoding = true;
    try {
      while (true) {
        final session = _session;
        final bytes = session?.pending;
        if (session == null || bytes == null) break;
        session.pending = null;
        final ui.Image decoded;
        try {
          decoded = await decode(bytes);
        } catch (_) {
          // A corrupt frame is skipped; the deadline catches a broken stream.
          continue;
        }
        if (identical(_session, session)) {
          _show(session, decoded);
        } else {
          decoded.dispose();
        }
      }
    } finally {
      _decoding = false;
    }
  }

  void _show(_Session session, ui.Image decoded) {
    session.delivered = true;
    session.deadline?.cancel();
    session.deadline = Timer(stallTimeout, () => _fail(session));
    _quarterTurns = session.stream!.quarterTurns;
    _replaceImage(decoded);
    if (!_live) {
      _live = true;
      onStateChanged();
    }
  }

  void _fail(_Session session) {
    if (!identical(_session, session)) return;
    final delay = session.delivered ? retryAfterDelivery : retryAfterFailure;
    stop();
    _retry = Timer(delay, ensureRunning);
    onStateChanged();
  }

  void _closeSession() {
    final session = _session;
    if (session == null) return;
    _session = null;
    session.deadline?.cancel();
    session.pending = null;
    session.frames?.cancel();
    session.stream?.close();
    session.abort.complete();
  }

  void _replaceImage(ui.Image? next) {
    final previous = _image.value;
    if (identical(previous, next)) return;
    _image.value = next;
    if (previous == null) return;
    // The widget tree may still draw the old picture until the next frame.
    WidgetsBinding.instance
      ..addPostFrameCallback((_) => previous.dispose())
      ..ensureVisualUpdate();
  }
}
