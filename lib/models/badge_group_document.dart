import 'dart:convert';

import 'package:badgemagic/models/badge_group_layout.dart';

/// Portable group animation format, version 1. Also accepts existing drafts.
class BadgeGroupDocument {
  final int panels;
  final BadgeGroupLayout layout;
  final int frameMs;
  final List<String> frames;

  const BadgeGroupDocument({
    required this.panels,
    required this.layout,
    required this.frameMs,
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
    final panels = value['panels'] as int;
    final layout = value['layout'] == 'vertical'
        ? BadgeGroupLayout.vertical
        : BadgeGroupLayout.horizontal;
    final size = layout.frameSize(panels);
    final rawFrames = value['frames'] as List;
    final pixels = RegExp(r'^[01]+$');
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
            (col) => frame[row * size.columns + col] == '1',
          ),
        ),
    ];
  }
}
