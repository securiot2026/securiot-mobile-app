import 'dart:math';
import 'dart:typed_data';

/// Incremental reader for the camera's `multipart/x-mixed-replace` stream.
///
/// Every part carries `Content-Length`, so the parser reads the header block,
/// then copies exactly that many bytes. It never looks for markers inside the
/// JPEG data. It holds at most one header block or one frame in progress, with
/// the same limits as the Web App parser.
class MjpegParser {
  static const maxHeaderBytes = 1024;
  static const minFrameBytes = 4;
  static const maxFrameBytes = 512 * 1024;

  static const _cr = 13;
  static const _lf = 10;

  final _header = Uint8List(maxHeaderBytes + 4);
  int _headerLength = 0;

  /// The frame being filled, or null while reading a header block.
  Uint8List? _frame;
  int _frameLength = 0;

  int get bufferedBytes => _frame == null ? _headerLength : _frameLength;

  /// Consumes [chunk] and returns the frames it completed, oldest first.
  ///
  /// Throws [FormatException] on a malformed or oversized part. The parser
  /// cannot continue after that, so the caller must drop the stream.
  List<Uint8List> add(List<int> chunk) {
    final frames = <Uint8List>[];
    var offset = 0;
    while (offset < chunk.length) {
      final frame = _frame;
      if (frame == null) {
        _addHeaderByte(chunk[offset++]);
        continue;
      }
      final count = min(frame.length - _frameLength, chunk.length - offset);
      frame.setRange(_frameLength, _frameLength + count, chunk, offset);
      _frameLength += count;
      offset += count;
      if (_frameLength == frame.length) {
        frames.add(frame);
        _frame = null;
      }
    }
    return frames;
  }

  void _addHeaderByte(int byte) {
    if (_headerLength == _header.length) {
      throw const FormatException('Camera part header is too long');
    }
    _header[_headerLength++] = byte;
    if (!_endsWithBlankLine()) return;

    final text = String.fromCharCodes(_header, 0, _headerLength - 4);
    // Blank lines before the boundary belong to the previous part. They stay
    // in the buffer, so they count against the header limit.
    if (text.trim().isEmpty) return;

    _frame = Uint8List(_contentLength(text));
    _frameLength = 0;
    _headerLength = 0;
  }

  bool _endsWithBlankLine() =>
      _headerLength >= 4 &&
      _header[_headerLength - 4] == _cr &&
      _header[_headerLength - 3] == _lf &&
      _header[_headerLength - 2] == _cr &&
      _header[_headerLength - 1] == _lf;

  static final _digits = RegExp(r'^[0-9]+$');

  int _contentLength(String header) {
    for (final line in header.split('\r\n')) {
      final colon = line.indexOf(':');
      if (colon < 0) continue;
      if (line.substring(0, colon).trim().toLowerCase() != 'content-length') {
        continue;
      }
      final value = line.substring(colon + 1).trim();
      final length = _digits.hasMatch(value) ? int.tryParse(value) : null;
      if (length == null || length < minFrameBytes || length > maxFrameBytes) {
        break;
      }
      return length;
    }
    throw const FormatException('Invalid camera frame length');
  }
}
