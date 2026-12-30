import 'dart:math' as math;

import 'package:badgemagic/constants.dart';
import 'package:badgemagic/models/badge_group_document.dart';
import 'package:badgemagic/theme/app_radius.dart';
import 'package:badgemagic/utils/badge_utils.dart';
import 'package:material_ui/material_ui.dart';

class BadgePaint extends CustomPainter {
  BadgeUtils badgeUtils = BadgeUtils();
  final List<List<int>> levels;
  final int colorDepth;
  final Rect? selection;
  final bool panelGaps;

  BadgePaint({
    required List<List<bool>> grid,
    this.selection,
    this.panelGaps = false,
  })  : colorDepth = 1,
        levels =
            grid.map((row) => row.map((on) => on ? 7 : 0).toList()).toList();

  BadgePaint.levels({
    required this.levels,
    required this.colorDepth,
    this.selection,
    this.panelGaps = false,
  });

  @override
  void paint(Canvas canvas, Size size) {
    MapEntry<double, double> badgeOffsetBackground =
        badgeUtils.getBadgeOffsetBackground(size);
    double offsetHeightBadgeBackground = badgeOffsetBackground.key;
    double offsetWidthBadgeBackground = badgeOffsetBackground.value;

    MapEntry<double, double> badgeSize = badgeUtils.getBadgeSize(
      offsetHeightBadgeBackground,
      offsetWidthBadgeBackground,
      size,
    );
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

    final columns = levels.first.length;
    final horizontalGaps = panelGaps ? (columns - 1) ~/ badgePanelColumns : 0;
    final verticalGaps = panelGaps ? (levels.length - 1) ~/ badgePanelRows : 0;
    final virtualColumns = columns + 4 * horizontalGaps;
    final virtualRows = levels.length + 4 * verticalGaps;
    final cellSize = badgeWidth / virtualColumns;

    MapEntry<double, double> cellStartCoordinate =
        badgeUtils.getCellStartCoordinate(
      offsetWidthBadgeBackground,
      offsetHeightBadgeBackground,
      badgeWidth,
      badgeHeight,
      columns: virtualColumns,
      rows: virtualRows,
    );
    double cellStartX = cellStartCoordinate.key;
    double cellStartY = cellStartCoordinate.value;
    final maxLevel = badgeMaxLevel(colorDepth);
    final shades = List.generate(
      maxLevel + 1,
      (level) => Paint()
        ..color = Color.lerp(
          Colors.grey.shade900,
          Colors.red,
          (level / maxLevel) * (level / maxLevel),
        )!,
    );
    for (int row = 0; row < levels.length; row++) {
      for (int col = 0; col < levels[row].length; col++) {
        var cellStartRow = cellStartY +
            (row + (panelGaps ? 4 * (row ~/ badgePanelRows) : 0)) * cellSize;
        var cellStartCol = cellStartX +
            (col + (panelGaps ? 4 * (col ~/ badgePanelColumns) : 0)) *
                (cellSize * 0.93);

        final level = badgePixelLevel(levels[row][col], colorDepth);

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

        canvas.drawRect(cellRect, shades[level]);
        canvas.restore();
      }
    }

    if (!panelGaps) {
      final divider = Paint()
        ..color = Colors.white38
        ..strokeWidth = 1;
      for (int col = badgePanelColumns;
          col < columns;
          col += badgePanelColumns) {
        final x = cellStartX + (col - 0.25) * cellSize * 0.93;
        canvas.drawLine(
          Offset(x, offsetHeightBadgeBackground),
          Offset(x, offsetHeightBadgeBackground + badgeHeight),
          divider,
        );
      }
      for (int row = badgePanelRows;
          row < levels.length;
          row += badgePanelRows) {
        final y = cellStartY + row * cellSize;
        canvas.drawLine(
          Offset(offsetWidthBadgeBackground, y),
          Offset(offsetWidthBadgeBackground + badgeWidth, y),
          divider,
        );
      }
    }
    final selected = selection;
    if (selected != null) {
      final columnStep = cellSize * 0.93;
      canvas.drawRect(
        Rect.fromLTRB(
          cellStartX +
              (selected.left +
                      (panelGaps
                          ? 4 * (selected.left.toInt() ~/ badgePanelColumns)
                          : 0)) *
                  columnStep -
              columnStep * 0.25,
          cellStartY +
              (selected.top +
                      (panelGaps
                          ? 4 * (selected.top.toInt() ~/ badgePanelRows)
                          : 0)) *
                  cellSize,
          cellStartX +
              (selected.right +
                      (panelGaps
                          ? 4 *
                              ((selected.right.toInt() - 1) ~/
                                  badgePanelColumns)
                          : 0)) *
                  columnStep -
              columnStep * 0.25,
          cellStartY +
              (selected.bottom +
                      (panelGaps
                          ? 4 *
                              ((selected.bottom.toInt() - 1) ~/ badgePanelRows)
                          : 0)) *
                  cellSize,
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
