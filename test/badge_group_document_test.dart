import 'dart:convert';
import 'package:badgemagic/models/badge_group_document.dart';
import 'package:badgemagic/models/badge_group_layout.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Map<String, dynamic> document() => {
    'format': 'badgemagic-group-animation',
    'version': 1,
    'panels': 2,
    'layout': 'vertical',
    'frameMs': 200,
    'frames': ['1${'0' * 483}1${'0' * 483}'],
  };
  test('reads pixels in top to bottom order', () {
    final parsed = BadgeGroupDocument.parse(jsonEncode(document()));
    expect(parsed.layout, BadgeGroupLayout.vertical);
    expect(parsed.grids[0][0][0], isTrue);
    expect(parsed.grids[0][11][0], isTrue);
    expect(parsed.grids[0][21][43], isFalse);
  });
  test('accepts custom durations within firmware limits', () {
    for (final duration in [20, 33, 150, 10000]) {
      final parsed = BadgeGroupDocument.parse(
        jsonEncode({...document(), 'frameMs': duration}),
      );
      expect(parsed.frameMs, duration);
    }
  });
  test('rejects malformed or unsupported files', () {
    for (final change in [
      {'version': 2},
      {'panels': 5},
      {'layout': 'diagonal'},
      {'frameMs': 19},
      {'frameMs': 10001},
      {'frames': <String>[]},
      {
        'frames': ['x' * 968],
      },
      {
        'frames': ['0' * 967],
      },
    ]) {
      expect(
        () => BadgeGroupDocument.parse(jsonEncode({...document(), ...change})),
        throwsFormatException,
      );
    }
  });
}
