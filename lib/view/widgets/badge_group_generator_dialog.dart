import 'dart:math' as math;

import 'package:badgemagic/l10n/app_localizations.dart';
import 'package:badgemagic/constants.dart';
import 'package:badgemagic/others/converters.dart';
import 'package:badgemagic/providers/image_converter_provider.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

enum BadgeGroupTravel { rightToLeft, leftToRight, topToBottom, bottomToTop }

class BadgeGroupGeneratorDialog extends StatefulWidget {
  const BadgeGroupGeneratorDialog({
    super.key,
    required this.rows,
    required this.columns,
    required this.clipboardChannel,
  });

  final int rows;
  final int columns;
  final MethodChannel clipboardChannel;

  @override
  State<BadgeGroupGeneratorDialog> createState() =>
      _BadgeGroupGeneratorDialogState();
}

class _BadgeGroupGeneratorDialogState extends State<BadgeGroupGeneratorDialog> {
  final _textController = TextEditingController();
  BadgeStampImage? _image;
  bool _useImage = false;
  bool _busy = false;
  double _scale = 1;
  int _frameCount = 16;
  BadgeGroupTravel _travel = BadgeGroupTravel.rightToLeft;
  String? _error;

  @override
  void dispose() {
    _textController.dispose();
    super.dispose();
  }

  Future<void> _pickImage({required bool clipboard}) async {
    try {
      final bytes = clipboard
          ? await widget.clipboardChannel.invokeMethod<Uint8List>('readImage')
          : await ImageToBadgeConverter.pickImageBytes(
              maxWidth: 2048, maxHeight: 2048);
      if (!mounted || bytes == null) return;
      final image = BadgeStampImage.decode(bytes);
      setState(() {
        _image = image;
        _useImage = true;
        _error = image == null ? 'Could not open this image.' : null;
      });
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not open this image.');
    }
  }

  Future<void> _generate() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      List<List<bool>> sprite;
      if (_useImage) {
        final image = _image;
        if (image == null) {
          setState(() => _error = 'Choose an image first.');
          return;
        }
        sprite = image.rasterize(
          maxRows: (widget.rows * _scale).round().clamp(1, widget.rows * 2),
          maxCols:
              (widget.columns * _scale).round().clamp(1, widget.columns * 2),
          invert: false,
        );
      } else {
        final text = _textController.text.trim();
        if (text.isEmpty) {
          setState(() => _error = 'Enter some text first.');
          return;
        }
        final tiles = await Converters().messageTohex(text, false);
        final wide = List.generate(widget.rows, (_) => <bool>[]);
        for (final tile in tiles) {
          if (tile.length != 22) continue;
          for (var row = 0; row < 11 && row < widget.rows; row++) {
            final byte =
                int.parse(tile.substring(row * 2, row * 2 + 2), radix: 16);
            for (var col = 0; col < 8; col++) {
              wide[row].add(((byte >> (7 - col)) & 1) != 0);
            }
          }
        }
        if (wide.isEmpty || wide.first.isEmpty) {
          setState(() => _error = 'Could not render this text.');
          return;
        }
        sprite = _scaleMatrix(wide, _scale);
      }

      if (sprite.isEmpty || sprite.first.isEmpty) {
        setState(() => _error = 'This image has no visible pixels.');
        return;
      }
      if (!mounted) return;
      Navigator.pop(context, _makeFrames(sprite));
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not generate these frames.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  List<List<List<bool>>> _makeFrames(List<List<bool>> sprite) {
    final height = sprite.length;
    final width = sprite.first.length;
    final isHorizontal = _travel == BadgeGroupTravel.rightToLeft ||
        _travel == BadgeGroupTravel.leftToRight;
    final start = isHorizontal
        ? (_travel == BadgeGroupTravel.rightToLeft ? widget.columns : -width)
        : (_travel == BadgeGroupTravel.bottomToTop ? widget.rows : -height);
    final end = isHorizontal
        ? (_travel == BadgeGroupTravel.rightToLeft ? -width : widget.columns)
        : (_travel == BadgeGroupTravel.bottomToTop ? -height : widget.rows);

    return List.generate(_frameCount, (index) {
      final progress = index / (_frameCount - 1);
      final offset = (start + (end - start) * progress).round();
      final left = isHorizontal ? offset : (widget.columns - width) ~/ 2;
      final top = isHorizontal ? (widget.rows - height) ~/ 2 : offset;
      return List.generate(
          widget.rows,
          (row) => List.generate(widget.columns, (col) {
                final sourceRow = row - top;
                final sourceCol = col - left;
                return sourceRow >= 0 &&
                    sourceRow < height &&
                    sourceCol >= 0 &&
                    sourceCol < width &&
                    sprite[sourceRow][sourceCol];
              }));
    });
  }

  List<List<bool>> _scaleMatrix(List<List<bool>> source, double scale) {
    final height = math.max(1, (source.length * scale).round());
    final width = math.max(1, (source.first.length * scale).round());
    return List.generate(
        height,
        (row) => List.generate(width, (col) {
              final sourceRow =
                  (row / scale).floor().clamp(0, source.length - 1);
              final sourceCol =
                  (col / scale).floor().clamp(0, source.first.length - 1);
              return source[sourceRow][sourceCol];
            }));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return AlertDialog(
      scrollable: true,
      title: const Text('Generate moving frames'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('Text')),
                ButtonSegment(value: true, label: Text('Image')),
              ],
              selected: {_useImage},
              onSelectionChanged: (value) =>
                  setState(() => _useImage = value.first),
            ),
            const SizedBox(height: 12),
            if (_useImage) ...[
              Wrap(spacing: 8, children: [
                OutlinedButton.icon(
                  onPressed: _busy ? null : () => _pickImage(clipboard: false),
                  icon: const Icon(Icons.photo_outlined),
                  label: Text(l10n.groupStampFromPhotos),
                ),
                if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS)
                  IconButton(
                    tooltip: l10n.groupPasteImage,
                    onPressed: _busy ? null : () => _pickImage(clipboard: true),
                    icon: const Icon(Icons.content_paste),
                  ),
              ]),
              Text(_image == null ? 'No image selected' : 'Image selected'),
            ] else
              TextField(
                controller: _textController,
                autofocus: true,
                maxLines: 2,
                decoration: const InputDecoration(
                  labelText: 'Text',
                  hintText: 'Type text to scroll across the badges',
                ),
              ),
            const SizedBox(height: 12),
            Text('Scale  ${(_scale * 100).round()}%'),
            Slider(
              value: _scale,
              min: 0.25,
              max: 2,
              divisions: 14,
              onChanged:
                  _busy ? null : (value) => setState(() => _scale = value),
            ),
            DropdownButtonFormField<BadgeGroupTravel>(
              initialValue: _travel,
              decoration: const InputDecoration(labelText: 'Travel direction'),
              items: const [
                DropdownMenuItem(
                    value: BadgeGroupTravel.rightToLeft,
                    child: Text('Right to left')),
                DropdownMenuItem(
                    value: BadgeGroupTravel.leftToRight,
                    child: Text('Left to right')),
                DropdownMenuItem(
                    value: BadgeGroupTravel.topToBottom,
                    child: Text('Top to bottom')),
                DropdownMenuItem(
                    value: BadgeGroupTravel.bottomToTop,
                    child: Text('Bottom to top')),
              ],
              onChanged: _busy
                  ? null
                  : (value) {
                      if (value != null) setState(() => _travel = value);
                    },
            ),
            const SizedBox(height: 8),
            Row(children: [
              const Expanded(child: Text('Generated frames')),
              DropdownButton<int>(
                value: _frameCount,
                items: const [8, 12, 16, 20, 24, 32]
                    .map((count) =>
                        DropdownMenuItem(value: count, child: Text('$count')))
                    .toList(),
                onChanged: _busy
                    ? null
                    : (value) {
                        if (value != null) setState(() => _frameCount = value);
                      },
              ),
            ]),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_error!, style: TextStyle(color: colorError)),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: Text(l10n.cancel),
        ),
        FilledButton.icon(
          onPressed: _busy ? null : _generate,
          icon: _busy
              ? const SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.auto_awesome),
          label: const Text('Generate frames'),
        ),
      ],
    );
  }
}
