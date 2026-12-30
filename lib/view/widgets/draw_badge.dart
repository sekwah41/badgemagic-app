import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:badgemagic/providers/draw_badge_provider.dart';
import 'package:badgemagic/view/widgets/badge_paint.dart';
import 'package:badgemagic/utils/badge_utils.dart';
import 'package:badgemagic/constants.dart';

class BMBadge extends StatefulWidget {
  final void Function(DrawBadgeProvider provider)? providerInit;
  final List<List<bool>>? badgeGrid;
  final DrawBadgeProvider? provider;
  final bool panelGaps;
  final int colorDepth;

  const BMBadge({
    super.key,
    this.providerInit,
    this.badgeGrid,
    this.provider,
    this.panelGaps = false,
    this.colorDepth = 1,
  });

  @override
  State<BMBadge> createState() => _BMBadgeState();
}

class _BMBadgeState extends State<BMBadge> {
  DrawBadgeProvider? _ownedProvider;

  DrawBadgeProvider get drawProvider => widget.provider ?? _ownedProvider!;
  final badgeUtils = BadgeUtils();
  Offset? _dragStart;
  Offset? _selectionGrab;
  Rect? _selectionBeforeDrag;

  @override
  void initState() {
    super.initState();
    if (widget.provider == null) _ownedProvider = DrawBadgeProvider();
    if (widget.providerInit != null) widget.providerInit!(drawProvider);
    if (widget.badgeGrid != null) {
      drawProvider.updateDrawViewGrid(widget.badgeGrid!);
    }
  }

  @override
  void dispose() {
    _ownedProvider?.dispose();
    super.dispose();
  }

  Size _getBadgeRenderSize() {
    final renderBox = context.findRenderObject() as RenderBox?;
    if (renderBox == null) return Size.zero;
    return renderBox.size;
  }

  Offset _getLocalPosition(Offset globalPosition) {
    final renderBox = context.findRenderObject() as RenderBox?;
    if (renderBox == null) return Offset.zero;
    return renderBox.globalToLocal(globalPosition);
  }

  ({int x, int y}) _localToGrid(Offset localPosition) {
    final size = _getBadgeRenderSize();
    if (size == Size.zero) return (x: 0, y: 0);

    MapEntry<double, double> badgeOffsetBackground = badgeUtils
        .getBadgeOffsetBackground(size);
    double offsetHeightBadgeBackground = badgeOffsetBackground.key;
    double offsetWidthBadgeBackground = badgeOffsetBackground.value;

    MapEntry<double, double> badgeSize = badgeUtils.getBadgeSize(
      offsetHeightBadgeBackground,
      offsetWidthBadgeBackground,
      size,
    );
    double badgeHeight = badgeSize.key;
    double badgeWidth = badgeSize.value;

    final gridWidth = drawProvider.cols;
    final gridHeight = drawProvider.rows;
    final virtualWidth =
        gridWidth +
        (widget.panelGaps ? 4 * ((gridWidth - 1) ~/ badgePanelColumns) : 0);
    final virtualHeight =
        gridHeight +
        (widget.panelGaps ? 4 * ((gridHeight - 1) ~/ badgePanelRows) : 0);
    final cellSize = badgeWidth / virtualWidth;

    MapEntry<double, double> cellStartCoordinate = badgeUtils
        .getCellStartCoordinate(
          offsetWidthBadgeBackground,
          offsetHeightBadgeBackground,
          badgeWidth,
          badgeHeight,
          columns: virtualWidth,
          rows: virtualHeight,
        );
    double cellStartX = cellStartCoordinate.key;
    double cellStartY = cellStartCoordinate.value;

    double relativeX = localPosition.dx - cellStartX;
    double relativeY = localPosition.dy - cellStartY;

    final virtualCol = (relativeX / (cellSize * 0.93)).floor();
    final virtualRow = (relativeY / cellSize).floor();
    int col = virtualCol;
    int row = virtualRow;
    if (widget.panelGaps) {
      col =
          (virtualCol ~/ (badgePanelColumns + 4)) * badgePanelColumns +
          (virtualCol % (badgePanelColumns + 4)).clamp(
            0,
            badgePanelColumns - 1,
          );
      row =
          (virtualRow ~/ (badgePanelRows + 4)) * badgePanelRows +
          (virtualRow % (badgePanelRows + 4)).clamp(0, badgePanelRows - 1);
    }
    col = col.clamp(0, gridWidth - 1);
    row = row.clamp(0, gridHeight - 1);

    return (x: row, y: col);
  }

  void _handleTap(TapUpDetails details) {
    final cell = _localToGrid(_getLocalPosition(details.globalPosition));
    if (drawProvider.selectedShape == DrawShape.selection) {
      final area = drawProvider.selection;
      if (drawProvider.isPlacingStamp && area != null) {
        drawProvider.moveSelection(
          cell.x - area.height.toInt() ~/ 2,
          cell.y - area.width.toInt() ~/ 2,
        );
      } else if (area?.contains(Offset(cell.y.toDouble(), cell.x.toDouble())) !=
          true) {
        drawProvider.selectPixels(cell.x, cell.y, cell.x, cell.y);
      }
      return;
    }
    drawProvider.pushToUndoStack();
    drawProvider.setCell(cell.x, cell.y, drawProvider.getIsDrawing());
  }

  void _handlePanStart(DragStartDetails details) {
    final position = _getLocalPosition(details.globalPosition);
    _dragStart = position;
    final cell = _localToGrid(position);
    final shape = drawProvider.selectedShape;
    if (shape == DrawShape.selection) {
      final area = drawProvider.selection;
      final pixel = Offset(cell.y.toDouble(), cell.x.toDouble());
      if (area != null && area.contains(pixel)) {
        _selectionBeforeDrag = area;
        _selectionGrab = pixel - area.topLeft;
      } else if (area != null && drawProvider.isPlacingStamp) {
        _selectionBeforeDrag = area;
        _selectionGrab = Offset(
          (area.width / 2).floorToDouble(),
          (area.height / 2).floorToDouble(),
        );
        drawProvider.moveSelection(
          cell.x - _selectionGrab!.dy.toInt(),
          cell.y - _selectionGrab!.dx.toInt(),
        );
      } else {
        drawProvider.selectPixels(cell.x, cell.y, cell.x, cell.y);
      }
      return;
    }

    drawProvider.pushToUndoStack();
    if (shape == DrawShape.freehand || shape == DrawShape.line) {
      drawProvider.setCell(
        cell.x,
        cell.y,
        drawProvider.getIsDrawing(),
        preview: shape == DrawShape.line,
      );
      if (shape == DrawShape.line) drawProvider.refreshPreviewGrid();
    }
  }

  void _handlePanUpdate(DragUpdateDetails details) {
    if (_dragStart == null) return;

    final localPosition = _getLocalPosition(details.globalPosition);
    final shape = drawProvider.selectedShape;

    final start = _localToGrid(_dragStart!);
    final end = _localToGrid(localPosition);

    if (shape == DrawShape.selection) {
      final grab = _selectionGrab;
      if (grab == null) {
        drawProvider.selectPixels(start.x, start.y, end.x, end.y);
      } else {
        drawProvider.moveSelection(
          end.x - grab.dy.toInt(),
          end.y - grab.dx.toInt(),
        );
      }
      return;
    }

    drawProvider.clearPreviewGrid();

    switch (shape) {
      case DrawShape.freehand:
        _drawLine(start.x, start.y, end.x, end.y, preview: false);
        _dragStart = localPosition;
        break;
      case DrawShape.line:
        _drawLine(start.x, start.y, end.x, end.y, preview: true);
        break;
      case DrawShape.square:
        int size = ((end.x - start.x).abs() + (end.y - start.y).abs()) ~/ 2;
        _drawSquare(start.x, start.y, size, preview: true);
        break;
      case DrawShape.rectangle:
        int w = (end.y - start.y).abs() ~/ 2;
        int h = (end.x - start.x).abs() ~/ 2;
        _drawRectangle(start.x, start.y, h, w, preview: true);
        break;
      case DrawShape.circle:
        int radius = ((end.x - start.x).abs() + (end.y - start.y).abs()) ~/ 2;
        _drawCircle(start.x, start.y, radius, preview: true);
        break;
      case DrawShape.triangle:
        int height = (end.x - start.x).abs();
        _drawTriangle(start.x, start.y, height, preview: true);
        break;
      case DrawShape.selection:
        break;
    }

    if (shape != DrawShape.freehand) {
      drawProvider.refreshPreviewGrid();
    }
  }

  void _handlePanEnd(DragEndDetails details) {
    final shape = drawProvider.selectedShape;
    if (_dragStart != null &&
        shape != DrawShape.freehand &&
        shape != DrawShape.selection) {
      drawProvider.commitGridUpdate();
    }
    _clearDrag();
  }

  void _handlePanCancel() {
    final originalArea = _selectionBeforeDrag;
    if (originalArea != null) {
      drawProvider.moveSelection(
        originalArea.top.toInt(),
        originalArea.left.toInt(),
      );
    }
    _clearDrag();
    drawProvider.clearPreviewGrid();
    drawProvider.refreshPreviewGrid();
  }

  void _clearDrag() {
    _dragStart = null;
    _selectionGrab = null;
    _selectionBeforeDrag = null;
  }

  void _drawLine(int r1, int c1, int r2, int c2, {bool preview = false}) {
    int dx = (c2 - c1).abs(), dy = (r2 - r1).abs();
    int sx = c1 < c2 ? 1 : -1;
    int sy = r1 < r2 ? 1 : -1;
    int err = dx - dy, x = c1, y = r1;

    while (true) {
      drawProvider.setCell(y, x, drawProvider.getIsDrawing(), preview: preview);
      if (x == c2 && y == r2) break;
      int e2 = 2 * err;
      if (e2 > -dy) {
        err -= dy;
        x += sx;
      }
      if (e2 < dx) {
        err += dx;
        y += sy;
      }
    }
  }

  void _drawSquare(int row, int col, int radius, {bool preview = false}) {
    for (int i = -radius; i <= radius; i++) {
      for (int j = -radius; j <= radius; j++) {
        drawProvider.setCell(
          row + i,
          col + j,
          drawProvider.getIsDrawing(),
          preview: preview,
        );
      }
    }
  }

  void _drawRectangle(int row, int col, int h, int w, {bool preview = false}) {
    for (int i = -h; i <= h; i++) {
      for (int j = -w; j <= w; j++) {
        drawProvider.setCell(
          row + i,
          col + j,
          drawProvider.getIsDrawing(),
          preview: preview,
        );
      }
    }
  }

  void _drawCircle(int row, int col, int radius, {bool preview = false}) {
    for (int i = -radius; i <= radius; i++) {
      for (int j = -radius; j <= radius; j++) {
        if ((i * i + j * j) <= radius * radius) {
          drawProvider.setCell(
            row + i,
            col + j,
            drawProvider.getIsDrawing(),
            preview: preview,
          );
        }
      }
    }
  }

  void _drawTriangle(int row, int col, int height, {bool preview = false}) {
    for (int i = 0; i <= height; i++) {
      for (int j = -i; j <= i; j++) {
        drawProvider.setCell(
          row + i,
          col + j,
          drawProvider.getIsDrawing(),
          preview: preview,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final aspectRatio = drawProvider.cols / drawProvider.rows;

    return ChangeNotifierProvider.value(
      value: drawProvider,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        dragStartBehavior: DragStartBehavior.down,
        onTapUp: _handleTap,
        onPanStart: _handlePanStart,
        onPanUpdate: _handlePanUpdate,
        onPanEnd: _handlePanEnd,
        onPanCancel: _handlePanCancel,
        child: AspectRatio(
          aspectRatio: widget.panelGaps
              ? (drawProvider.cols +
                        4 * ((drawProvider.cols - 1) ~/ badgePanelColumns)) /
                    (drawProvider.rows +
                        4 * ((drawProvider.rows - 1) ~/ badgePanelRows))
              : aspectRatio,
          child: Consumer<DrawBadgeProvider>(
            builder: (_, value, __) => CustomPaint(
              painter: BadgePaint.levels(
                levels: value.getVisibleLevels(),
                colorDepth: widget.colorDepth,
                selection: value.selection,
                panelGaps: widget.panelGaps,
              ),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ),
    );
  }
}
