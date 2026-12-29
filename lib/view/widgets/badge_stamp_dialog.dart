import 'package:badgemagic/l10n/app_localizations.dart';
import 'package:badgemagic/providers/image_converter_provider.dart';
import 'package:badgemagic/view/widgets/badge_paint.dart';
import 'package:material_ui/material_ui.dart';

class BadgeStampDialog extends StatefulWidget {
  const BadgeStampDialog({
    super.key,
    required this.image,
    required this.rows,
    required this.columns,
  });

  final BadgeStampImage image;
  final int rows;
  final int columns;

  @override
  State<BadgeStampDialog> createState() => _BadgeStampDialogState();
}

class _BadgeStampDialogState extends State<BadgeStampDialog> {
  double _size = 0.65;
  bool _invert = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final pixels = widget.image.rasterize(
      maxRows: (widget.rows * _size).round().clamp(1, widget.rows),
      maxCols: (widget.columns * _size).round().clamp(1, widget.columns),
      invert: _invert,
    );
    final hasInk = pixels.any((row) => row.contains(true));

    return AlertDialog(
      scrollable: true,
      title: Text(l10n.groupStampImage),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: 92,
              child: Center(
                child: AspectRatio(
                  aspectRatio: pixels.first.length / pixels.length,
                  child: CustomPaint(painter: BadgePaint(grid: pixels)),
                ),
              ),
            ),
            Text(l10n.groupStampSize(pixels.first.length, pixels.length)),
            Slider(
              value: _size,
              min: 0.05,
              onChanged: (size) => setState(() => _size = size),
            ),
            SwitchListTile(
              value: _invert,
              contentPadding: EdgeInsets.zero,
              title: Text(l10n.groupInvertStamp),
              onChanged: (invert) => setState(() => _invert = invert),
            ),
            if (!hasInk) Text(l10n.groupEmptyStamp),
          ],
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context), child: Text(l10n.cancel)),
        FilledButton(
          onPressed: hasInk ? () => Navigator.pop(context, pixels) : null,
          child: Text(l10n.groupAddStamp),
        ),
      ],
    );
  }
}
