import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:securiot_mobile/core/api/api_exception.dart';
import 'package:securiot_mobile/core/api/device_control_repository.dart';
import 'package:securiot_mobile/core/i18n/app_localizations.dart';
import 'package:securiot_mobile/core/storage/secure_storage.dart';
import 'package:securiot_mobile/models/command_status.dart';
import 'package:securiot_mobile/providers/auth_provider.dart';
import 'package:securiot_mobile/providers/locale_provider.dart';
import 'package:securiot_mobile/screens/devices/device_control_screen.dart';

class _FakeStorage implements SecureStorage {
  @override
  Future<String?> readToken() async => null;

  @override
  Future<void> saveToken(String token) async {}

  @override
  Future<void> clearToken() async {}

  @override
  Future<void> saveLanguage(String languageCode) async {}

  @override
  Future<String?> readLanguage() async => null;
}

/// A 1x1 PNG, enough for the real image decoder.
const _pictureBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk'
    '+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

/// One opened camera stream.
class _FakeCamera {
  final frames = StreamController<Uint8List>();
  bool closed = false;
  bool aborted = false;

  void send() => frames.add(base64Decode(_pictureBase64));
}

/// Scriptable stand-in for the Cloud-backed repository. Each `*Errors` list
/// is consumed one entry per call (null means the call succeeds); when empty
/// the call succeeds.
class _FakeRepository extends DeviceControlRepository {
  _FakeRepository({
    this.frameError = const ApiException(ApiErrorKind.generic, statusCode: 404),
    this.occupancyError = const ApiException(ApiErrorKind.generic, statusCode: 500),
    List<ApiException?>? lightErrors,
    List<ApiException?>? buzzerErrors,
    List<ApiException?>? panTiltErrors,
    List<ApiException?>? doorErrors,
    List<CommandDeliveryStatus>? statuses,
    this.live = false,
    this.pictures = false,
    this.streamError =
        const ApiException(ApiErrorKind.edgeUnreachable, statusCode: 503),
  })  : lightErrors = lightErrors ?? [],
        doorErrors = doorErrors ?? [],
        buzzerErrors = buzzerErrors ?? [],
        panTiltErrors = panTiltErrors ?? [],
        statuses = statuses ?? [];

  final ApiException frameError;
  final ApiException occupancyError;

  /// Whether the camera stream opens. By default it fails like a busy one, so
  /// the screen stays on snapshots.
  final bool live;

  /// Whether snapshots succeed with a one face picture.
  final bool pictures;
  final ApiException streamError;

  final List<_FakeCamera> cameras = [];
  final List<(String, int)> enrollments = [];
  int streamOpens = 0;
  int frameCalls = 0;
  int occupancyCalls = 0;

  /// While set, snapshot calls wait for it.
  Completer<void>? frameGate;

  _FakeCamera get camera => cameras.last;
  final List<ApiException?> lightErrors;
  final List<ApiException?> buzzerErrors;
  final List<ApiException?> panTiltErrors;
  final List<ApiException?> doorErrors;

  /// The `open` flag of every sendDoor call, in order.
  final List<bool> doorCalls = [];
  final List<(double, double)> panTiltCalls = [];

  /// Statuses returned by successive getCommandStatus calls; the last one
  /// repeats once the list is exhausted.
  final List<CommandDeliveryStatus> statuses;

  int statusCalls = 0;

  Future<void> _maybeThrow(List<ApiException?> errors) async {
    if (errors.isEmpty) return;
    final next = errors.removeAt(0);
    if (next != null) throw next;
  }

  @override
  Future<void> sendLight(String deviceId, {required bool on}) => _maybeThrow(lightErrors);

  @override
  Future<void> sendBuzzer(String deviceId, {required bool on}) => _maybeThrow(buzzerErrors);

  @override
  Future<void> sendDoor(String deviceId, {required bool open}) {
    doorCalls.add(open);
    return _maybeThrow(doorErrors);
  }

  @override
  Future<void> sendPanTilt(String deviceId, {required double panDelta, required double tiltDelta}) {
    panTiltCalls.add((panDelta, tiltDelta));
    return _maybeThrow(panTiltErrors);
  }

  @override
  Future<CommandDeliveryStatus> getCommandStatus(String deviceId, String actuator) async {
    statusCalls++;
    if (statuses.isEmpty) return CommandDeliveryStatus.delivered;
    final index = statusCalls - 1 < statuses.length ? statusCalls - 1 : statuses.length - 1;
    return statuses[index];
  }

  @override
  Future<CameraStream> openCameraStream(
    String deviceId, {
    Future<void>? abortTrigger,
  }) async {
    streamOpens++;
    if (!live) throw streamError;
    final camera = _FakeCamera();
    cameras.add(camera);
    abortTrigger?.then((_) => camera.aborted = true);
    return CameraStream(
      frames: camera.frames.stream,
      close: () => camera.closed = true,
      quarterTurns: 3,
    );
  }

  @override
  Future<LatestFrame> getLatestFrame(String deviceId) async {
    final call = ++frameCalls;
    await frameGate?.future;
    if (!pictures) throw frameError;
    return LatestFrame(
      deviceId: deviceId,
      capturedAt: DateTime.now().toUtc().add(Duration(microseconds: call)),
      frameBase64: _pictureBase64,
      faces: const [
        FaceRecognition(
          bbox: [0, 0, 1, 1],
          detectionConfidence: 0.9,
          identity: 'Unknown',
          similarity: null,
          known: false,
        ),
      ],
    );
  }

  @override
  Future<int> enrollFace(
    String deviceId,
    String name,
    List<List<int>> images,
  ) async {
    enrollments.add((name, images.length));
    return images.length;
  }

  @override
  Future<Occupancy> getOccupancy(String deviceId) async {
    occupancyCalls++;
    throw occupancyError;
  }
}

const _edgeNotConfigured = ApiException(ApiErrorKind.edgeNotConfigured, statusCode: 400);
const _edgeUnreachable = ApiException(ApiErrorKind.edgeUnreachable, statusCode: 502);
const _network = ApiException(ApiErrorKind.network);
const _generic = ApiException(ApiErrorKind.generic, statusCode: 500);
const _sessionExpired = ApiException(ApiErrorKind.sessionExpired, statusCode: 401);

const _enNotConfigured =
    "This device has no Edge URL yet. Open the Web App, go to Devices, open this device's Face recognition page, save the Edge URL, and try again.";
const _enCommandFailed = 'The command was not sent. Try again.';
const _enNotDelivered =
    'The device did not pick up the command in time. Check that it is online, then try again.';

Future<void> _pumpScreen(
  WidgetTester tester,
  _FakeRepository repository, {
  Locale locale = const Locale('en', 'US'),
}) async {
  tester.view.physicalSize = const Size(800, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => AuthProvider(storage: _FakeStorage())),
        ChangeNotifierProvider(create: (_) => LocaleProvider()),
      ],
      child: MaterialApp(
        locale: locale,
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: DeviceControlScreen(deviceId: 'dev-1', deviceName: 'Gate cam', repository: repository),
      ),
    ),
  );
  // Let the first feed poll settle.
  await tester.pump();
  await tester.pump();
}

/// Disposes the screen and flushes the status poll's pending delay so no
/// timers stay pending at the end of the test.
Future<void> _disposeScreen(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 12));
}

Future<void> _tapSwitch(WidgetTester tester, int index) async {
  await tester.tap(find.byType(Switch).at(index));
  await tester.pump();
  await tester.pump();
}

bool _switchValue(WidgetTester tester, int index) =>
    tester.widget<Switch>(find.byType(Switch).at(index)).value;

Future<void> _elapse(WidgetTester tester, int seconds) async {
  for (var i = 0; i < seconds; i++) {
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
  }
}

/// Lets the real image decoder finish, then draws the result.
Future<void> _decodePictures(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump();
  }
}

/// Delivers one live frame and waits until the screen shows it.
Future<void> _sendFrame(WidgetTester tester, _FakeRepository repository) async {
  repository.camera.send();
  await tester.pump();
  await _decodePictures(tester);
}

Future<_FakeRepository> _pumpLive(
  WidgetTester tester, {
  Locale locale = const Locale('en', 'US'),
}) async {
  final repository = _FakeRepository(live: true, pictures: true);
  await _pumpScreen(tester, repository, locale: locale);
  await _sendFrame(tester, repository);
  return repository;
}

Future<void> _press(WidgetTester tester, String text) async {
  await tester.tap(find.text(text));
  await tester.pump();
  await tester.pump();
}

void _lifecycle(WidgetTester tester, List<AppLifecycleState> states) {
  for (final state in states) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
}

Future<void> _sendToBackground(WidgetTester tester) async {
  _lifecycle(tester, [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ]);
  await tester.pump();
}

Future<void> _bringToForeground(WidgetTester tester) async {
  _lifecycle(tester, [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]);
  await tester.pump();
  await tester.pump();
}

final _liveVideo = find.byType(RotatedBox);
final _snapshot = find.byType(FaceOverlay);

Finder _liveRegionAround(String text) => find.ancestor(
  of: find.text(text),
  matching: find.byWidgetPredicate(
    (w) => w is Semantics && w.properties.liveRegion == true,
  ),
);

void main() {
  group('live video', () {
    testWidgets('plays by default, turned upright, without snapshot polling', (
      tester,
    ) async {
      final repository = _FakeRepository(live: true, pictures: true);
      await _pumpScreen(tester, repository);
      expect(repository.streamOpens, 1);
      expect(repository.frameCalls, 1);

      await _sendFrame(tester, repository);

      expect(tester.widget<RotatedBox>(_liveVideo).quarterTurns, 3);
      expect(
        find.descendant(of: _liveVideo, matching: find.byType(RawImage)),
        findsOneWidget,
      );
      expect(_snapshot, findsNothing);
      expect(find.text('Live video'), findsOneWidget);

      final snapshots = repository.frameCalls;
      final occupancy = repository.occupancyCalls;
      for (var second = 0; second < 11; second++) {
        await _elapse(tester, 1);
        await _sendFrame(tester, repository);
      }

      expect(repository.frameCalls, snapshots);
      expect(repository.occupancyCalls, greaterThan(occupancy));
      expect(repository.streamOpens, 1);
      expect(find.textContaining('Updated'), findsNothing);
      await _disposeScreen(tester);
    });

    testWidgets('a busy stream shows snapshots and retries after 15 s', (
      tester,
    ) async {
      final repository = _FakeRepository(pictures: true);
      await _pumpScreen(tester, repository);
      await _decodePictures(tester);

      expect(_snapshot, findsOneWidget);
      expect(_liveVideo, findsNothing);
      expect(find.text('Showing still pictures'), findsOneWidget);
      expect(find.textContaining('Updated'), findsOneWidget);

      final snapshots = repository.frameCalls;
      await _elapse(tester, 14);
      expect(repository.streamOpens, 1);
      expect(repository.frameCalls, greaterThan(snapshots));
      await _elapse(tester, 2);
      expect(repository.streamOpens, 2);
      await _disposeScreen(tester);
    });

    testWidgets('a stall falls back to snapshots and retries after 2 s', (
      tester,
    ) async {
      final repository = await _pumpLive(tester);
      final first = repository.camera;
      final snapshots = repository.frameCalls;

      await _elapse(tester, 5);
      await _decodePictures(tester);

      expect(first.closed, isTrue);
      expect(first.aborted, isTrue);
      expect(repository.frameCalls, greaterThan(snapshots));
      expect(_snapshot, findsOneWidget);
      expect(_liveVideo, findsNothing);

      await _elapse(tester, 2);
      expect(repository.streamOpens, 2);
      await _sendFrame(tester, repository);
      expect(_liveVideo, findsOneWidget);
      expect(_snapshot, findsNothing);
      await _disposeScreen(tester);
    });

    testWidgets('a late snapshot never covers the live video', (tester) async {
      final repository = _FakeRepository(live: true, pictures: true)
        ..frameGate = Completer<void>();
      await _pumpScreen(tester, repository);
      await _sendFrame(tester, repository);

      repository.frameGate!.complete();
      await _decodePictures(tester);

      expect(_liveVideo, findsOneWidget);
      expect(_snapshot, findsNothing);
      await _disposeScreen(tester);
    });

    testWidgets('the background stops the feed and resume reconnects', (
      tester,
    ) async {
      final repository = await _pumpLive(tester);
      final first = repository.camera;

      await _sendToBackground(tester);

      expect(first.closed, isTrue);
      expect(first.aborted, isTrue);
      final snapshots = repository.frameCalls;
      await _elapse(tester, 30);
      expect(repository.frameCalls, snapshots);
      expect(repository.streamOpens, 1);

      await _bringToForeground(tester);
      expect(repository.streamOpens, 2);
      await _sendFrame(tester, repository);
      expect(_liveVideo, findsOneWidget);
      await _disposeScreen(tester);
    });

    testWidgets('an inactive app keeps playing', (tester) async {
      final repository = await _pumpLive(tester);

      _lifecycle(tester, [AppLifecycleState.inactive]);
      await tester.pump();

      expect(repository.camera.closed, isFalse);
      _lifecycle(tester, [AppLifecycleState.resumed]);
      await tester.pump();
      expect(repository.streamOpens, 1);
      await _disposeScreen(tester);
    });

    testWidgets('leaving the screen aborts the stream', (tester) async {
      final repository = await _pumpLive(tester);

      await _disposeScreen(tester);

      expect(repository.camera.closed, isTrue);
      expect(repository.camera.aborted, isTrue);
      expect(repository.camera.frames.hasListener, isFalse);
      expect(repository.streamOpens, 1);
    });

    testWidgets('pause freezes the picture and resume restarts it', (
      tester,
    ) async {
      final repository = await _pumpLive(tester);

      await _press(tester, 'Pause live video');

      expect(repository.camera.closed, isTrue);
      expect(repository.camera.aborted, isTrue);
      expect(_liveVideo, findsOneWidget);
      expect(find.text('Live video paused'), findsOneWidget);
      final snapshots = repository.frameCalls;
      await _elapse(tester, 30);
      expect(repository.frameCalls, snapshots);
      expect(repository.streamOpens, 1);
      expect(_liveVideo, findsOneWidget);

      await _press(tester, 'Resume live video');
      expect(repository.streamOpens, 2);
      await _sendFrame(tester, repository);
      expect(find.text('Live video'), findsOneWidget);
      await _disposeScreen(tester);
    });

    testWidgets('a paused video stays paused after the background', (
      tester,
    ) async {
      final repository = await _pumpLive(tester);
      await _press(tester, 'Pause live video');

      await _sendToBackground(tester);
      await _bringToForeground(tester);
      await _elapse(tester, 30);

      expect(repository.streamOpens, 1);
      expect(_liveVideo, findsOneWidget);
      expect(find.text('Resume live video'), findsOneWidget);
      await _disposeScreen(tester);
    });

    testWidgets('pause also stops the snapshot updates', (tester) async {
      final repository = _FakeRepository(pictures: true);
      await _pumpScreen(tester, repository);
      await _decodePictures(tester);

      await _press(tester, 'Pause live video');
      final snapshots = repository.frameCalls;
      await _elapse(tester, 30);

      expect(repository.frameCalls, snapshots);
      expect(repository.streamOpens, 1);
      expect(_snapshot, findsOneWidget);
      expect(find.textContaining('Updated'), findsNothing);

      await _press(tester, 'Resume live video');
      expect(repository.streamOpens, 2);
      expect(repository.frameCalls, greaterThan(snapshots));
      await _disposeScreen(tester);
    });

    for (final features in {
      'disable animations': const FakeAccessibilityFeatures(
        disableAnimations: true,
      ),
      'reduce motion': const FakeAccessibilityFeatures(reduceMotion: true),
    }.entries) {
      testWidgets('${features.key} starts paused after one snapshot', (
        tester,
      ) async {
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            features.value;
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        final repository = _FakeRepository(live: true, pictures: true);
        await _pumpScreen(tester, repository);
        await _decodePictures(tester);
        await _elapse(tester, 30);

        expect(repository.frameCalls, 1);
        expect(repository.streamOpens, 0);
        expect(_snapshot, findsOneWidget);
        expect(find.text('Live video paused'), findsOneWidget);

        await _press(tester, 'Resume live video');
        expect(repository.streamOpens, 1);
        await _sendFrame(tester, repository);
        expect(_liveVideo, findsOneWidget);
        await _disposeScreen(tester);
      });
    }

    testWidgets('switches to face recognition snapshots and back', (
      tester,
    ) async {
      final repository = await _pumpLive(tester);

      await _press(tester, 'Show face recognition');
      await _decodePictures(tester);

      expect(repository.camera.closed, isTrue);
      expect(_snapshot, findsOneWidget);
      expect(_liveVideo, findsNothing);
      expect(
        tester.widget<FaceOverlay>(_snapshot).faces,
        hasLength(1),
      );
      final snapshots = repository.frameCalls;
      await _elapse(tester, 30);
      expect(repository.frameCalls, greaterThan(snapshots));
      expect(repository.streamOpens, 1);

      await _press(tester, 'Switch to smooth video');
      expect(repository.streamOpens, 2);
      await _sendFrame(tester, repository);
      expect(_liveVideo, findsOneWidget);
      expect(_snapshot, findsNothing);
      await _disposeScreen(tester);
    });

    testWidgets('switching to recognition while paused shows one snapshot', (
      tester,
    ) async {
      final repository = await _pumpLive(tester);
      await _press(tester, 'Pause live video');
      final snapshots = repository.frameCalls;

      await _press(tester, 'Show face recognition');
      await _decodePictures(tester);
      await _elapse(tester, 10);

      expect(repository.frameCalls, snapshots + 1);
      expect(_snapshot, findsOneWidget);
      expect(find.text('Live video paused'), findsOneWidget);
      await _disposeScreen(tester);
    });

    testWidgets('face enrollment uses snapshots and returns to the video', (
      tester,
    ) async {
      final repository = await _pumpLive(tester);

      await _press(tester, 'Enroll a face');
      await _decodePictures(tester);

      expect(repository.camera.closed, isTrue);
      expect(_snapshot, findsOneWidget);
      expect(
        tester
            .widget<ButtonStyleButton>(
              find.ancestor(
                of: find.text('Switch to smooth video'),
                matching: find.bySubtype<ButtonStyleButton>(),
              ),
            )
            .onPressed,
        isNull,
      );

      await tester.enterText(find.byType(TextField), 'Synthetic Test');
      await tester.pump();
      await _press(tester, 'Capture 30 photos');
      // One photo per poll; the margin absorbs a slow decode on a busy runner.
      for (var second = 0;
          second < 90 && find.text('30/30').evaluate().isEmpty;
          second++) {
        await _elapse(tester, 1);
        await _decodePictures(tester);
      }
      expect(find.text('30/30'), findsOneWidget);
      expect(repository.streamOpens, 1);

      await _press(tester, 'Save face');
      expect(repository.enrollments, [('Synthetic Test', 30)]);
      expect(find.textContaining('30/30'), findsWidgets);

      await _press(tester, 'Hide face enrollment');
      expect(repository.streamOpens, 2);
      await _sendFrame(tester, repository);
      expect(_liveVideo, findsOneWidget);
      await _disposeScreen(tester);
    });

    testWidgets('starting a capture while paused resumes the pictures', (
      tester,
    ) async {
      final repository = await _pumpLive(tester);
      await _press(tester, 'Pause live video');
      await _press(tester, 'Enroll a face');
      await _decodePictures(tester);
      await tester.enterText(find.byType(TextField), 'Synthetic Test');
      await tester.pump();
      final snapshots = repository.frameCalls;

      await _press(tester, 'Capture 30 photos');
      await _elapse(tester, 3);

      expect(find.text('Pause live video'), findsOneWidget);
      expect(repository.frameCalls, greaterThan(snapshots));
      expect(repository.streamOpens, 1);
      await _disposeScreen(tester);
    });

    testWidgets('an expired session on the stream forces the logout', (
      tester,
    ) async {
      final repository = _FakeRepository(streamError: _sessionExpired);
      await _pumpScreen(tester, repository);
      await tester.pump();

      final auth = Provider.of<AuthProvider>(
        tester.element(find.byType(DeviceControlScreen)),
        listen: false,
      );
      expect(auth.sessionExpired, isTrue);
      final snapshots = repository.frameCalls;
      await _elapse(tester, 30);
      expect(repository.streamOpens, 1);
      expect(repository.frameCalls, snapshots);
      await _disposeScreen(tester);
    });
  });

  group('live video accessibility', () {
    testWidgets('the video is one labelled image with a state announcement', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final repository = await _pumpLive(tester);

      final video = find.bySemanticsLabel(
        "Live video from this device's camera",
      );
      expect(video, findsOneWidget);
      expect(
        tester.getSemantics(video),
        isSemantics(isImage: true, isLiveRegion: false),
      );
      expect(_liveRegionAround('Live video'), findsOneWidget);
      expect(find.byIcon(Icons.videocam), findsOneWidget);

      await _sendFrame(tester, repository);
      expect(find.text('Live video'), findsOneWidget);

      semantics.dispose();
      await _disposeScreen(tester);
    });

    testWidgets('the snapshot age stays outside the live region', (
      tester,
    ) async {
      await _pumpScreen(tester, _FakeRepository(pictures: true));
      await _decodePictures(tester);

      expect(_liveRegionAround('Showing still pictures'), findsOneWidget);
      expect(
        find.ancestor(
          of: find.textContaining('Updated'),
          matching: find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.liveRegion == true,
          ),
        ),
        findsNothing,
      );
      await _disposeScreen(tester);
    });

    testWidgets('feed buttons have icon, text and 48 dp targets', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await _pumpLive(tester);

      for (final label in ['Pause live video', 'Show face recognition']) {
        final button = find.ancestor(
          of: find.text(label),
          matching: find.bySubtype<ButtonStyleButton>(),
        );
        expect(tester.getSize(button).height, greaterThanOrEqualTo(48));
        expect(tester.getSize(button).width, greaterThanOrEqualTo(48));
        expect(
          find.descendant(of: button, matching: find.byType(Icon)),
          findsOneWidget,
        );
        expect(find.bySemanticsLabel(label), findsOneWidget);
      }
      expect(find.byIcon(Icons.pause), findsOneWidget);

      await _press(tester, 'Pause live video');
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);
      expect(_liveRegionAround('Live video paused'), findsOneWidget);

      semantics.dispose();
      await _disposeScreen(tester);
    });

    testWidgets('the live controls are localized in es_419', (tester) async {
      final semantics = tester.ensureSemantics();
      await _pumpLive(tester, locale: const Locale('es', 'PE'));

      expect(find.text('Video en vivo'), findsOneWidget);
      expect(find.text('Pausar video en vivo'), findsOneWidget);
      expect(find.text('Mostrar reconocimiento facial'), findsOneWidget);
      expect(
        find.bySemanticsLabel(
          'Video en vivo de la cámara de este dispositivo',
        ),
        findsOneWidget,
      );

      await _press(tester, 'Pausar video en vivo');
      expect(find.text('Video en vivo en pausa'), findsOneWidget);
      expect(find.text('Reanudar video en vivo'), findsOneWidget);

      await _press(tester, 'Mostrar reconocimiento facial');
      await _decodePictures(tester);
      expect(find.text('Cambiar a video fluido'), findsOneWidget);

      await _press(tester, 'Reanudar video en vivo');
      await _decodePictures(tester);
      expect(find.text('Mostrando imágenes fijas'), findsOneWidget);

      semantics.dispose();
      await _disposeScreen(tester);
    });

    for (final locale in [const Locale('en', 'US'), const Locale('es', 'PE')]) {
      testWidgets('live video fits 2.0 text on a 320 dp screen '
          '(${locale.languageCode})', (tester) async {
        tester.platformDispatcher.textScaleFactorTestValue = 2.0;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await _pumpLive(tester, locale: locale);
        tester.view.physicalSize = const Size(320, 2400);
        await tester.pump();

        expect(tester.takeException(), isNull);
        await _disposeScreen(tester);
      });
    }
  });

  group('feed card errors', () {
    testWidgets('edgeNotConfigured shows the Web App instruction instead of Retrying (en)', (tester) async {
      await _pumpScreen(
        tester,
        _FakeRepository(frameError: _edgeNotConfigured, occupancyError: _edgeNotConfigured),
      );

      expect(find.text(_enNotConfigured), findsOneWidget);
      expect(find.textContaining('Web App'), findsOneWidget);
      expect(find.textContaining('Retrying'), findsNothing);
      await _disposeScreen(tester);
    });

    testWidgets('edgeNotConfigured is shown in Spanish in es_419', (tester) async {
      await _pumpScreen(
        tester,
        _FakeRepository(frameError: _edgeNotConfigured, occupancyError: _edgeNotConfigured),
        locale: const Locale('es', 'PE'),
      );

      expect(find.textContaining('Abre la Web App'), findsOneWidget);
      expect(find.textContaining('Reconocimiento facial'), findsOneWidget);
      expect(find.textContaining('Reintentando'), findsNothing);
      await _disposeScreen(tester);
    });

    testWidgets('a 404 frame shows the no-frame-yet message', (tester) async {
      await _pumpScreen(tester, _FakeRepository());

      expect(find.text('No picture yet. This device has not sent a frame.'), findsOneWidget);
      expect(find.textContaining('Retrying'), findsNothing);
      await _disposeScreen(tester);
    });

    testWidgets('edgeUnreachable shows the unreachable message', (tester) async {
      await _pumpScreen(tester, _FakeRepository(frameError: _edgeUnreachable));

      expect(find.textContaining('could not reach this device'), findsOneWidget);
      await _disposeScreen(tester);
    });

    testWidgets('other errors keep the generic load error', (tester) async {
      await _pumpScreen(tester, _FakeRepository(frameError: _generic));

      expect(find.text('Could not load the latest frame. Retrying…'), findsOneWidget);
      await _disposeScreen(tester);
    });
  });

  group('manual command failures', () {
    testWidgets('light send failing with edgeNotConfigured shows the banner and reverts the switch', (tester) async {
      await _pumpScreen(tester, _FakeRepository(lightErrors: [_edgeNotConfigured]));

      await _tapSwitch(tester, 0);

      expect(find.text(_enNotConfigured), findsWidgets);
      expect(find.byIcon(Icons.error_outline), findsOneWidget);
      expect(_switchValue(tester, 0), isFalse);
      await _disposeScreen(tester);
    });

    testWidgets('buzzer send failing reverts the buzzer switch and leaves light alone', (tester) async {
      await _pumpScreen(tester, _FakeRepository(buzzerErrors: [_edgeUnreachable]));

      await _tapSwitch(tester, 1);

      expect(find.byIcon(Icons.error_outline), findsOneWidget);
      expect(find.textContaining('could not reach this device'), findsWidgets);
      expect(_switchValue(tester, 1), isFalse);
      expect(_switchValue(tester, 0), isFalse);
      await _disposeScreen(tester);
    });

    testWidgets('a network failure shows the network text and reverts', (tester) async {
      await _pumpScreen(tester, _FakeRepository(lightErrors: [_network]));

      await _tapSwitch(tester, 0);

      expect(
        find.text("We couldn't load this. Check your connection and try again."),
        findsOneWidget,
      );
      expect(_switchValue(tester, 0), isFalse);
      await _disposeScreen(tester);
    });

    testWidgets('a generic failure shows the command-failed text and reverts', (tester) async {
      await _pumpScreen(tester, _FakeRepository(lightErrors: [_generic]));

      await _tapSwitch(tester, 0);

      expect(find.text(_enCommandFailed), findsOneWidget);
      expect(_switchValue(tester, 0), isFalse);
      await _disposeScreen(tester);
    });

    testWidgets('a failed pan/tilt press shows the banner', (tester) async {
      await _pumpScreen(tester, _FakeRepository(panTiltErrors: [_generic]));

      await tester.tap(find.byIcon(Icons.keyboard_arrow_left));
      await tester.pump();
      await tester.pump();

      expect(find.text(_enCommandFailed), findsOneWidget);
      expect(find.byIcon(Icons.error_outline), findsOneWidget);
      await _disposeScreen(tester);
    });

    testWidgets('holding an arrow repeats only after delivery and stops on release', (tester) async {
      final repository = _FakeRepository(statuses: [
        CommandDeliveryStatus.pending,
        CommandDeliveryStatus.delivered,
      ]);
      await _pumpScreen(tester, repository);
      final gesture = await tester.startGesture(
        tester.getCenter(find.byIcon(Icons.keyboard_arrow_left)),
      );
      await tester.pump(const Duration(milliseconds: 550));
      expect(repository.panTiltCalls, [(0, -0.15)]);
      await _elapse(tester, 1);
      expect(repository.panTiltCalls, hasLength(1));
      await _elapse(tester, 1);
      expect(repository.panTiltCalls, [(0, -0.15), (0, -0.15)]);
      await gesture.up();
      await _elapse(tester, 3);
      expect(repository.panTiltCalls, hasLength(2));
      await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
      await _elapse(tester, 3);
      expect(repository.panTiltCalls, [(0, -0.15), (0, -0.15), (-0.15, 0)]);
      await _disposeScreen(tester);
    });

    testWidgets('a session-expired error shows no banner', (tester) async {
      await _pumpScreen(tester, _FakeRepository(lightErrors: [_sessionExpired]));

      await _tapSwitch(tester, 0);

      expect(find.byIcon(Icons.error_outline), findsNothing);
      expect(find.text(_enCommandFailed), findsNothing);
      await _disposeScreen(tester);
    });
  });

  group('undelivered commands', () {
    testWidgets('status falling to none after pending shows not-delivered and reverts', (tester) async {
      final repository = _FakeRepository(
        statuses: [CommandDeliveryStatus.pending, CommandDeliveryStatus.none],
      );
      await _pumpScreen(tester, repository);

      await _tapSwitch(tester, 0);
      expect(_switchValue(tester, 0), isTrue);

      await _elapse(tester, 1);
      expect(find.text(_enNotDelivered), findsNothing);
      expect(_switchValue(tester, 0), isTrue);

      await _elapse(tester, 1);
      expect(find.text(_enNotDelivered), findsOneWidget);
      expect(_switchValue(tester, 0), isFalse);
      await _disposeScreen(tester);
    });

    testWidgets('no delivery within the poll window shows not-delivered and reverts the buzzer', (tester) async {
      final repository = _FakeRepository(statuses: [CommandDeliveryStatus.pending]);
      await _pumpScreen(tester, repository);

      await _tapSwitch(tester, 1);
      await _elapse(tester, 9);
      expect(find.text(_enNotDelivered), findsNothing);
      expect(_switchValue(tester, 1), isTrue);

      await _elapse(tester, 2);
      expect(find.text(_enNotDelivered), findsOneWidget);
      expect(_switchValue(tester, 1), isFalse);
      await _disposeScreen(tester);
    });

    testWidgets('a delivered command shows no error and clears a previous banner', (tester) async {
      final repository = _FakeRepository(
        lightErrors: [_generic, null],
        statuses: [CommandDeliveryStatus.pending, CommandDeliveryStatus.delivered],
      );
      await _pumpScreen(tester, repository);

      await _tapSwitch(tester, 0);
      expect(find.text(_enCommandFailed), findsOneWidget);

      await _tapSwitch(tester, 0);
      expect(_switchValue(tester, 0), isTrue);
      await _elapse(tester, 2);

      expect(find.text('Delivered'), findsOneWidget);
      expect(find.byIcon(Icons.error_outline), findsNothing);
      expect(find.text(_enCommandFailed), findsNothing);
      expect(_switchValue(tester, 0), isTrue);
      await _disposeScreen(tester);
    });
  });

  group('error banner accessibility', () {
    testWidgets('is a live region with icon plus text and a dismiss control that works', (tester) async {
      final semantics = tester.ensureSemantics();
      await _pumpScreen(tester, _FakeRepository(lightErrors: [_generic]));

      await _tapSwitch(tester, 0);

      expect(find.byIcon(Icons.error_outline), findsOneWidget);
      expect(find.text(_enCommandFailed), findsOneWidget);
      expect(
        find.ancestor(
          of: find.text(_enCommandFailed),
          matching: find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.liveRegion == true,
          ),
        ),
        findsWidgets,
      );

      final dismiss = find.bySemanticsLabel('Dismiss');
      expect(dismiss, findsOneWidget);
      final size = tester.getSize(find.widgetWithIcon(IconButton, Icons.close));
      expect(size.width, greaterThanOrEqualTo(44));
      expect(size.height, greaterThanOrEqualTo(44));

      await tester.tap(find.byIcon(Icons.close));
      await tester.pump();

      expect(find.text(_enCommandFailed), findsNothing);
      expect(find.byIcon(Icons.error_outline), findsNothing);

      semantics.dispose();
      await _disposeScreen(tester);
    });

    testWidgets('dismiss control is labelled in Spanish', (tester) async {
      final semantics = tester.ensureSemantics();
      await _pumpScreen(
        tester,
        _FakeRepository(lightErrors: [_generic]),
        locale: const Locale('es', 'PE'),
      );

      await _tapSwitch(tester, 0);

      expect(find.text('No se envió el comando. Inténtalo de nuevo.'), findsOneWidget);
      expect(find.bySemanticsLabel('Cerrar'), findsOneWidget);

      semantics.dispose();
      await _disposeScreen(tester);
    });
  });

  group('door buttons', () {
    const openText = 'Open door';
    const closeText = 'Close door';

    Future<void> tapText(WidgetTester tester, String text) async {
      await tester.tap(find.text(text));
      await tester.pump();
      await tester.pump();
    }

    testWidgets('Open door sends open once, shows pending then delivered and no banner', (tester) async {
      final repository = _FakeRepository(
        statuses: [CommandDeliveryStatus.pending, CommandDeliveryStatus.delivered],
      );
      await _pumpScreen(tester, repository);

      expect(find.text('Door'), findsOneWidget);
      expect(find.text(openText), findsOneWidget);
      expect(find.text(closeText), findsOneWidget);

      await tapText(tester, openText);
      expect(repository.doorCalls, [true]);
      expect(find.text('Sending…'), findsOneWidget);

      await _elapse(tester, 1);
      expect(find.text('Sending…'), findsOneWidget);
      await _elapse(tester, 1);
      expect(find.text('Delivered'), findsOneWidget);
      expect(find.text('Sending…'), findsNothing);
      expect(find.byIcon(Icons.error_outline), findsNothing);
      expect(repository.doorCalls, [true]);
      await _disposeScreen(tester);
    });

    testWidgets('labels are localized in es_419', (tester) async {
      await _pumpScreen(tester, _FakeRepository(), locale: const Locale('es', 'PE'));

      expect(find.text('Puerta'), findsOneWidget);
      expect(find.text('Abrir puerta'), findsOneWidget);
      expect(find.text('Cerrar puerta'), findsOneWidget);
      await _disposeScreen(tester);
    });

    testWidgets('Close door sends close once with pending then delivered feedback', (tester) async {
      final repository = _FakeRepository(
        statuses: [CommandDeliveryStatus.pending, CommandDeliveryStatus.delivered],
      );
      await _pumpScreen(tester, repository);

      await tapText(tester, closeText);
      expect(repository.doorCalls, [false]);
      expect(find.text('Sending…'), findsOneWidget);

      await _elapse(tester, 2);
      expect(find.text('Delivered'), findsOneWidget);
      expect(find.byIcon(Icons.error_outline), findsNothing);
      await _disposeScreen(tester);
    });

    for (final failure in <String, (ApiException, Matcher)>{
      'edgeNotConfigured': (_edgeNotConfigured, equals(_enNotConfigured)),
      'edgeUnreachable': (_edgeUnreachable, contains('could not reach this device')),
      'network': (_network, equals("We couldn't load this. Check your connection and try again.")),
      'generic': (_generic, equals(_enCommandFailed)),
    }.entries) {
      testWidgets('a door send failing with ${failure.key} shows the banner and no status label',
          (tester) async {
        final repository = _FakeRepository(doorErrors: [failure.value.$1]);
        await _pumpScreen(tester, repository);

        await tapText(tester, openText);

        expect(find.byIcon(Icons.error_outline), findsOneWidget);
        expect(
          find.byWidgetPredicate((w) => w is Text && w.data != null && failure.value.$2.matches(w.data, {})),
          findsWidgets,
        );
        expect(find.text('Sending…'), findsNothing);
        expect(find.text('Delivered'), findsNothing);
        expect(_switchValue(tester, 0), isFalse);
        expect(_switchValue(tester, 1), isFalse);
        await _disposeScreen(tester);
      });
    }

    testWidgets('a session-expired error on a door press shows no banner', (tester) async {
      await _pumpScreen(tester, _FakeRepository(doorErrors: [_sessionExpired]));

      await tapText(tester, openText);

      expect(find.byIcon(Icons.error_outline), findsNothing);
      expect(find.text(_enCommandFailed), findsNothing);
      await _disposeScreen(tester);
    });

    testWidgets('status falling to none after pending shows the not-delivered banner', (tester) async {
      final repository = _FakeRepository(
        statuses: [CommandDeliveryStatus.pending, CommandDeliveryStatus.none],
      );
      await _pumpScreen(tester, repository);

      await tapText(tester, openText);
      await _elapse(tester, 1);
      expect(find.text(_enNotDelivered), findsNothing);

      await _elapse(tester, 1);
      expect(find.text(_enNotDelivered), findsOneWidget);
      expect(find.text('Sending…'), findsNothing);
      await _disposeScreen(tester);
    });

    testWidgets('no delivery within the poll window shows the not-delivered banner', (tester) async {
      final repository = _FakeRepository(statuses: [CommandDeliveryStatus.pending]);
      await _pumpScreen(tester, repository);

      await tapText(tester, closeText);
      await _elapse(tester, 9);
      expect(find.text(_enNotDelivered), findsNothing);

      await _elapse(tester, 2);
      expect(find.text(_enNotDelivered), findsOneWidget);
      await _disposeScreen(tester);
    });

    testWidgets('a newer door press supersedes the older one', (tester) async {
      final repository = _FakeRepository();
      await _pumpScreen(tester, repository);

      await tapText(tester, openText);
      await tapText(tester, closeText);
      expect(repository.doorCalls, [true, false]);

      await _elapse(tester, 2);
      // Only the newer press polls the status; the older poll stops quietly.
      expect(repository.statusCalls, 1);
      expect(find.text('Delivered'), findsOneWidget);
      expect(find.byIcon(Icons.error_outline), findsNothing);
      await _disposeScreen(tester);
    });

    testWidgets('buttons are at least 48 dp high, labelled for screen readers and icon plus text',
        (tester) async {
      final semantics = tester.ensureSemantics();
      await _pumpScreen(tester, _FakeRepository());

      final openButton = find.ancestor(of: find.text(openText), matching: find.bySubtype<FilledButton>());
      final closeButton = find.ancestor(of: find.text(closeText), matching: find.bySubtype<OutlinedButton>());
      expect(tester.getSize(openButton).height, greaterThanOrEqualTo(48));
      expect(tester.getSize(closeButton).height, greaterThanOrEqualTo(48));
      expect(find.byIcon(Icons.lock_open), findsOneWidget);
      expect(find.byIcon(Icons.lock), findsOneWidget);
      expect(find.bySemanticsLabel(openText), findsOneWidget);
      expect(find.bySemanticsLabel(closeText), findsOneWidget);

      semantics.dispose();
      await _disposeScreen(tester);
    });

    for (final locale in [const Locale('en', 'US'), const Locale('es', 'PE')]) {
      testWidgets('builds without overflow at 2.0 text scale on a narrow screen (${locale.languageCode})',
          (tester) async {
        tester.platformDispatcher.textScaleFactorTestValue = 2.0;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await _pumpScreen(tester, _FakeRepository(), locale: locale);
        tester.view.physicalSize = const Size(360, 2400);
        await tester.pump();

        expect(tester.takeException(), isNull);
        final labels = locale.languageCode == 'es' ? ['Abrir puerta', 'Cerrar puerta'] : [openText, closeText];
        for (final label in labels) {
          expect(find.text(label), findsOneWidget);
        }
        await _disposeScreen(tester);
      });
    }
  });
}
