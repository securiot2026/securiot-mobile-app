enum CommandDeliveryStatus { pending, delivered, none }

CommandDeliveryStatus commandDeliveryStatusFromJson(String raw) {
  switch (raw) {
    case 'pending':
      return CommandDeliveryStatus.pending;
    case 'delivered':
      return CommandDeliveryStatus.delivered;
    default:
      return CommandDeliveryStatus.none;
  }
}

class FaceRecognition {
  const FaceRecognition({
    required this.bbox,
    required this.detectionConfidence,
    required this.identity,
    required this.similarity,
    required this.known,
  });

  final List<double> bbox; // [x1, y1, x2, y2]
  final double detectionConfidence;
  final String identity;
  final double? similarity;
  final bool known;

  factory FaceRecognition.fromJson(Map<String, dynamic> json) {
    return FaceRecognition(
      bbox: (json['bbox'] as List<dynamic>).map((e) => (e as num).toDouble()).toList(),
      detectionConfidence: (json['detection_confidence'] as num).toDouble(),
      identity: json['identity'] as String,
      similarity: json['similarity'] != null ? (json['similarity'] as num).toDouble() : null,
      known: json['known'] as bool,
    );
  }
}

class LatestFrame {
  const LatestFrame({
    required this.deviceId,
    required this.capturedAt,
    required this.frameBase64,
    this.faces = const [],
  });

  final String deviceId;
  final DateTime capturedAt;
  final String frameBase64;
  final List<FaceRecognition> faces;

  factory LatestFrame.fromJson(Map<String, dynamic> json) {
    return LatestFrame(
      deviceId: json['device_id'] as String,
      capturedAt: DateTime.parse(json['captured_at'] as String),
      frameBase64: json['frame'] as String,
      faces: (json['faces'] as List<dynamic>? ?? [])
          .map((e) => FaceRecognition.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }
}

class Occupancy {
  const Occupancy({required this.deviceId, required this.count});

  final String deviceId;
  final int count;

  factory Occupancy.fromJson(Map<String, dynamic> json) {
    return Occupancy(
      deviceId: json['device_id'] as String,
      count: json['count'] as int,
    );
  }
}
