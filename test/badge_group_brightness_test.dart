import 'dart:convert';
import 'dart:typed_data';

import 'package:badgemagic/communication/badge_group_upload.dart';
import 'package:badgemagic/models/badge_group_document.dart';
import 'package:badgemagic/models/badge_group_layout.dart';
import 'package:badgemagic/providers/draw_badge_provider.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('JSON accepts levels allowed by its depth and defaults to 1 bit', () {
    String document(String first, [int? depth]) => jsonEncode({
          'panels': 2,
          'layout': 'vertical',
          'frameMs': 20,
          if (depth != null) 'colorDepth': depth,
          'frames': [first + '0' * 967],
        });

    expect(BadgeGroupDocument.parse(document('1')).levels.first[0][0], 7);
    expect(BadgeGroupDocument.parse(document('2', 2)).levels.first[0][0], 5);
    expect(BadgeGroupDocument.parse(document('6', 3)).levels.first[0][0], 6);
    expect(() => BadgeGroupDocument.parse(document('4', 2)),
        throwsFormatException);
    expect(() => BadgeGroupDocument.parse(document('0', 4)),
        throwsFormatException);
  });

  test('Copies twice, moves and undoes brightness without flattening it', () {
    final provider = DrawBadgeProvider(rows: 2, cols: 3, levels: [
      [2, 5, 0],
      [0, 0, 0]
    ]);
    addTearDown(provider.dispose);
    provider.selectPixels(0, 0, 0, 1);
    expect(provider.copyLevelSelection(), [
      [2, 5]
    ]);
    provider.moveSelection(1, 0);
    expect(provider.copyLevelSelection(), [
      [2, 5]
    ]);
    provider.applySelection(clear: true);
    expect(provider.snapshotLevels(), [
      [0, 0, 0],
      [2, 5, 0]
    ]);
    provider.undo();
    expect(provider.snapshotLevels(), [
      [2, 5, 0],
      [0, 0, 0]
    ]);
  });

  test('Raw BMI3 encodes each brightness bit in its own plane', () {
    final frame = List.generate(11, (_) => List.filled(44, 0));
    frame[0].setRange(0, 8, List.generate(8, (value) => value));
    final animation = IndexedBadgeAnimation.levels(
        [frame, frame], 0, BadgeGroupLayout.vertical,
        colorDepth: 3);
    final bytes = animation.encode(20);
    final data = ByteData.sublistView(bytes);
    expect(String.fromCharCodes(bytes.take(4)), 'BMI3');
    expect(data.getUint16(6, Endian.little), 1);
    expect(data.getUint16(10, Endian.little), 183);
    expect([bytes[20], bytes[81], bytes[142]], [0x55, 0x33, 0x0f]);
    expect(bytes.length, 20 + 183 + 4);
  });
}
