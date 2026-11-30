import 'dart:typed_data';

import '../../models/command_status.dart';
import 'api_client.dart';
import 'mjpeg_parser.dart';

/// One open camera stream. [close] ends it and frees the viewer slot.
class CameraStream {
  const CameraStream({
    required this.frames,
    required this.close,
    this.quarterTurns = 0,
  });

  /// JPEG frames in arrival order.
  final Stream<Uint8List> frames;
  final void Function() close;

  /// Clockwise quarter turns a `RotatedBox` needs to show a frame upright.
  final int quarterTurns;
}

/// CTRL-01/02/03/05, FEED-02/05 and EXTR-02: manual actuator commands,
/// their delivery status, the live frame, and the zone occupancy counter —
/// all proxied through the Cloud API's per-device endpoints (Phases
/// 06.1/7/9/11), the same `callDeviceEdgeApi()`-backed contract the Web
/// App already consumes.
class DeviceControlRepository {
  DeviceControlRepository({ApiClient? apiClient})
    : _api = apiClient ?? ApiClient();

  final ApiClient _api;

  Future<void> sendPanTilt(
    String deviceId, {
    required double panDelta,
    required double tiltDelta,
  }) {
    return _api.postOne('devices/$deviceId/commands', {
      'actuator': 'pan_tilt',
      'action': {'pan_delta': panDelta, 'tilt_delta': tiltDelta},
    });
  }

  Future<void> sendLight(String deviceId, {required bool on}) {
    return _api.postOne('devices/$deviceId/commands', {
      'actuator': 'light',
      'action': {'on': on},
    });
  }

  Future<void> sendBuzzer(String deviceId, {required bool on}) {
    return _api.postOne('devices/$deviceId/commands', {
      'actuator': 'buzzer',
      'action': {'on': on},
    });
  }

  Future<void> sendDoor(String deviceId, {required bool open}) {
    return _api.postOne('devices/$deviceId/commands', {
      'actuator': 'door',
      'action': {'state': open ? 'open' : 'close'},
    });
  }

  Future<CommandDeliveryStatus> getCommandStatus(
    String deviceId,
    String actuator,
  ) async {
    final json = await _api.getOne('devices/$deviceId/commands/status', {
      'actuator': actuator,
    });
    return commandDeliveryStatusFromJson(json['status'] as String);
  }

  Future<LatestFrame> getLatestFrame(String deviceId) async {
    final json = await _api.getOne('devices/$deviceId/frame');
    return LatestFrame.fromJson(json);
  }

  /// The camera's MJPEG stream, proxied by the Cloud API. It serves one
  /// viewer at a time and answers 503 while another viewer holds it.
  Future<CameraStream> openCameraStream(
    String deviceId, {
    Future<void>? abortTrigger,
  }) async {
    final stream = await _api.openStream(
      'devices/$deviceId/stream',
      contentType: 'multipart/x-mixed-replace',
      abortTrigger: abortTrigger,
    );
    return CameraStream(
      frames: stream.bytes.expand(MjpegParser().add),
      close: stream.close,
      quarterTurns: _quarterTurns(stream.headers['x-camera-rotation']),
    );
  }

  /// `X-Camera-Rotation` says how many degrees the viewer turns the raw frame
  /// counterclockwise. Anything but 90, 180 or 270 means no turn.
  static int _quarterTurns(String? rotation) => switch (rotation?.trim()) {
    '90' => 3,
    '180' => 2,
    '270' => 1,
    _ => 0,
  };

  Future<int> enrollFace(
    String deviceId,
    String name,
    List<List<int>> images,
  ) async {
    final result = await _api.uploadImages(
      'devices/$deviceId/faces',
      name: name,
      images: images,
    );
    return result['accepted_images'] as int;
  }

  Future<Occupancy> getOccupancy(String deviceId) async {
    final json = await _api.getOne('devices/$deviceId/occupancy');
    return Occupancy.fromJson(json);
  }
}
