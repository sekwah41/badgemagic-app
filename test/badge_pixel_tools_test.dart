import 'package:badgemagic/providers/draw_badge_provider.dart';
import 'package:badgemagic/providers/image_converter_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';

void main() {
  test(
      'Moves and rotates a selection as one undoable edit without moving other artwork',
      () {
    final drawing = DrawBadgeProvider(rows: 22, cols: 88);
    addTearDown(drawing.dispose);
    drawing.setCell(3, 43, true);
    drawing.setCell(4, 45, true);
    drawing.setCell(11, 8, true);
    final original = drawing.snapshot();

    drawing.selectPixels(4, 45, 3, 43);
    drawing.moveSelection(10, 8);
    expect(drawing.rotateSelection(clockwise: true), isTrue);
    expect(drawing.copySelection(), [
      [false, true],
      [false, false],
      [true, false],
    ]);
    expect(drawing.selection, const Rect.fromLTWH(8, 10, 2, 3));
    expect(drawing.snapshot(), original);
    expect(drawing.getDrawViewGrid()[3][43], isFalse);

    drawing.applySelection();
    final after = drawing.snapshot();
    expect(after[3][43], isFalse);
    expect(after[4][45], isFalse);
    expect(after[10][9], isTrue);
    expect(after[11][8], isTrue);
    expect(after[12][8], isTrue);
    drawing.undo();
    expect(drawing.snapshot(), original);
    expect(drawing.canUndo, isFalse);
    drawing.redo();
    expect(drawing.snapshot(), after);
  });

  test('Stamps overlay artwork and stay inside the canvas', () {
    final drawing = DrawBadgeProvider(rows: 4, cols: 8);
    addTearDown(drawing.dispose);
    drawing.setCell(3, 6, true);
    final stamp = [
      [true, false, false],
      [false, false, true],
    ];
    expect(drawing.placeStamp(stamp), isTrue);
    drawing.moveSelection(20, 20);
    expect(drawing.selection, const Rect.fromLTWH(5, 2, 3, 2));
    drawing.cancelSelection();
    expect(drawing.snapshot()[2][5], isFalse);
    expect(drawing.canUndo, isFalse);

    expect(drawing.placeStamp(stamp), isTrue);
    drawing.moveSelection(20, 20);
    drawing.applySelection(clear: true);
    expect(drawing.snapshot()[2][5], isTrue);
    expect(drawing.snapshot()[3][6], isTrue);
    expect(drawing.snapshot()[3][7], isTrue);
  });

  test('A quarter turn that cannot fit leaves the artwork in place', () {
    final drawing = DrawBadgeProvider(rows: 4, cols: 8);
    addTearDown(drawing.dispose);
    drawing.setCell(0, 6, true);
    drawing.selectPixels(0, 0, 2, 6);
    expect(drawing.rotateSelection(clockwise: false), isFalse);
    expect(drawing.hasFloatingSelection, isFalse);
    expect(drawing.getDrawViewGrid()[0][6], isTrue);
  });

  test('Image stamps keep their aspect ratio and transparent pixels stay off',
      () {
    final image = img.Image(width: 4, height: 2, numChannels: 4);
    image.setPixelRgba(0, 0, 0, 0, 0, 0);
    image.setPixelRgba(1, 0, 0, 0, 0, 255);
    image.setPixelRgba(2, 0, 255, 255, 255, 255);
    final stamp = BadgeStampImage.decode(img.encodePng(image))!;
    final pixels = stamp.rasterize(maxRows: 10, maxCols: 4, invert: false);
    expect(pixels, hasLength(2));
    expect(pixels.first, [false, true, false, false]);
    final inverted = stamp.rasterize(maxRows: 10, maxCols: 4, invert: true);
    expect(inverted.first, [false, false, true, false]);
  });
}
