import 'package:badgemagic/constants.dart';

enum BadgeGroupLayout {
  horizontal,
  vertical;

  ({int rows, int columns}) frameSize(int panels) => switch (this) {
        horizontal => (
            rows: badgePanelRows,
            columns: badgePanelColumns * panels
          ),
        vertical => (rows: badgePanelRows * panels, columns: badgePanelColumns),
      };

  ({int row, int column}) panelOrigin(int panel) => switch (this) {
        horizontal => (row: 0, column: badgePanelColumns * panel),
        vertical => (row: badgePanelRows * panel, column: 0),
      };

  List<List<bool>> rearrangeFrame(
    List<List<bool>> frame, {
    required BadgeGroupLayout from,
    required int panels,
  }) {
    final size = frameSize(panels);
    return List.generate(
        size.rows,
        (row) => List.generate(size.columns, (col) {
              final panel = this == horizontal
                  ? col ~/ badgePanelColumns
                  : row ~/ badgePanelRows;
              final origin = from.panelOrigin(panel);
              return frame[origin.row + row % badgePanelRows]
                  [origin.column + col % badgePanelColumns];
            }));
  }
}
