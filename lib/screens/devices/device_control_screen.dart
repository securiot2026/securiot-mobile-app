import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../core/api/api_exception.dart';
import '../../core/api/device_control_repository.dart';
import '../../core/i18n/app_localizations.dart';
import '../../core/i18n/error_localizer.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../models/command_status.dart';
import '../../providers/auth_provider.dart';

const _commandStatusPollInterval = Duration(seconds: 1);
const _commandStatusPollTimeout = Duration(seconds: 10);
// Normalized step (-1..1), matching Edge console and firmware contract.
const _panTiltStep = 0.15;

/// Manual control + live feed + occupancy for one device.
///
/// CTRL-01/02/03: pan/tilt, light, buzzer, sent via
/// [DeviceControlRepository]. CTRL-05: every send starts a short poll of
/// the command's delivery status so the operator sees pending -> delivered
/// feedback rather than silence after pressing a button. FEED-02/05: the
/// live feed polls on its own timer and always shows a relative "updated
/// Xs ago" freshness label, never just the raw frame. EXTR-02: the zone
/// occupancy counter polls alongside the feed.
/// Resolves a user-facing message in the active language, so the text
/// follows a language switch instead of being frozen at failure time.
typedef _LocalizedMessage = String Function(AppLocalizations l10n);

class DeviceControlScreen extends StatefulWidget {
  const DeviceControlScreen({
    super.key,
    required this.deviceId,
    required this.deviceName,
    this.repository,
  });

  final String deviceId;
  final String deviceName;

  /// Injectable for tests; the real [DeviceControlRepository] is created in
  /// `initState` when none is given.
  final DeviceControlRepository? repository;

  @override
  State<DeviceControlScreen> createState() => _DeviceControlScreenState();
}

class _DeviceControlScreenState extends State<DeviceControlScreen> {
  late final DeviceControlRepository _repository;
  late final AppLifecycleListener _lifecycleListener;
  int _cameraHold = 0;

  Timer? _occupancyTimer;
  Occupancy? _occupancy;
  bool _occupancyUnavailable = false;
  bool _pollingOccupancy = false;

  bool _lightOn = false;
  bool _buzzerOn = false;
  final Map<String, CommandDeliveryStatus> _actuatorStatus = {};

  /// D-07: localization key of the last manual-command failure, shown in the
  /// dismissible banner at the top of the screen.
  _LocalizedMessage? _commandError;

  /// Latest command sequence per actuator. A newer press supersedes an older
  /// one, so a stale failure never reverts or overrides the newer toggle.
  final Map<String, int> _commandSeq = {};

  @override
  void initState() {
    super.initState();
    _repository = widget.repository ?? DeviceControlRepository();
    _lifecycleListener = AppLifecycleListener(onInactive: _stopCameraHold);
    _pollOccupancy();
    _occupancyTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => _pollOccupancy(),
    );
  }

  @override
  void dispose() {
    _stopCameraHold();
    _lifecycleListener.dispose();
    _occupancyTimer?.cancel();
    super.dispose();
  }

  Future<void> _pollOccupancy() async {
    if (_pollingOccupancy) return;
    _pollingOccupancy = true;
    try {
      final occupancy = await _repository.getOccupancy(widget.deviceId);
      if (!mounted) return;
      if (_occupancy?.count == occupancy.count && !_occupancyUnavailable) {
        return;
      }
      setState(() {
        _occupancy = occupancy;
        _occupancyUnavailable = false;
      });
    } on ApiException {
      if (mounted && !_occupancyUnavailable) {
        setState(() => _occupancyUnavailable = true);
      }
    } finally {
      _pollingOccupancy = false;
    }
  }

  _LocalizedMessage _commandErrorFor(ApiException e) {
    switch (e.kind) {
      case ApiErrorKind.edgeNotConfigured:
      case ApiErrorKind.edgeUnreachable:
      case ApiErrorKind.network:
        return (l10n) => l10n.messageFor(e.kind);
      default:
        return (l10n) => l10n.t('controlErrorCommandFailed');
    }
  }

  /// Sends one manual command. On failure the error banner is shown and
  /// [revert] returns the toggle to its previous position so the UI never
  /// keeps a state the device did not receive (D-07).
  Future<bool> _sendCommand(
    String actuator,
    Future<void> Function() send, {
    VoidCallback? revert,
  }) async {
    final seq = (_commandSeq[actuator] ?? 0) + 1;
    _commandSeq[actuator] = seq;
    setState(() => _actuatorStatus[actuator] = CommandDeliveryStatus.pending);
    try {
      await send();
    } on ApiException catch (e) {
      if (e.isAuthError && mounted) {
        await context.read<AuthProvider>().forceLogoutOnSessionExpired();
        return false;
      }
      if (!mounted) return false;
      final current = _commandSeq[actuator] == seq;
      setState(() {
        if (current) {
          _actuatorStatus.remove(actuator);
          revert?.call();
        }
        _commandError = _commandErrorFor(e);
      });
      return false;
    }
    return _pollCommandStatus(actuator, seq, revert);
  }

  Future<bool> _moveCamera(double panDelta, double tiltDelta) => _sendCommand(
    'pan_tilt',
    () => _repository.sendPanTilt(
      widget.deviceId,
      panDelta: panDelta,
      tiltDelta: tiltDelta,
    ),
  );

  void _stopCameraHold() => _cameraHold++;

  Future<void> _repeatCameraMovement(double panDelta, double tiltDelta) async {
    final hold = ++_cameraHold;
    final route = ModalRoute.of(context);
    // Edge keeps only one pending command per actuator. Wait for each step
    // to be delivered rather than replacing it while the camera is busy.
    while (mounted && hold == _cameraHold && (route?.isCurrent ?? true)) {
      if (!await _moveCamera(panDelta, tiltDelta)) return;
    }
  }

  void _markNotDelivered(String actuator, VoidCallback? revert) {
    setState(() {
      _actuatorStatus.remove(actuator);
      _commandError = (l10n) => l10n.t('controlErrorCommandNotDelivered');
      revert?.call();
    });
  }

  Future<bool> _pollCommandStatus(
    String actuator,
    int seq,
    VoidCallback? revert,
  ) async {
    // Counted polls instead of wall-clock time: same 10 s window, and the
    // loop stays deterministic under fake time in widget tests.
    final maxPolls =
        _commandStatusPollTimeout.inMilliseconds ~/
        _commandStatusPollInterval.inMilliseconds;
    for (var attempt = 0; attempt < maxPolls; attempt++) {
      await Future.delayed(_commandStatusPollInterval);
      if (!mounted || _commandSeq[actuator] != seq) return false;
      try {
        final status = await _repository.getCommandStatus(
          widget.deviceId,
          actuator,
        );
        if (!mounted || _commandSeq[actuator] != seq) return false;
        if (status == CommandDeliveryStatus.none) {
          // The Edge dropped the command (expired undelivered).
          _markNotDelivered(actuator, revert);
          return false;
        }
        setState(() {
          _actuatorStatus[actuator] = status;
          if (status == CommandDeliveryStatus.delivered) _commandError = null;
        });
        if (status == CommandDeliveryStatus.delivered) return true;
      } on ApiException catch (e) {
        if (e.isAuthError && mounted) {
          await context.read<AuthProvider>().forceLogoutOnSessionExpired();
        }
        return false;
      }
    }
    if (mounted && _commandSeq[actuator] == seq) {
      _markNotDelivered(actuator, revert);
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);

    return Scaffold(
      appBar: AppBar(title: Text(widget.deviceName)),
      body: ListView(
        padding: const EdgeInsets.all(AppSpacing.md),
        children: [
          if (_commandError != null) ...[
            ErrorBanner(
              message: _commandError!(l10n),
              onDismiss: () => setState(() => _commandError = null),
            ),
            const SizedBox(height: AppSpacing.md),
          ],
          FeedCard(
            deviceId: widget.deviceId,
            repository: _repository,
            occupancy: _occupancy,
            occupancyUnavailable: _occupancyUnavailable,
          ),
          const SizedBox(height: AppSpacing.lg),
          PanTiltCard(
            status: _actuatorStatus['pan_tilt'],
            onDirection: _moveCamera,
            onHoldStart: _repeatCameraMovement,
            onHoldEnd: _stopCameraHold,
          ),
          const SizedBox(height: AppSpacing.md),
          ToggleControlCard(
            titleKey: 'controlLightTitle',
            icon: Icons.lightbulb_outline,
            value: _lightOn,
            status: _actuatorStatus['light'],
            onChanged: (value) {
              final previous = _lightOn;
              setState(() => _lightOn = value);
              _sendCommand(
                'light',
                () => _repository.sendLight(widget.deviceId, on: value),
                revert: () => _lightOn = previous,
              );
            },
          ),
          const SizedBox(height: AppSpacing.md),
          ToggleControlCard(
            titleKey: 'controlBuzzerTitle',
            icon: Icons.campaign_outlined,
            value: _buzzerOn,
            status: _actuatorStatus['buzzer'],
            onChanged: (value) {
              final previous = _buzzerOn;
              setState(() => _buzzerOn = value);
              _sendCommand(
                'buzzer',
                () => _repository.sendBuzzer(widget.deviceId, on: value),
                revert: () => _buzzerOn = previous,
              );
            },
          ),
          const SizedBox(height: AppSpacing.md),
          // No revert callback: a door press has no toggle state to restore,
          // and the command sequence lets a newer press supersede an older one.
          DoorCard(
            status: _actuatorStatus['door'],
            onOpen: () => _sendCommand(
              'door',
              () => _repository.sendDoor(widget.deviceId, open: true),
            ),
            onClose: () => _sendCommand(
              'door',
              () => _repository.sendDoor(widget.deviceId, open: false),
            ),
          ),
        ],
      ),
    );
  }
}

/// D-07: announced, dismissible error banner. Icon plus text (never color
/// alone) and a dismiss control at the minimum touch target.
class ErrorBanner extends StatelessWidget {
  const ErrorBanner({
    super.key,
    required this.message,
    required this.onDismiss,
  });

  final String message;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);

    return Card(
      color: AppColors.surfaceCard,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: AppColors.alerta),
      ),
      child: Padding(
        padding: const EdgeInsets.only(left: AppSpacing.md),
        child: Row(
          children: [
            const Icon(Icons.error_outline, color: AppColors.alerta),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
                // Only the message is the live region: the dismiss control
                // stays its own focusable, actionable semantics node.
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    message,
                    style: const TextStyle(
                      color: AppColors.alerta,
                      fontSize: 14,
                    ),
                  ),
                ),
              ),
            ),
            Semantics(
              container: true,
              button: true,
              label: l10n.t('controlErrorDismiss'),
              child: SizedBox(
                width: AppSpacing.minTouchTarget,
                height: AppSpacing.minTouchTarget,
                child: IconButton(
                  icon: const Icon(Icons.close, color: AppColors.texto),
                  onPressed: onDismiss,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class FaceOverlay extends StatelessWidget {
  const FaceOverlay({super.key, required this.image, required this.faces});

  final ui.Image image;
  final List<FaceRecognition> faces;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      foregroundPainter: FacePainter(
        faces: faces,
        imageSize: Size(image.width.toDouble(), image.height.toDouble()),
        unknownLabel: AppLocalizations.of(context).t('controlUnknownFace'),
      ),
      child: RawImage(image: image, fit: BoxFit.contain),
    );
  }
}

class FacePainter extends CustomPainter {
  FacePainter({
    required this.faces,
    required this.imageSize,
    required this.unknownLabel,
  });

  final List<FaceRecognition> faces;
  final Size imageSize;
  final String unknownLabel;

  @override
  void paint(Canvas canvas, Size size) {
    if (faces.isEmpty) return;

    final fitted = applyBoxFit(BoxFit.contain, imageSize, size);
    final imageRect = Alignment.center.inscribe(
      fitted.destination,
      Offset.zero & size,
    );
    final scale = imageRect.width / imageSize.width;

    for (final face in faces) {
      final bbox = face.bbox;
      if (bbox.length != 4) continue;

      final rect = Rect.fromLTRB(
        imageRect.left + bbox[0] * scale,
        imageRect.top + bbox[1] * scale,
        imageRect.left + bbox[2] * scale,
        imageRect.top + bbox[3] * scale,
      ).intersect(imageRect);
      if (rect.isEmpty) continue;

      final color = face.known ? Colors.green : Colors.red;
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0
        ..color = color;

      canvas.drawRect(rect, paint);

      final label = face.known ? face.identity : unknownLabel;
      final textSpan = TextSpan(
        text: label,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 12,
          fontWeight: FontWeight.w600,
          shadows: [
            Shadow(color: Colors.black, offset: Offset(1, 1), blurRadius: 2),
          ],
        ),
      );
      final textPainter = TextPainter(
        text: textSpan,
        textDirection: TextDirection.ltr,
      );
      textPainter.layout(minWidth: 0, maxWidth: size.width);
      textPainter.paint(
        canvas,
        Offset(
          rect.left,
          (rect.top - textPainter.height - 2).clamp(0.0, size.height),
        ),
      );
      textPainter.dispose();
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) {
    return oldDelegate is FacePainter &&
        (oldDelegate.faces != faces ||
            oldDelegate.imageSize != imageSize ||
            oldDelegate.unknownLabel != unknownLabel);
  }
}

class FeedCard extends StatefulWidget {
  const FeedCard({
    super.key,
    required this.deviceId,
    required this.repository,
    required this.occupancy,
    required this.occupancyUnavailable,
  });

  final String deviceId;
  final DeviceControlRepository repository;
  final Occupancy? occupancy;
  final bool occupancyUnavailable;

  @override
  State<FeedCard> createState() => FeedCardState();
}

class FeedCardState extends State<FeedCard> {
  static const _pollInterval = Duration(seconds: 1);
  static const _enrollmentSamples = 30;
  final _enrollmentName = TextEditingController();
  final _samples = <List<int>>[];
  bool _showEnrollment = false;
  bool _capturing = false;
  bool _uploading = false;
  int _sampleBytes = 0;
  _LocalizedMessage? _enrollmentMessage;
  Timer? _timer;

  bool _polling = false;
  _LocalizedMessage? _errorMessage;
  LatestFrame? _frame;
  ui.Image? _image;

  @override
  void initState() {
    super.initState();
    _pollFeed();
    _timer = Timer.periodic(_pollInterval, (_) => _pollFeed());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _image?.dispose();
    _enrollmentName.dispose();
    super.dispose();
  }

  Future<void> _pollFeed() async {
    if (_polling) return;
    _polling = true;
    try {
      final frame = await widget.repository.getLatestFrame(widget.deviceId);
      if (!mounted) return;
      if (_frame?.capturedAt == frame.capturedAt) {
        if (_errorMessage != null) setState(() => _errorMessage = null);
        return;
      }
      final bytes = base64Decode(frame.frameBase64);
      final codec = await ui.instantiateImageCodec(bytes);
      final ui.Image image;
      try {
        image = (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
      if (!mounted) {
        image.dispose();
        return;
      }
      final previous = _image;
      setState(() {
        _image = image;
        _frame = frame;
        _errorMessage = null;
        if (_capturing &&
            frame.faces.length == 1 &&
            DateTime.now().difference(frame.capturedAt) <
                const Duration(seconds: 5)) {
          // Keep space for multipart boundaries inside the gateway's 1 MiB cap.
          if (_sampleBytes + bytes.length > 950 * 1024) {
            _capturing = false;
            _enrollmentMessage = (l10n) => l10n.t('controlEnrollmentTooLarge');
          } else {
            _samples.add(bytes);
            _sampleBytes += bytes.length;
            if (_samples.length == _enrollmentSamples) _capturing = false;
          }
        }
      });
      if (previous != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => previous.dispose());
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      if (e.isAuthError) {
        _timer?.cancel();
        await context.read<AuthProvider>().forceLogoutOnSessionExpired();
        return;
      }
      setState(() {
        _errorMessage = _feedErrorFor(e);
      });
    } on Exception {
      if (mounted) {
        setState(
          () => _errorMessage = (l10n) => l10n.t('controlFeedLoadError'),
        );
      }
    } finally {
      _polling = false;
    }
  }

  Future<void> _submitEnrollment() async {
    final name = _enrollmentName.text.trim();
    if (_uploading || _samples.length != _enrollmentSamples || name.isEmpty) {
      return;
    }
    setState(() {
      _uploading = true;
      _enrollmentMessage = null;
    });
    try {
      final accepted = await widget.repository.enrollFace(
        widget.deviceId,
        name,
        _samples,
      );
      if (!mounted) return;
      _enrollmentName.clear();
      setState(() {
        _samples.clear();
        _sampleBytes = 0;
        _enrollmentMessage = (l10n) =>
            '${l10n.t('controlEnrollmentSaved')} $accepted/$_enrollmentSamples';
      });
    } on ApiException catch (error) {
      if (!mounted) return;
      if (error.isAuthError) {
        await context.read<AuthProvider>().forceLogoutOnSessionExpired();
      } else {
        setState(
          () => _enrollmentMessage = (l10n) => l10n.t(
            error.statusCode == 400
                ? 'controlEnrollmentQuality'
                : 'controlEnrollmentFailed',
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  Widget _buildEnrollment(AppLocalizations l10n) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextButton(
          onPressed: _uploading
              ? null
              : () => setState(() {
                  _showEnrollment = !_showEnrollment;
                  if (!_showEnrollment) {
                    _capturing = false;
                    _samples.clear();
                    _sampleBytes = 0;
                    _enrollmentMessage = null;
                    _enrollmentName.clear();
                  }
                }),
          child: Text(
            l10n.t(
              _showEnrollment
                  ? 'controlEnrollmentHide'
                  : 'controlEnrollmentTitle',
            ),
          ),
        ),
        if (_showEnrollment) ...[
          Text(l10n.t('controlEnrollmentHint')),
          TextField(
            controller: _enrollmentName,
            enabled: !_uploading,
            maxLength: 80,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: l10n.t('controlEnrollmentName'),
            ),
          ),
          Semantics(
            liveRegion: true,
            child: Text('${_samples.length}/$_enrollmentSamples'),
          ),
          Wrap(
            spacing: AppSpacing.sm,
            children: [
              OutlinedButton(
                onPressed:
                    _uploading ||
                        _enrollmentName.text.trim().isEmpty ||
                        _image == null
                    ? null
                    : () => setState(() {
                        if (_capturing) {
                          _capturing = false;
                        } else {
                          _samples.clear();
                          _sampleBytes = 0;
                          _enrollmentMessage = null;
                          _capturing = true;
                        }
                      }),
                child: Text(
                  l10n.t(
                    _capturing
                        ? 'controlEnrollmentStop'
                        : 'controlEnrollmentStart',
                  ),
                ),
              ),
              FilledButton(
                onPressed:
                    _uploading ||
                        _samples.length != _enrollmentSamples ||
                        _enrollmentName.text.trim().isEmpty
                    ? null
                    : _submitEnrollment,
                child: Text(
                  l10n.t(
                    _uploading
                        ? 'controlEnrollmentSaving'
                        : 'controlEnrollmentSave',
                  ),
                ),
              ),
            ],
          ),
          if (_enrollmentMessage case final message?)
            Semantics(liveRegion: true, child: Text(message(l10n))),
        ],
      ],
    );
  }

  _LocalizedMessage _feedErrorFor(ApiException e) {
    switch (e.kind) {
      case ApiErrorKind.edgeNotConfigured:
      case ApiErrorKind.edgeUnreachable:
        return (l10n) => l10n.messageFor(e.kind);
      default:
        final key = e.statusCode == 404
            ? 'controlFeedNoFrameYet'
            : 'controlFeedLoadError';
        return (l10n) => l10n.t(key);
    }
  }

  String _freshnessLabel(BuildContext context) {
    final frame = _frame;
    if (frame == null) return '';
    final l10n = AppLocalizations.of(context);
    final seconds = DateTime.now()
        .toUtc()
        .difference(frame.capturedAt.toUtc())
        .inSeconds;
    return l10n.updatedSecondsAgo(seconds < 0 ? 0 : seconds);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);

    return Card(
      color: AppColors.surfaceCard,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.t('controlFeedTitle'),
              style: const TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: AppColors.texto,
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            AspectRatio(
              aspectRatio: 4 / 3,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: ColoredBox(
                  color: Colors.black,
                  child: _image == null
                      ? Center(
                          child: _errorMessage == null
                              ? const CircularProgressIndicator(
                                  color: AppColors.marca,
                                )
                              : Padding(
                                  padding: const EdgeInsets.all(AppSpacing.md),
                                  child: Text(
                                    _errorMessage!(l10n),
                                    style: const TextStyle(
                                      color: AppColors.alerta,
                                    ),
                                  ),
                                ),
                        )
                      : Semantics(
                          label: l10n.t('controlFeedImageAlt'),
                          image: true,
                          child: FaceOverlay(
                            image: _image!,
                            faces: _frame!.faces,
                          ),
                        ),
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            _buildEnrollment(l10n),
            Semantics(
              liveRegion: true,
              child: Row(
                children: [
                  const Icon(
                    Icons.circle,
                    size: 10,
                    color: AppColors.verificado,
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Expanded(
                    child: Text(
                      _image != null && _errorMessage != null
                          ? _errorMessage!(l10n)
                          : _freshnessLabel(context),
                      style: const TextStyle(
                        color: AppColors.textoMute,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            Semantics(
              liveRegion: true,
              child: Text(
                widget.occupancyUnavailable
                    ? l10n.t('controlOccupancyUnavailable')
                    : widget.occupancy != null
                    ? l10n.occupancyCount(widget.occupancy!.count)
                    : l10n.t('controlOccupancyLoading'),
                style: const TextStyle(
                  color: AppColors.texto,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class StatusLabel extends StatelessWidget {
  const StatusLabel({super.key, required this.status});

  final CommandDeliveryStatus? status;

  @override
  Widget build(BuildContext context) {
    if (status == null || status == CommandDeliveryStatus.none) {
      return const SizedBox.shrink();
    }
    final l10n = AppLocalizations.of(context);
    final delivered = status == CommandDeliveryStatus.delivered;
    final label = l10n.t(
      delivered ? 'controlStatusDelivered' : 'controlStatusPending',
    );
    final color = delivered ? AppColors.verificado : AppColors.senal;

    return Semantics(
      liveRegion: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!delivered)
            const SizedBox(
              width: 12,
              height: 12,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: AppColors.senal,
              ),
            )
          else
            Icon(Icons.check_circle, size: 14, color: color),
          const SizedBox(width: AppSpacing.xs),
          Text(
            label,
            style: TextStyle(
              color: color,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

class PanTiltCard extends StatelessWidget {
  const PanTiltCard({
    super.key,
    required this.status,
    required this.onDirection,
    required this.onHoldStart,
    required this.onHoldEnd,
  });

  final CommandDeliveryStatus? status;
  final void Function(double panDelta, double tiltDelta) onDirection;
  final void Function(double panDelta, double tiltDelta) onHoldStart;
  final VoidCallback onHoldEnd;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);

    Widget directionButton(
      IconData icon,
      String labelKey,
      double panDelta,
      double tiltDelta,
    ) {
      return Semantics(
        button: true,
        label: l10n.t(labelKey),
        child: SizedBox(
          width: AppSpacing.minTouchTarget,
          height: AppSpacing.minTouchTarget,
          child: GestureDetector(
            excludeFromSemantics: true,
            onLongPressStart: (_) => onHoldStart(panDelta, tiltDelta),
            onLongPressEnd: (_) => onHoldEnd(),
            onLongPressCancel: onHoldEnd,
            child: IconButton(
              icon: Icon(icon, color: AppColors.texto),
              onPressed: () => onDirection(panDelta, tiltDelta),
            ),
          ),
        ),
      );
    }

    return Card(
      color: AppColors.surfaceCard,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    l10n.t('controlPanTiltTitle'),
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: AppColors.texto,
                    ),
                  ),
                ),
                StatusLabel(status: status),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
            Center(
              child: Column(
                children: [
                  // Camera is mounted 90° CCW: screen up/down → device pan, screen left/right → device tilt.
                  directionButton(
                    Icons.keyboard_arrow_up,
                    'controlPanUp',
                    -_panTiltStep,
                    0,
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      directionButton(
                        Icons.keyboard_arrow_left,
                        'controlTiltLeft',
                        0,
                        -_panTiltStep,
                      ),
                      const SizedBox(width: AppSpacing.xxxl),
                      directionButton(
                        Icons.keyboard_arrow_right,
                        'controlTiltRight',
                        0,
                        _panTiltStep,
                      ),
                    ],
                  ),
                  directionButton(
                    Icons.keyboard_arrow_down,
                    'controlPanDown',
                    _panTiltStep,
                    0,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class ToggleControlCard extends StatelessWidget {
  const ToggleControlCard({
    super.key,
    required this.titleKey,
    required this.icon,
    required this.value,
    required this.status,
    required this.onChanged,
  });

  final String titleKey;
  final IconData icon;
  final bool value;
  final CommandDeliveryStatus? status;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);

    return Card(
      color: AppColors.surfaceCard,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.sm,
        ),
        child: Row(
          children: [
            Icon(icon, color: AppColors.texto),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text(
                l10n.t(titleKey),
                style: const TextStyle(color: AppColors.texto, fontSize: 15),
              ),
            ),
            StatusLabel(status: status),
            const SizedBox(width: AppSpacing.sm),
            Semantics(
              toggled: value,
              label: l10n.t(titleKey),
              child: Switch(
                value: value,
                onChanged: onChanged,
                activeThumbColor: AppColors.marca,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Manual door control: two plain buttons, each with icon plus text and a
/// 48 dp minimum height. The buttons sit in a [Wrap] so they reflow onto two
/// lines at large text scale instead of overflowing.
class DoorCard extends StatelessWidget {
  const DoorCard({
    super.key,
    required this.status,
    required this.onOpen,
    required this.onClose,
  });

  final CommandDeliveryStatus? status;
  final VoidCallback onOpen;
  final VoidCallback onClose;

  static const double _buttonHeight = 48;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final openLabel = l10n.t('controlDoorOpen');
    final closeLabel = l10n.t('controlDoorClose');
    const minimumSize = Size(AppSpacing.minTouchTarget, _buttonHeight);

    return Card(
      color: AppColors.surfaceCard,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.meeting_room_outlined, color: AppColors.texto),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    l10n.t('controlDoorTitle'),
                    style: const TextStyle(
                      color: AppColors.texto,
                      fontSize: 15,
                    ),
                  ),
                ),
                StatusLabel(status: status),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
            Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.sm,
              children: [
                // Default button semantics expose the visible text as the
                // label and keep the tap action, so no extra wrapper is needed.
                FilledButton.icon(
                  style: FilledButton.styleFrom(minimumSize: minimumSize),
                  onPressed: onOpen,
                  icon: const Icon(Icons.lock_open),
                  label: Text(openLabel),
                ),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(minimumSize: minimumSize),
                  onPressed: onClose,
                  icon: const Icon(Icons.lock),
                  label: Text(closeLabel),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
