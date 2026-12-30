import 'dart:convert';

import 'package:badgemagic/models/badge_group_layout.dart';

int badgeMaxLevel(int colorDepth) => (1 << colorDepth) - 1;

/// Convert between JSON levels and the editor's internal 0–7 range.
int badgeEditorLevel(int level, int colorDepth) =>
    (level * 7 + badgeMaxLevel(colorDepth) ~/ 2) ~/ badgeMaxLevel(colorDepth);

int badgePixelLevel(int editorLevel, int colorDepth) =>
    (editorLevel * badgeMaxLevel(colorDepth) + 3) ~/ 7;

/// Portable group animation format, version 1. Also accepts existing drafts.
class BadgeGroupDocument {
  final int panels;
  final BadgeGroupLayout layout;
  final int frameMs;
  final int colorDepth;
  final List<String> frames;

  const BadgeGroupDocument({
    required this.panels,
    required this.layout,
    required this.frameMs,
    this.colorDepth = 1,
    required this.frames,
  });

  factory BadgeGroupDocument.parse(String source) {
    final value = jsonDecode(source);
    if (value is! Map<String, dynamic> ||
        (value.containsKey('version') && value['version'] != 1) ||
        (value.containsKey('format') &&
            value['format'] != 'badgemagic-group-animation') ||
        value['panels'] is! int ||
        ![2, 3, 4].contains(value['panels']) ||
        !['horizontal', 'vertical'].contains(value['layout']) ||
        (value['frameMs'] is! int ||
            (value['frameMs'] as int) < 20 ||
            (value['frameMs'] as int) > 10000) ||
        value['frames'] is! List ||
        (value['frames'] as List).isEmpty) {
      throw const FormatException('Invalid group animation metadata');
    }
    final colorDepth =
        value.containsKey('colorDepth') ? value['colorDepth'] : 1;
    if (colorDepth is! int || colorDepth < 1 || colorDepth > 3) {
      throw const FormatException('Color depth must be 1, 2 or 3');
    }
    final panels = value['panels'] as int;
    final layout = value['layout'] == 'vertical'
        ? BadgeGroupLayout.vertical
        : BadgeGroupLayout.horizontal;
    final size = layout.frameSize(panels);
    final rawFrames = value['frames'] as List;
    final pixels = RegExp('^[0-${badgeMaxLevel(colorDepth)}]+\$');
    if (rawFrames.any(
      (frame) =>
          frame is! String ||
          frame.length != size.rows * size.columns ||
          !pixels.hasMatch(frame),
    )) {
      throw const FormatException('Invalid group animation frame');
    }
    return BadgeGroupDocument(
      panels: panels,
      layout: layout,
      frameMs: value['frameMs'] as int,
      colorDepth: colorDepth,
      frames: rawFrames.cast<String>(),
    );
  }

  List<List<List<bool>>> get grids {
    final size = layout.frameSize(panels);
    return [
      for (final frame in frames)
        List.generate(
          size.rows,
          (row) => List.generate(
            size.columns,
            (col) => frame[row * size.columns + col] != '0',
          ),
        ),
    ];
  }

  List<List<List<int>>> get levels {
    final size = layout.frameSize(panels);
    return [
      for (final frame in frames)
        List.generate(
            size.rows,
            (row) => List.generate(
                  size.columns,
                  (col) => badgeEditorLevel(
                      frame.codeUnitAt(row * size.columns + col) - 48,
                      colorDepth),
                )),
    ];
  }
}
