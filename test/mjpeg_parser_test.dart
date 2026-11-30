import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:securiot_mobile/core/api/mjpeg_parser.dart';

/// A fake JPEG whose bytes depend on [seed], so frames stay distinguishable.
Uint8List _jpeg(int seed, [int length = 64]) => Uint8List.fromList([
  0xFF,
  0xD8,
  for (var i = 0; i < length - 4; i++) (seed + i) % 256,
  0xFF,
  0xD9,
]);

/// One part in the exact wire format of the Edge stream.
List<int> _part(List<int> frame, {String? length, String lead = ''}) => [
  ...latin1.encode(
    '$lead--securiot-frame\r\n'
    'Content-Type: image/jpeg\r\n'
    'Content-Length: ${length ?? frame.length}\r\n'
    '\r\n',
  ),
  ...frame,
  ...latin1.encode('\r\n'),
];

/// A header block of exactly [size] bytes before the blank line.
List<int> _headerOfSize(int size, List<int> frame) {
  final start = 'Content-Length: ${frame.length}\r\nX-Pad: ';
  final header = start + 'a' * (size - start.length);
  return [...latin1.encode('$header\r\n\r\n'), ...frame];
}

List<Uint8List> _feed(MjpegParser parser, List<int> bytes, int chunkSize) {
  final frames = <Uint8List>[];
  for (var start = 0; start < bytes.length; start += chunkSize) {
    final end = start + chunkSize < bytes.length
        ? start + chunkSize
        : bytes.length;
    frames.addAll(parser.add(bytes.sublist(start, end)));
  }
  return frames;
}

void main() {
  group('MjpegParser framing', () {
    test('several frames in one chunk come out in order', () {
      final frames = MjpegParser().add([
        ..._part(_jpeg(1)),
        ..._part(_jpeg(2)),
        ..._part(_jpeg(3)),
      ]);

      expect(frames, [_jpeg(1), _jpeg(2), _jpeg(3)]);
    });

    test('frames split into one byte chunks parse intact', () {
      final bytes = [..._part(_jpeg(1)), ..._part(_jpeg(2))];

      expect(_feed(MjpegParser(), bytes, 1), [_jpeg(1), _jpeg(2)]);
    });

    test('frames split at every possible byte boundary parse intact', () {
      final bytes = [..._part(_jpeg(1, 12)), ..._part(_jpeg(2, 12))];

      for (var split = 1; split < bytes.length; split++) {
        final parser = MjpegParser();
        final frames = [
          ...parser.add(bytes.sublist(0, split)),
          ...parser.add(bytes.sublist(split)),
        ];
        expect(frames, [_jpeg(1, 12), _jpeg(2, 12)], reason: 'split at $split');
      }
    });

    test('typed data chunks are accepted', () {
      final bytes = Uint8List.fromList(_part(_jpeg(7)));

      expect(MjpegParser().add(bytes), [_jpeg(7)]);
    });

    test('a leading CRLF and boundary lines are accepted', () {
      final bytes = [
        ..._part(_jpeg(1), lead: '\r\n'),
        ..._part(_jpeg(2), lead: '\r\n\r\n\r\n'),
      ];

      expect(MjpegParser().add(bytes), [_jpeg(1), _jpeg(2)]);
    });

    test('the Content-Length name is case insensitive', () {
      final frame = _jpeg(4);
      final bytes = [
        ...latin1.encode('content-length:${frame.length}  \r\n\r\n'),
        ...frame,
      ];

      expect(MjpegParser().add(bytes), [frame]);
    });

    test('JPEG data is never scanned for headers or boundaries', () {
      final trap = Uint8List.fromList([
        0xFF,
        0xD8,
        ...latin1.encode(
          '\r\n\r\n--securiot-frame\r\nContent-Length: 4\r\n\r\n',
        ),
        0xFF,
        0xD9,
      ]);

      final frames = _feed(MjpegParser(), [
        ..._part(trap),
        ..._part(_jpeg(9)),
      ], 5);

      expect(frames, [trap, _jpeg(9)]);
    });

    test('works as a stream transformation', () async {
      final chunks = Stream<List<int>>.fromIterable([
        _part(_jpeg(1)).sublist(0, 20),
        [..._part(_jpeg(1)).sublist(20), ..._part(_jpeg(2))],
      ]);

      expect(await chunks.expand(MjpegParser().add).toList(), [
        _jpeg(1),
        _jpeg(2),
      ]);
    });
  });

  group('MjpegParser limits', () {
    test('accepts the smallest and the largest frame', () {
      final smallest = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
      final largest = _jpeg(3, 512 * 1024);

      final frames = _feed(MjpegParser(), [
        ..._part(smallest),
        ..._part(largest),
      ], 4096);

      expect(frames.map((f) => f.length), [4, 512 * 1024]);
      expect(frames.last, largest);
    });

    test('accepts a header block of 1024 bytes', () {
      final frame = _jpeg(1);

      expect(MjpegParser().add(_headerOfSize(1024, frame)), [frame]);
      expect(_feed(MjpegParser(), _headerOfSize(1024, frame), 1), [frame]);
    });

    test('rejects a header block above 1024 bytes', () {
      final bytes = _headerOfSize(1025, _jpeg(1));

      expect(() => MjpegParser().add(bytes), throwsFormatException);
      expect(() => _feed(MjpegParser(), bytes, 1), throwsFormatException);
    });

    test('rejects an endless header before buffering more of it', () {
      final parser = MjpegParser();
      var fed = 0;

      expect(() {
        for (var i = 0; i < 100; i++) {
          parser.add(List.filled(100, 0x61));
          fed += 100;
          expect(parser.bufferedBytes, lessThanOrEqualTo(1028));
        }
      }, throwsFormatException);
      expect(fed, lessThanOrEqualTo(1100));
    });

    test('rejects endless blank lines between parts', () {
      expect(
        () => MjpegParser().add(latin1.encode('\r\n' * 600)),
        throwsFormatException,
      );
    });

    test('rejects a part without Content-Length', () {
      final bytes = latin1.encode(
        '--securiot-frame\r\nContent-Type: image/jpeg\r\n\r\nabcdef',
      );

      expect(() => MjpegParser().add(bytes), throwsFormatException);
    });

    for (final length in [
      'abc',
      '',
      '-5',
      '+8',
      '0x10',
      '12 12',
      '0',
      '3',
      '524289',
      '99999999999999999999',
    ]) {
      test('rejects Content-Length "$length"', () {
        expect(
          () => MjpegParser().add(_part(_jpeg(1), length: length)),
          throwsFormatException,
        );
      });
    }

    test('buffered bytes stay bounded across a long stream', () {
      final parser = MjpegParser();
      final bytes = <int>[
        for (var i = 0; i < 200; i++) ..._part(_jpeg(i, 3000)),
      ];
      var frames = 0;

      for (var start = 0; start < bytes.length; start += 1777) {
        final end = start + 1777 < bytes.length ? start + 1777 : bytes.length;
        frames += parser.add(bytes.sublist(start, end)).length;
        // One header block or one frame in progress, never the backlog.
        expect(parser.bufferedBytes, lessThanOrEqualTo(3000));
      }

      expect(frames, 200);
      expect(parser.bufferedBytes, lessThanOrEqualTo(2));
    });
  });
}
