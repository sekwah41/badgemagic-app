import 'dart:async';
import 'dart:convert';

import 'package:badgemagic/communication/badge_group_playback.dart';
import 'package:badgemagic/communication/badge_group_upload.dart';
import 'package:badgemagic/constants.dart';
import 'package:badgemagic/l10n/app_localizations.dart';
import 'package:badgemagic/models/badge_group_layout.dart';
import 'package:badgemagic/models/badge_group_device.dart';
import 'package:badgemagic/models/badge_group_document.dart';
import 'package:file_picker/file_picker.dart';
import 'package:badgemagic/others/app_logger.dart';
import 'package:badgemagic/providers/animation_badge_provider.dart';
import 'package:badgemagic/providers/draw_badge_provider.dart';
import 'package:badgemagic/providers/image_converter_provider.dart';
import 'package:badgemagic/view/widgets/badge_group_picker.dart';
import 'package:badgemagic/view/widgets/badge_group_generator_dialog.dart';
import 'package:badgemagic/view/widgets/badge_paint.dart';
import 'package:badgemagic/view/widgets/badge_stamp_dialog.dart';
import 'package:badgemagic/view/widgets/common_scaffold_widget.dart';
import 'package:badgemagic/view/widgets/draw_badge.dart';
import 'package:badgemagic/view/widgets/badge_usb_upload_dialog.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class BadgeGroupScreen extends StatefulWidget {
  const BadgeGroupScreen({super.key});

  @override
  State<BadgeGroupScreen> createState() => _BadgeGroupScreenState();
}

enum _FrameAction { duplicate, moveEarlier, moveLater, delete }

enum _StampSource { photos, clipboard, pixels }

class _BadgeGroupScreenState extends State<BadgeGroupScreen>
    with WidgetsBindingObserver {
  static const _draftKey = 'badge_group_animation_draft';
  static const _panelCounts = [2, 3, 4];
  static const _frameChipWidth = 56.0;
  static const _imageClipboard = MethodChannel(
    'org.fossasia.badgemagic/image_clipboard',
  );

  final _frames = <DrawBadgeProvider>[];
  final _timeline = ScrollController();
  final _durationController = TextEditingController(text: '200');
  final _durationFocus = FocusNode();
  var _panelCount = 2;
  var _layout = BadgeGroupLayout.horizontal;
  var _frameMs = 200;
  var _colorDepth = 1;
  var _inkLevel = 1;
  var _selected = 0;
  var _drawing = true;
  var _shape = DrawShape.freehand;
  var _loading = true;
  var _stopping = false;
  int? _playingFrame;
  Timer? _previewTimer;
  Timer? _saveTimer;
  BadgeGroupPlayback? _playback;
  BadgeGroupUpload? _upload;
  double _uploadProgress = 0;
  bool _parallelUpload = true;
  bool _usbUpload = false;

  bool get _supportsUsbUpload => !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android);
  List<List<int>>? _copiedPixels;

  bool get _playing =>
      _previewTimer != null || _playback != null || _upload != null;
  DrawBadgeProvider get _currentFrame => _frames[_selected];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _durationFocus.addListener(() {
      if (!_durationFocus.hasFocus) _commitDuration();
    });
    SystemChrome.setPreferredOrientations([]);
    unawaited(_loadDraft());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _previewTimer?.cancel();
    _playback?.stop();
    if (_frames.isNotEmpty && _currentFrame.hasFloatingSelection) {
      _currentFrame.applySelection(notify: false);
      _scheduleSave();
    }
    _saveDraft();
    _durationFocus.dispose();
    _durationController.dispose();
    _timeline.dispose();
    for (final frame in _frames) {
      frame.dispose();
    }
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
    ]);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _saveDraft();
      if (_playing) _stopPlayback();
    }
  }

  DrawBadgeProvider _newFrame([List<List<int>>? levels]) {
    final size = _layout.frameSize(_panelCount);
    return DrawBadgeProvider(
      rows: size.rows,
      cols: size.columns,
      levels: levels,
    )
      ..inkLevel = badgeEditorLevel(_inkLevel, _colorDepth)
      ..toggleIsDrawing(_drawing)
      ..setShape(_shape)
      ..addListener(_scheduleSave);
  }

  Future<void> _loadDraft() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      final stored = prefs.getString(_draftKey);
      if (stored != null) {
        final document = BadgeGroupDocument.parse(stored);
        _panelCount = document.panels;
        _layout = document.layout;
        _frameMs = document.frameMs;
        _durationController.text = _frameMs.toString();
        _colorDepth = document.colorDepth;
        _inkLevel = badgeMaxLevel(_colorDepth);
        _frames.addAll(document.levels.map(_newFrame));
      }
    } catch (error) {
      logger.w('Could not read the badge animation draft: $error');
    }
    if (!mounted) return;
    if (_frames.isEmpty) _frames.add(_newFrame());
    setState(() => _loading = false);
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 350), _saveDraft);
  }

  void _saveDraft() {
    if (_saveTimer == null) return;
    _saveTimer!.cancel();
    _saveTimer = null;
    final draft = jsonEncode({
      'panels': _panelCount,
      'layout': _layout.name,
      'frameMs': _frameMs,
      'colorDepth': _colorDepth,
      'frames': [
        for (final frame in _frames)
          frame
              .snapshotLevels()
              .expand((row) => row)
              .map((pixel) => badgePixelLevel(pixel, _colorDepth))
              .join(),
      ],
    });
    unawaited(_writeDraft(draft));
  }

  Future<void> _writeDraft(String draft) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setString(_draftKey, draft)) {
        throw StateError('Could not write animation draft');
      }
    } catch (error) {
      logger.w('Could not save the badge animation draft: $error');
      if (mounted) {
        _showMessage(AppLocalizations.of(context)!.groupDraftSaveFailed);
      }
    }
  }

  Future<void> _importAnimation() async {
    try {
      final files = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json'],
      );
      if (!mounted || files.isEmpty) return;
      final bytes = await files.first.readAsBytes();
      if (!mounted) return;
      final document = BadgeGroupDocument.parse(utf8.decode(bytes));
      final confirm = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Replace current animation?'),
          content: const Text(
            'Importing replaces the current multi-badge draft.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Import'),
            ),
          ],
        ),
      );
      if (!mounted || confirm != true) return;
      setState(() {
        _panelCount = document.panels;
        _layout = document.layout;
        _frameMs = document.frameMs;
        _durationController.text = document.frameMs.toString();
        _selected = 0;
        _colorDepth = document.colorDepth;
        _inkLevel = badgeMaxLevel(_colorDepth);
        _replaceFrames(document.levels);
      });
      _scheduleSave();
      _showMessage('Animation imported');
    } catch (error) {
      logger.w('Could not import group animation: $error');
      if (mounted) {
        _showMessage('Could not import animation. Check the JSON format.');
      }
    }
  }

  void _commitDuration() {
    final entered = int.tryParse(_durationController.text);
    final duration = entered == null ? _frameMs : entered.clamp(20, 10000);
    _durationController.text = duration.toString();
    if (duration != _frameMs) {
      setState(() => _frameMs = duration);
      _scheduleSave();
    }
  }

  Future<void> _changePanelCount(int count) async {
    if (count == _panelCount) return;
    _currentFrame.applySelection(clear: true);
    final grids = _frames.map((frame) => frame.snapshotLevels()).toList();
    final size = _layout.frameSize(count);
    final willCrop = grids.any(
      (grid) =>
          grid.skip(size.rows).any((row) => row.any((value) => value != 0)) ||
          grid.any((row) => row.skip(size.columns).any((value) => value != 0)),
    );
    if (willCrop) {
      final l10n = AppLocalizations.of(context)!;
      final confirm = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(l10n.groupRemovePanels),
          content: Text(l10n.groupCropConfirmation),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(l10n.delete),
            ),
          ],
        ),
      );
      if (!mounted || confirm != true) return;
    }
    setState(() {
      _panelCount = count;
      _replaceFrames(grids);
    });
    _scheduleSave();
  }

  void _changeLayout(BadgeGroupLayout layout) {
    if (layout == _layout) return;
    _currentFrame.applySelection(clear: true);
    final grids = _frames
        .map(
          (frame) => layout.rearrangeFrame(
            frame.snapshotLevels(),
            from: _layout,
            panels: _panelCount,
          ),
        )
        .toList();
    setState(() {
      _layout = layout;
      _replaceFrames(grids);
    });
    _scheduleSave();
  }

  void _replaceFrames(List<List<List<int>>> grids) {
    for (final frame in _frames) {
      frame.dispose();
    }
    _frames
      ..clear()
      ..addAll(grids.map(_newFrame));
  }

  void _chooseFrame(int index) {
    if (_selected == index) return;
    _currentFrame.applySelection(clear: true);
    setState(() {
      _selected = index;
      _syncDrawingTool();
    });
  }

  void _insertFrame({bool duplicate = false}) {
    final selectedPixels = duplicate ? _currentFrame.selection : null;
    _currentFrame.applySelection(clear: true);
    setState(() {
      _frames.insert(
        _selected + 1,
        _newFrame(duplicate ? _currentFrame.snapshotLevels() : null),
      );
      _selected++;
      if (selectedPixels != null) {
        _currentFrame.selectPixels(
          selectedPixels.top.toInt(),
          selectedPixels.left.toInt(),
          selectedPixels.bottom.toInt() - 1,
          selectedPixels.right.toInt() - 1,
        );
      }
    });
    _scheduleSave();
    _revealFrame();
  }

  void _revealFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_timeline.hasClients) return;
      final position = _timeline.position;
      final start = _selected * _frameChipWidth;
      final end = start + _frameChipWidth;
      if (start >= position.pixels &&
          end <= position.pixels + position.viewportDimension) {
        return;
      }
      unawaited(
        _timeline.animateTo(
          start.clamp(0, position.maxScrollExtent).toDouble(),
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        ),
      );
    });
  }

  void _editFrame(_FrameAction action) {
    if (action == _FrameAction.duplicate) {
      _insertFrame(duplicate: true);
      return;
    }
    _currentFrame.applySelection(clear: true);
    setState(() {
      final current = _frames.removeAt(_selected);
      switch (action) {
        case _FrameAction.delete:
          current.dispose();
          _selected = _selected.clamp(0, _frames.length - 1);
          _syncDrawingTool();
        case _FrameAction.moveEarlier:
          _frames.insert(--_selected, current);
        case _FrameAction.moveLater:
          _frames.insert(++_selected, current);
        case _FrameAction.duplicate:
          break;
      }
    });
    _scheduleSave();
    _revealFrame();
  }

  void _setTool(DrawShape shape, {bool drawing = true}) {
    if (_shape == shape && _drawing == drawing) return;
    _currentFrame.applySelection(clear: true);
    setState(() {
      _shape = shape;
      _drawing = drawing;
      _syncDrawingTool();
    });
  }

  void _syncDrawingTool() {
    _currentFrame
      ..setShape(_shape)
      ..toggleIsDrawing(_drawing);
  }

  static List<List<int>> _binaryLevels(List<List<bool>> pixels) =>
      pixels.map((row) => row.map((on) => on ? 7 : 0).toList()).toList();

  void _setInkLevel(int level) {
    _inkLevel = level;
    for (final frame in _frames) {
      frame.inkLevel = badgeEditorLevel(level, _colorDepth);
    }
  }

  void _rotateSelection({required bool clockwise}) {
    if (!_currentFrame.rotateSelection(clockwise: clockwise)) {
      _showMessage(AppLocalizations.of(context)!.groupSelectionTooLarge);
    }
  }

  void _copyPixels() {
    final copy = _currentFrame.copyLevelSelection();
    if (copy == null) return;
    setState(() => _copiedPixels = copy);
    _showMessage(AppLocalizations.of(context)!.groupPixelsCopied);
  }

  void _placeStamp(List<List<int>> pixels) {
    _setTool(DrawShape.selection);
    if (!_currentFrame.placeLevelStamp(pixels)) {
      _showMessage(AppLocalizations.of(context)!.groupStampTooLarge);
    }
  }

  Future<void> _chooseStamp(_StampSource source) async {
    if (source == _StampSource.pixels) {
      final pixels = _copiedPixels;
      if (pixels != null) _placeStamp(pixels);
      return;
    }

    final frame = _currentFrame;
    final l10n = AppLocalizations.of(context)!;
    try {
      final bytes = switch (source) {
        _StampSource.photos => await ImageToBadgeConverter.pickImageBytes(
            maxWidth: 1024,
            maxHeight: 1024,
          ),
        _StampSource.clipboard => await _imageClipboard.invokeMethod<Uint8List>(
            'readImage',
          ),
        _StampSource.pixels => null,
      };
      if (!mounted || frame != _currentFrame || _playing) return;
      if (bytes == null) {
        if (source == _StampSource.clipboard) {
          _showMessage(l10n.groupNoClipboardImage);
        }
        return;
      }

      final image = BadgeStampImage.decode(bytes);
      if (image == null) {
        _showMessage(l10n.groupImageReadFailed);
        return;
      }
      final pixels = await showDialog<List<List<bool>>>(
        context: context,
        builder: (context) => BadgeStampDialog(
          image: image,
          rows: frame.rows,
          columns: frame.cols,
        ),
      );
      if (mounted && frame == _currentFrame && !_playing && pixels != null) {
        _placeStamp(_binaryLevels(pixels));
      }
    } catch (error) {
      logger.w('Could not load a badge stamp: $error');
      if (mounted) _showMessage(l10n.groupImageReadFailed);
    }
  }

  Future<void> _generateMovingFrames() async {
    final size = _layout.frameSize(_panelCount);
    final frames = await showDialog<List<List<List<bool>>>>(
      context: context,
      builder: (context) => BadgeGroupGeneratorDialog(
        rows: size.rows,
        columns: size.columns,
        clipboardChannel: _imageClipboard,
      ),
    );
    if (!mounted || frames == null || _playing) return;
    _currentFrame.applySelection(clear: true);
    setState(() {
      _replaceFrames(frames.map(_binaryLevels).toList());
      _selected = 0;
      _syncDrawingTool();
    });
    _scheduleSave();
  }

  void _startPreview() {
    _currentFrame.applySelection(clear: true);
    setState(() {
      _playingFrame = 0;
      _previewTimer = Timer.periodic(Duration(milliseconds: _frameMs), (timer) {
        setState(() => _playingFrame = timer.tick % _frames.length);
      });
    });
  }

  void _stopPlayback() {
    setState(() {
      final playback = _playback;
      if (playback == null) {
        _previewTimer?.cancel();
        _previewTimer = null;
        _playingFrame = null;
      } else {
        playback.stop();
        _stopping = true;
      }
      _upload?.cancel();
    });
  }

  Future<void> _chooseBadges({required bool saveAnimation}) async {
    final singleBadge = context.read<AnimationBadgeProvider>();
    if (saveAnimation && _supportsUsbUpload && _usbUpload) {
      if (singleBadge.isStreaming) await singleBadge.stopLiveStreaming();
      if (!mounted) return;
      _currentFrame.applySelection(clear: true);
      final frames = _frames.map((frame) => frame.snapshotLevels()).toList();
      final documents = [
        for (var panel = 0; panel < _panelCount; panel++)
          IndexedBadgeAnimation.levels(frames, panel, _layout,
                  colorDepth: _colorDepth)
              .encode(_frameMs),
      ];
      final started = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => BadgeUsbUploadDialog(documents: documents),
      );
      if (mounted && started == true) {
        _showMessage('Group handoff sent. The badges will connect and sync over Bluetooth.');
      }
      return;
    }
    final selectedBadges = await showDialog<List<BadgeGroupDevice>>(
      context: context,
      barrierDismissible: false,
      builder: (context) => BadgeGroupPicker(
        count: _panelCount,
        layout: _layout,
        connectedBadge: singleBadge.ngDevice,
        requireMacAddresses: saveAnimation,
        actionLabel: saveAnimation ? 'Save to badges' : 'Stream live',
      ),
    );
    if (!mounted || selectedBadges == null) return;
    final devices = selectedBadges.map((badge) => badge.device).toList();
    _currentFrame.applySelection(clear: true);

    if (saveAnimation) {
      await _saveAnimationToBadges(selectedBadges, singleBadge);
      return;
    }

    final playback = BadgeGroupPlayback();
    setState(() => _playback = playback);
    try {
      if (singleBadge.isStreaming &&
          devices.any(
            (badge) => badge.deviceId == singleBadge.ngDevice?.deviceId,
          )) {
        await singleBadge.stopLiveStreaming();
      }
      if (!mounted || _stopping) return;
      await playback.play(
        devices: devices,
        layout: _layout,
        frames: _frames
            .map(
              (frame) => frame
                  .snapshotLevels()
                  .map(
                    (row) => row
                        .map((level) => badgePixelLevel(level, 1) != 0)
                        .toList(),
                  )
                  .toList(),
            )
            .toList(),
        frameDuration: Duration(milliseconds: _frameMs),
        onFrame: (index) {
          if (mounted && !_stopping) setState(() => _playingFrame = index);
        },
      );
    } catch (error) {
      logger.w('Badge group playback stopped: $error');
      if (!mounted || _stopping) return;
      final l10n = AppLocalizations.of(context)!;
      if (error is BadgePlaybackException) {
        final device = badgeDeviceName(error.device);
        _showMessage(
          error.unsupported
              ? l10n.groupStreamingUnavailable(device)
              : l10n.groupBadgeFailed(device),
        );
      } else {
        _showMessage(l10n.transferFailed);
      }
    } finally {
      if (mounted) {
        setState(() {
          _playback = null;
          _stopping = false;
          _playingFrame = null;
        });
      }
    }
  }

  Future<void> _saveAnimationToBadges(
    List<BadgeGroupDevice> badges,
    AnimationBadgeProvider singleBadge,
  ) async {
    final devices = badges.map((badge) => badge.device).toList();
    _currentFrame.applySelection(clear: true);
    final upload = BadgeGroupUpload();
    setState(() {
      _upload = upload;
      _uploadProgress = 0;
      _stopping = false;
    });
    try {
      if (singleBadge.isStreaming &&
          devices.any(
            (badge) => badge.deviceId == singleBadge.ngDevice?.deviceId,
          )) {
        await singleBadge.stopLiveStreaming();
      }
      await upload.upload(
        devices: devices,
        macAddresses: [for (final badge in badges) badge.macAddress],
        layout: _layout,
        frames: _frames.map((frame) => frame.snapshotLevels()).toList(),
        colorDepth: _colorDepth,
        frameDurationMs: _frameMs,
        parallel: _parallelUpload,
        retryBadge: (device, error) async {
          if (!mounted) return false;
          return await showDialog<bool>(
                context: context,
                barrierDismissible: false,
                builder: (context) => AlertDialog(
                  title: Text('Upload failed for ${badgeDeviceName(device)}'),
                  content: const Text(
                    'Other badges can finish uploading. Check this badge’s Bluetooth connection, then retry its upload.',
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context, false),
                      child: const Text('Cancel'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.pop(context, true),
                      child: const Text('Retry this badge'),
                    ),
                  ],
                ),
              ) ??
              false;
        },
        confirmStorage: (storage) async {
          if (!mounted) return false;
          final fits = storage.every(
            (item) => item.requiredBytes <= item.capacityBytes,
          );
          return await showDialog<bool>(
                context: context,
                builder: (context) => AlertDialog(
                  title: Text(fits ? 'Badge storage' : 'Animation too large'),
                  content: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final item in storage)
                          Text(
                            '${badgeDeviceName(item.device)}: ${item.requiredBytes} bytes required, ${item.capacityBytes} bytes available${item.requiredBytes > item.capacityBytes ? ' (${item.requiredBytes - item.capacityBytes} bytes too large)' : ''}',
                          ),
                        const SizedBox(height: 12),
                        Text(
                          fits
                              ? 'Uploading replaces the stored animation.'
                              : 'Reduce the animation size before uploading.',
                        ),
                      ],
                    ),
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context, false),
                      child: const Text('Cancel'),
                    ),
                    if (fits)
                      FilledButton(
                        onPressed: () => Navigator.pop(context, true),
                        child: const Text('Upload'),
                      ),
                  ],
                ),
              ) ??
              false;
        },
        onProgress: (completed, total) {
          if (mounted && identical(_upload, upload)) {
            setState(() => _uploadProgress = completed / total);
          }
        },
      );
      if (mounted) {
        _showMessage(devices.length > 1
            ? 'Animation saved. The first selected badge is the leader; the others will connect to it and start together once all are ready.'
            : 'Animation saved. The badge should now loop it on its own. If it does not start, use its buttons to select M1.');
      }
    } catch (error) {
      logger.w('Could not save group animation: $error');
      if (!mounted || error is BadgeUploadCancelled) return;
      if (error is BadgeStorageReportUnavailable) {
        _showMessage(
          '${badgeDeviceName(error.device)} cannot report storage. Update its firmware.',
        );
        return;
      }
      if (error is BadgeUploadNeedsSessionFirmware) {
        _showMessage(
          'Update every selected badge to use group upload and synchronised restart.',
        );
        return;
      }
      if (error is BadgeUploadNeedsPeerSyncFirmware) {
        _showMessage(
          'Update every selected badge to firmware supporting peer-synchronized playback.',
        );
        return;
      }
      if (error is BadgeUploadNeedsDepthFirmware) {
        _showMessage(
          'Update all selected badges to save animations with more than 1 bit of brightness.',
        );
        return;
      }
      if (error is BadgeUploadNeedsIndexedFirmware) {
        _showMessage(
          'Animations over 32 frames require updated firmware on every selected badge.',
        );
        return;
      }
      if (error is BadgeUploadStorageExceeded) {
        _showMessage('The animation exceeds the badge’s available storage.');
        return;
      }
      final l10n = AppLocalizations.of(context)!;
      _showMessage(
        error is BadgeUploadException
            ? 'Could not save the animation to ${badgeDeviceName(error.device)}. Check the Bluetooth connection.'
            : l10n.transferFailed,
      );
    } finally {
      if (mounted) {
        setState(() {
          _upload = null;
          _stopping = false;
        });
      }
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return CommonScaffold(
      index: badgeGroupDrawerIndex,
      title: l10n.groupAnimations,
      actions: [
        IconButton(
          tooltip: 'Import animation JSON',
          onPressed: !_loading && !_playing ? _importAnimation : null,
          icon: const Icon(Icons.file_upload_outlined, color: colorOnPrimary),
        ),
        PopupMenuButton<int>(
          enabled: !_loading && !_playing,
          tooltip: 'Colour depth',
          initialValue: _colorDepth,
          onSelected: (depth) {
            setState(() {
              _colorDepth = depth;
              _setInkLevel(badgeMaxLevel(depth));
            });
            _scheduleSave();
          },
          itemBuilder: (_) => [
            for (final depth in [1, 2, 3])
              PopupMenuItem(value: depth, child: Text('$depth-bit brightness')),
          ],
          child: Center(
            child: Text(
              '$_colorDepth bit',
              style: const TextStyle(color: colorOnPrimary),
            ),
          ),
        ),
        PopupMenuButton<int>(
          enabled: !_loading && !_playing,
          tooltip: l10n.groupBadgeCount(_panelCount),
          initialValue: _panelCount,
          onSelected: _changePanelCount,
          icon: const Icon(Icons.numbers, color: colorOnPrimary),
          itemBuilder: (context) => [
            for (final count in _panelCounts)
              PopupMenuItem(
                value: count,
                child: Text(l10n.groupBadgeCount(count)),
              ),
          ],
        ),
        PopupMenuButton<BadgeGroupLayout>(
          enabled: !_loading && !_playing,
          tooltip: l10n.groupBadgeLayout,
          initialValue: _layout,
          onSelected: _changeLayout,
          icon: Icon(
            _layout == BadgeGroupLayout.horizontal
                ? Icons.view_column_outlined
                : Icons.view_agenda_outlined,
            color: colorOnPrimary,
          ),
          itemBuilder: (context) => [
            PopupMenuItem(
              value: BadgeGroupLayout.horizontal,
              child: Text(l10n.groupLayoutHorizontal),
            ),
            PopupMenuItem(
              value: BadgeGroupLayout.vertical,
              child: Text(l10n.groupLayoutVertical),
            ),
          ],
        ),
      ],
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                Expanded(child: _canvas()),
                _drawingTools(l10n),
                _frameTimeline(l10n),
                _playbackControls(l10n),
              ],
            ),
    );
  }

  Widget _canvas() {
    final preview = _playingFrame;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1160),
          child: preview == null
              ? IgnorePointer(
                  ignoring: _playing,
                  child: BMBadge(
                    key: ObjectKey(_currentFrame),
                    provider: _currentFrame,
                    panelGaps: true,
                    colorDepth: _colorDepth,
                  ),
                )
              : AspectRatio(
                  aspectRatio: (_currentFrame.cols +
                          4 * ((_currentFrame.cols - 1) ~/ badgePanelColumns)) /
                      (_currentFrame.rows +
                          4 * ((_currentFrame.rows - 1) ~/ badgePanelRows)),
                  child: CustomPaint(
                    painter: BadgePaint.levels(
                      levels: _frames[preview].snapshotLevels(),
                      colorDepth: _colorDepth,
                      panelGaps: true,
                    ),
                  ),
                ),
        ),
      ),
    );
  }

  Widget _drawingTools(AppLocalizations l10n) => ListenableBuilder(
        listenable: _currentFrame,
        builder: (context, child) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _toolRow(l10n),
            if (!_playing && _shape == DrawShape.selection)
              _selectionTools(l10n),
          ],
        ),
      );

  Widget _toolRow(AppLocalizations l10n) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          children: [
            IconButton(
              tooltip: l10n.draw,
              isSelected: _drawing && _shape == DrawShape.freehand,
              color: _drawing && _shape == DrawShape.freehand
                  ? colorPrimary
                  : null,
              icon: const Icon(Icons.edit_outlined),
              onPressed: _playing ? null : () => _setTool(DrawShape.freehand),
            ),
            IconButton(
              tooltip: l10n.erase,
              isSelected: !_drawing,
              color: !_drawing ? colorPrimary : null,
              icon: SvgPicture.asset(
                'assets/icons/eraser.svg',
                width: 24,
                height: 24,
                colorFilter: ColorFilter.mode(
                  _playing
                      ? colorDisabled
                      : (_drawing ? colorOnSurface : colorPrimary),
                  BlendMode.srcIn,
                ),
              ),
              onPressed: _playing
                  ? null
                  : () => _setTool(DrawShape.freehand, drawing: false),
            ),
            IconButton(
              tooltip: l10n.groupDrawLine,
              isSelected: _shape == DrawShape.line,
              color: _shape == DrawShape.line ? colorPrimary : null,
              icon: const Icon(Icons.show_chart),
              onPressed: _playing ? null : () => _setTool(DrawShape.line),
            ),
            IconButton(
              tooltip: l10n.groupSelectPixels,
              isSelected: _shape == DrawShape.selection,
              color: _shape == DrawShape.selection ? colorPrimary : null,
              icon: const Icon(Icons.select_all),
              onPressed: _playing ? null : () => _setTool(DrawShape.selection),
            ),
            PopupMenuButton<_StampSource>(
              tooltip: l10n.groupStampImage,
              enabled: !_playing,
              icon: const Icon(Icons.photo_outlined),
              onSelected: _chooseStamp,
              itemBuilder: (context) => [
                PopupMenuItem(
                  value: _StampSource.photos,
                  child: Text(l10n.groupStampFromPhotos),
                ),
                if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS)
                  PopupMenuItem(
                    value: _StampSource.clipboard,
                    child: Text(l10n.groupPasteImage),
                  ),
                PopupMenuItem(
                  value: _StampSource.pixels,
                  enabled: _copiedPixels != null,
                  child: Text(l10n.groupPastePixels),
                ),
              ],
            ),
            IconButton(
              tooltip: 'Generate moving frames',
              icon: const Icon(Icons.auto_awesome),
              onPressed: _playing ? null : _generateMovingFrames,
            ),
            IconButton(
              tooltip: l10n.undo,
              icon: const Icon(Icons.undo),
              onPressed: !_playing && _currentFrame.canUndo
                  ? _currentFrame.undo
                  : null,
            ),
            IconButton(
              tooltip: l10n.redo,
              icon: const Icon(Icons.redo),
              onPressed: !_playing && _currentFrame.canRedo
                  ? _currentFrame.redo
                  : null,
            ),
            IconButton(
              tooltip: l10n.reset,
              icon: const Icon(Icons.refresh),
              onPressed: _playing ? null : _currentFrame.resetDrawViewGrid,
            ),
            if (_colorDepth > 1)
              PopupMenuButton<int>(
                enabled: !_playing,
                tooltip: 'Drawing brightness',
                initialValue: _inkLevel,
                onSelected: (level) => setState(() => _setInkLevel(level)),
                itemBuilder: (_) => [
                  for (var level = 1;
                      level <= badgeMaxLevel(_colorDepth);
                      level++)
                    PopupMenuItem(
                        value: level, child: Text('Brightness $level')),
                ],
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Text('Brightness $_inkLevel'),
                ),
              ),
            const Icon(Icons.timer_outlined, size: 20),
            const SizedBox(width: 4),
            SizedBox(
              width: 100,
              child: TextField(
                controller: _durationController,
                focusNode: _durationFocus,
                enabled: !_playing,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: const InputDecoration(
                  labelText: 'ms per frame',
                  isDense: true,
                ),
                onChanged: (value) {
                  final duration = int.tryParse(value);
                  if (duration != null && duration >= 20 && duration <= 10000) {
                    setState(() => _frameMs = duration);
                    _scheduleSave();
                  }
                },
                onEditingComplete: () {
                  _commitDuration();
                  _durationFocus.unfocus();
                },
              ),
            ),
          ],
        ),
      );

  Widget _selectionTools(AppLocalizations l10n) {
    final selected = _currentFrame.selection != null;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        children: [
          IconButton(
            tooltip: l10n.groupRotateLeft,
            icon: const Icon(Icons.rotate_left),
            onPressed:
                selected ? () => _rotateSelection(clockwise: false) : null,
          ),
          IconButton(
            tooltip: l10n.groupRotateRight,
            icon: const Icon(Icons.rotate_right),
            onPressed:
                selected ? () => _rotateSelection(clockwise: true) : null,
          ),
          IconButton(
            tooltip: l10n.groupCopyPixels,
            icon: const Icon(Icons.content_copy),
            onPressed: selected ? _copyPixels : null,
          ),
          if (_currentFrame.hasFloatingSelection)
            IconButton(
              tooltip: _currentFrame.isPlacingStamp
                  ? l10n.groupPlaceStamp
                  : l10n.groupApplySelection,
              icon: const Icon(Icons.check),
              onPressed: () => _currentFrame.applySelection(clear: true),
            ),
          IconButton(
            tooltip: l10n.groupCancelSelection,
            icon: const Icon(Icons.close),
            onPressed: selected ? _currentFrame.cancelSelection : null,
          ),
        ],
      ),
    );
  }

  Widget _frameTimeline(AppLocalizations l10n) => SizedBox(
        height: 52,
        child: Row(
          children: [
            Expanded(
              child: ListView.builder(
                controller: _timeline,
                scrollDirection: Axis.horizontal,
                itemCount: _frames.length,
                itemExtent: _frameChipWidth,
                itemBuilder: (context, index) => Center(
                  child: Tooltip(
                    message: l10n.groupFrameNumber(index + 1),
                    child: ChoiceChip(
                      label: Text('${index + 1}'),
                      showCheckmark: false,
                      selected: index == (_playingFrame ?? _selected),
                      onSelected: _playing ? null : (_) => _chooseFrame(index),
                    ),
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: l10n.groupAddFrame,
              onPressed: _playing ? null : _insertFrame,
              icon: const Icon(Icons.add),
            ),
            PopupMenuButton<_FrameAction>(
              enabled: !_playing,
              tooltip: l10n.groupFrameOptions,
              onSelected: _editFrame,
              itemBuilder: (context) => [
                PopupMenuItem(
                  value: _FrameAction.duplicate,
                  child: Text(l10n.groupDuplicateFrame),
                ),
                PopupMenuItem(
                  value: _FrameAction.moveEarlier,
                  enabled: _selected > 0,
                  child: Text(l10n.groupMoveFrameEarlier),
                ),
                PopupMenuItem(
                  value: _FrameAction.moveLater,
                  enabled: _selected < _frames.length - 1,
                  child: Text(l10n.groupMoveFrameLater),
                ),
                PopupMenuItem(
                  value: _FrameAction.delete,
                  enabled: _frames.length > 1,
                  child: Text(l10n.delete),
                ),
              ],
            ),
          ],
        ),
      );

  Widget _playbackControls(AppLocalizations l10n) => Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 4),
        child: Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          children: [
            if (_playing)
              FilledButton.icon(
                onPressed: _stopping ? null : _stopPlayback,
                icon: const Icon(Icons.stop),
                label: Text(_stopping ? l10n.groupStopping : l10n.groupStop),
              )
            else ...[
              OutlinedButton.icon(
                onPressed: _startPreview,
                icon: const Icon(Icons.play_arrow),
                label: Text(l10n.groupPreview),
              ),
              if (!kIsWeb) ...[
                if (_supportsUsbUpload)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Switch.adaptive(
                        value: _usbUpload,
                        onChanged: (value) => setState(() => _usbUpload = value),
                      ),
                      const Text('USB upload'),
                    ],
                  ),
                if (!_supportsUsbUpload || !_usbUpload)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Switch.adaptive(
                        value: _parallelUpload,
                        onChanged: (value) =>
                            setState(() => _parallelUpload = value),
                      ),
                      const Text('Parallel upload'),
                    ],
                  ),
                FilledButton.icon(
                  onPressed: () => _chooseBadges(saveAnimation: true),
                  icon: const Icon(Icons.save_alt),
                  label: const Text('Save to badges'),
                ),
                if (_colorDepth == 1)
                  TextButton.icon(
                    onPressed: () => _chooseBadges(saveAnimation: false),
                    icon: const Icon(Icons.wifi_tethering),
                    label: const Text('Stream live'),
                  ),
              ],
            ],
            if (_playback != null && _playingFrame == null && !_stopping)
              Text(l10n.groupPreparingBadges),
            if (_upload != null) ...[
              SizedBox(
                width: 120,
                child: LinearProgressIndicator(value: _uploadProgress),
              ),
              Text('${(_uploadProgress * 100).round()}%'),
            ],
          ],
        ),
      );
}
