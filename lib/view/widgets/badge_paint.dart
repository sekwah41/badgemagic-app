import 'dart:math' as math;

import 'package:badgemagic/constants.dart';
import 'package:badgemagic/theme/app_radius.dart';
import 'package:badgemagic/utils/badge_utils.dart';
import 'package:material_ui/material_ui.dart';

class BadgePaint extends CustomPainter {
  BadgeUtils badgeUtils = BadgeUtils();
  final List<List<bool>> grid;
  final Rect? selection;

  BadgePaint({required this.grid, this.selection});

  @override
  void paint(Canvas canvas, Size size) {
    MapEntry<double, double> badgeOffsetBackground =
        badgeUtils.getBadgeOffsetBackground(size);
    double offsetHeightBadgeBackground = badgeOffsetBackground.key;
    double offsetWidthBadgeBackground = badgeOffsetBackground.value;

    MapEntry<double, double> badgeSize = badgeUtils.getBadgeSize(
        offsetHeightBadgeBackground, offsetWidthBadgeBackground, size);
    double badgeHeight = badgeSize.key;
    double badgeWidth = badgeSize.value;

    final Paint rectPaint = Paint()
      ..style = PaintingStyle.fill
      ..color = Colors.black
      ..strokeWidth = 2.0;

    final RRect gridRect = RRect.fromLTRBR(
      offsetWidthBadgeBackground,
      offsetHeightBadgeBackground,
      offsetWidthBadgeBackground + badgeWidth,
      offsetHeightBadgeBackground + badgeHeight,
      const Radius.circular(AppRadius.medium),
    );

    canvas.drawRRect(gridRect, rectPaint);

    final columns = grid.first.length;
    final cellSize = badgeWidth / columns;

    MapEntry<double, double> cellStartCoordinate =
        badgeUtils.getCellStartCoordinate(
      offsetWidthBadgeBackground,
      offsetHeightBadgeBackground,
      badgeWidth,
      badgeHeight,
      columns: columns,
      rows: grid.length,
    );
    double cellStartX = cellStartCoordinate.key;
    double cellStartY = cellStartCoordinate.value;
    for (int row = 0; row < grid.length; row++) {
      for (int col = 0; col < grid[row].length; col++) {
        var cellStartRow = cellStartY + row * cellSize;
        var cellStartCol = cellStartX + col * (cellSize * 0.93);

        final Paint paint = Paint()
          ..color = grid[row][col] ? Colors.red : Colors.grey.shade900
          ..style = PaintingStyle.fill;

        final Rect cellRect = Rect.fromLTWH(
          cellStartCol,
          cellStartRow,
          cellSize / 2.5,
          cellSize,
        );

        canvas.save();
        canvas.translate(
          cellRect.left + (cellRect.width / 2),
          cellRect.top + (cellRect.height / 2),
        );
        canvas.rotate(math.pi / 4);
        canvas.translate(
          -(cellRect.left + (cellRect.width / 2)),
          -(cellRect.top + (cellRect.height / 2)),
        );

        canvas.drawRect(cellRect, paint);
        canvas.restore();
      }
    }

    final divider = Paint()
      ..color = Colors.white38
      ..strokeWidth = 1;
    for (int col = badgePanelColumns; col < columns; col += badgePanelColumns) {
      final x = cellStartX + (col - 0.25) * cellSize * 0.93;
      canvas.drawLine(
        Offset(x, offsetHeightBadgeBackground),
        Offset(x, offsetHeightBadgeBackground + badgeHeight),
        divider,
      );
    }
    for (int row = badgePanelRows; row < grid.length; row += badgePanelRows) {
      final y = cellStartY + row * cellSize;
      canvas.drawLine(
        Offset(offsetWidthBadgeBackground, y),
        Offset(offsetWidthBadgeBackground + badgeWidth, y),
        divider,
      );
    }
    final selected = selection;
    if (selected != null) {
      final columnStep = cellSize * 0.93;
      canvas.drawRect(
        Rect.fromLTRB(
          cellStartX + selected.left * columnStep - columnStep * 0.25,
          cellStartY + selected.top * cellSize,
          cellStartX + selected.right * columnStep - columnStep * 0.25,
          cellStartY + selected.bottom * cellSize,
        ),
        Paint()
          ..color = colorSelected
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) {
    return true;
  }
}
