import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:badgemagic/badge_animation/ani_left.dart';
import 'package:badgemagic/badge_animation/animation_abstract.dart';
import 'package:badgemagic/constants.dart';

enum DrawShape {
  freehand,
  line,
  square,
  rectangle,
  circle,
  triangle,
  selection
}

class DrawBadgeProvider extends ChangeNotifier {
  final int rows;
  final int cols;

  late List<List<int>> _drawViewGrid;
  late final List<List<int?>> _previewGrid;
  final List<List<List<int>>> _undoStack = [];
  final List<List<List<int>>> _redoStack = [];
  Rect? _selection;
  _FloatingPixels? _floating;

  bool isDrawing = true;
  int inkLevel = 7;
  DrawShape _selectedShape = DrawShape.freehand;
  BadgeAnimation currentAnimation = LeftAnimation();

  DrawBadgeProvider({
    this.rows = badgePanelRows,
    this.cols = badgePanelColumns,
    List<List<bool>>? grid,
    List<List<int>>? levels,
  }) {
    _drawViewGrid =
        _fitGrid(levels ?? (grid == null ? const [] : _binaryLevels(grid)));
    _previewGrid = List.generate(rows, (_) => List.filled(cols, null));
  }

  List<List<bool>> snapshot() => _binaryGrid(_drawViewGrid);
  List<List<int>> snapshotLevels() => _copyGrid(_drawViewGrid);

  static List<List<int>> _binaryLevels(List<List<bool>> grid) =>
      grid.map((row) => row.map((on) => on ? 7 : 0).toList()).toList();

  static List<List<bool>> _binaryGrid(List<List<int>> levels) =>
      levels.map((row) => row.map((level) => level != 0).toList()).toList();

  List<List<int>> _fitGrid(List<List<int>> grid) => List.generate(
        rows,
        (row) => List.generate(
          cols,
          (col) =>
              row < grid.length && col < grid[row].length ? grid[row][col] : 0,
        ),
      );

  List<List<bool>> getDrawViewGrid() => _binaryGrid(getVisibleLevels());

  List<List<int>> getVisibleLevels() {
    return List.generate(
      rows,
      (i) => List.generate(
        cols,
        (j) {
          final preview = _previewGrid[i][j];
          return preview ?? _visiblePixel(i, j);
        },
      ),
    );
  }

  DrawShape get selectedShape => _selectedShape;
  bool getIsDrawing() => isDrawing;
  bool get canUndo => _floating != null || _undoStack.isNotEmpty;
  bool get canRedo => _floating == null && _redoStack.isNotEmpty;
  Rect? get selection => _selection;
  bool get hasFloatingSelection => _floating != null;
  bool get isPlacingStamp => _floating != null && _floating!.source == null;

  void selectPixels(int startRow, int startCol, int endRow, int endCol) {
    applySelection(notify: false);
    _selection = Rect.fromLTRB(
      math.min(startCol, endCol).clamp(0, cols - 1).toDouble(),
      math.min(startRow, endRow).clamp(0, rows - 1).toDouble(),
      (math.max(startCol, endCol).clamp(0, cols - 1) + 1).toDouble(),
      (math.max(startRow, endRow).clamp(0, rows - 1) + 1).toDouble(),
    );
    notifyListeners();
  }

  List<List<bool>>? copySelection() {
    final levels = copyLevelSelection();
    return levels == null ? null : _binaryGrid(levels);
  }

  List<List<int>>? copyLevelSelection() {
    final area = _selection;
    if (area == null) return null;
    final floating = _floating;
    if (floating != null) return _copyGrid(floating.pixels);
    return [
      for (var row = area.top.toInt(); row < area.bottom; row++)
        _drawViewGrid[row].sublist(area.left.toInt(), area.right.toInt()),
    ];
  }

  bool placeStamp(List<List<bool>> pixels) =>
      placeLevelStamp(_binaryLevels(pixels));

  bool placeLevelStamp(List<List<int>> pixels) {
    if (pixels.isEmpty || pixels.first.isEmpty) return false;
    final height = pixels.length;
    final width = pixels.first.length;
    if (height > rows ||
        width > cols ||
        pixels.any((row) => row.length != width)) {
      return false;
    }
    applySelection(notify: false);
    _floating = _FloatingPixels(_copyGrid(pixels));
    _selection = _positionedArea(
        (rows - height) ~/ 2, (cols - width) ~/ 2, height, width);
    notifyListeners();
    return true;
  }

  void moveSelection(int row, int col) {
    final area = _selection;
    if (area == null) return;
    final next =
        _positionedArea(row, col, area.height.toInt(), area.width.toInt());
    if (next == area) return;
    _floating ??= _FloatingPixels(copyLevelSelection()!, source: area);
    _selection = next;
    notifyListeners();
  }

  bool rotateSelection({required bool clockwise}) {
    final area = _selection;
    if (area == null) return false;
    final height = area.height.toInt();
    final width = area.width.toInt();
    if (width > rows || height > cols) return false;

    final pixels = _floating?.pixels ?? copyLevelSelection()!;
    final source = _floating == null ? area : _floating!.source;
    final rotated = List.generate(
        width,
        (row) => List.generate(height, (col) {
              return clockwise
                  ? pixels[height - 1 - col][row]
                  : pixels[col][width - 1 - row];
            }));
    _floating = _FloatingPixels(rotated, source: source);
    _selection = _positionedArea(
      area.top.toInt() + (height - width) ~/ 2,
      area.left.toInt() + (width - height) ~/ 2,
      width,
      height,
    );
    notifyListeners();
    return true;
  }

  void applySelection({bool clear = false, bool notify = true}) {
    if (_floating == null && (!clear || _selection == null)) return;
    if (_floating != null) {
      _pushToUndoStack();
      _drawViewGrid = List.generate(
          rows, (row) => List.generate(cols, (col) => _visiblePixel(row, col)));
      _floating = null;
    }
    if (clear) _selection = null;
    if (notify) notifyListeners();
  }

  void cancelSelection() {
    _selection = null;
    _floating = null;
    notifyListeners();
  }

  Rect _positionedArea(int row, int col, int height, int width) =>
      Rect.fromLTWH(
        col.clamp(0, cols - width).toDouble(),
        row.clamp(0, rows - height).toDouble(),
        width.toDouble(),
        height.toDouble(),
      );

  int _visiblePixel(int row, int col) {
    final floating = _floating;
    if (floating == null) return _drawViewGrid[row][col];
    final cell = Offset(col.toDouble(), row.toDouble());
    final area = _selection!;
    if (area.contains(cell) &&
        floating.pixels[row - area.top.toInt()][col - area.left.toInt()] != 0) {
      return floating.pixels[row - area.top.toInt()][col - area.left.toInt()];
    }
    return floating.source?.contains(cell) == true
        ? 0
        : _drawViewGrid[row][col];
  }

  void toggleIsDrawing(bool drawing) {
    isDrawing = drawing;
    notifyListeners();
  }

  void setShape(DrawShape shape) {
    _selectedShape = shape;
    notifyListeners();
  }

  void setCell(int row, int col, bool value, {bool preview = false}) {
    if (row >= 0 && row < rows && col >= 0 && col < cols) {
      if (preview) {
        _previewGrid[row][col] = value ? inkLevel : 0;
      } else {
        _drawViewGrid[row][col] = value ? inkLevel : 0;
        notifyListeners();
      }
    }
  }

  void refreshPreviewGrid() {
    notifyListeners();
  }

  void clearPreviewGrid() {
    for (int i = 0; i < rows; i++) {
      for (int j = 0; j < cols; j++) {
        _previewGrid[i][j] = null;
      }
    }
  }

  void commitGridUpdate() {
    for (int i = 0; i < rows; i++) {
      for (int j = 0; j < cols; j++) {
        if (_previewGrid[i][j] != null) {
          _drawViewGrid[i][j] = _previewGrid[i][j]!;
        }
      }
    }

    clearPreviewGrid();
    notifyListeners();
  }

  void resetDrawViewGrid() {
    applySelection(clear: true, notify: false);
    _pushToUndoStack();
    _drawViewGrid = List.generate(rows, (_) => List.filled(cols, 0));
    notifyListeners();
  }

  void updateDrawViewGrid(List<List<bool>> badgeData) {
    _pushToUndoStack();
    _drawViewGrid = _fitGrid(_binaryLevels(badgeData));
    notifyListeners();
  }

  GridPosition getGridPosition(Offset position, double cellSize) {
    final row = (position.dy / cellSize).floor();
    final col = (position.dx / cellSize).floor();
    return GridPosition(row, col);
  }

  void _pushToUndoStack() {
    _undoStack.add(_copyGrid(_drawViewGrid));
    _redoStack.clear();
  }

  void pushToUndoStack() {
    _pushToUndoStack();
  }

  void undo() {
    if (_floating != null) {
      cancelSelection();
      return;
    }
    if (_undoStack.isNotEmpty) {
      _selection = null;
      _redoStack.add(_copyGrid(_drawViewGrid));
      _drawViewGrid = _undoStack.removeLast();
      notifyListeners();
    }
  }

  void redo() {
    if (canRedo) {
      _selection = null;
      _undoStack.add(_copyGrid(_drawViewGrid));
      _drawViewGrid = _redoStack.removeLast();
      notifyListeners();
    }
  }

  List<List<int>> _copyGrid(List<List<int>> grid) {
    return grid.map((row) => List<int>.from(row)).toList();
  }
}

class _FloatingPixels {
  final List<List<int>> pixels;
  final Rect? source;

  const _FloatingPixels(this.pixels, {this.source});
}

class GridPosition {
  final int x;
  final int y;

  GridPosition(this.x, this.y);
}
