import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:badgemagic/communication/badge_group_upload.dart';
import 'package:badgemagic/communication/badge_identity.dart';
import 'package:badgemagic/communication/badge_usb_upload.dart';
import 'package:material_ui/material_ui.dart';

class BadgeUsbUploadDialog extends StatefulWidget {
  const BadgeUsbUploadDialog({super.key, required this.documents});

  final List<Uint8List> documents;

  @override
  State<BadgeUsbUploadDialog> createState() => _BadgeUsbUploadDialogState();
}

class _BadgeUsbUploadDialogState extends State<BadgeUsbUploadDialog> {
  final _transport = BadgeUsbUpload();
  final _session = Random.secure().nextInt(0xffffffff) + 1;
  final _saved = <Uint8List>[];
  final _handoff = BadgeGroupUpload();
  Timer? _timer;
  BadgeUsbDevice? _badge;
  String? _scanMessage, _error;
  bool _scanning = false;
  bool _busy = false;
  bool _checkingStatus = false;
  bool _started = false;
  bool _cancelled = false;
  bool _unplugged = false;
  double? _progress;
  List<BadgePeerStatus>? _peerStatuses;

  bool get _complete => _saved.length == widget.documents.length;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(const Duration(milliseconds: 600), (_) {
      unawaited(_refresh());
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _cancelled = true;
    _handoff.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_scanning || _busy || !mounted) return;
    _scanning = true;
    try {
      final sources = await _transport.sources();
      if (!mounted) return;
      _unplugged = sources.isEmpty;
      BadgeUsbDevice? badge;
      String? message;
      if (sources.length > 1) {
        message = 'Connect only one badge over USB.';
      } else if (_complete && sources.isNotEmpty) {
        message = 'Unplug the final badge and leave all badges powered on.';
      } else if (!_complete && sources.isNotEmpty) {
        badge = _badge?.source == sources.single
            ? _badge
            : await _transport.identify(sources.single);
        if (_saved
            .any((mac) => formatBadgeMac(mac) == formatBadgeMac(badge!.mac))) {
          badge = null;
          message =
              'This badge is already saved. Unplug it and connect the next badge.';
        }
      }
      if (!mounted) return;
      setState(() {
        _badge = badge;
        _scanMessage = message;
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _badge = null;
          _unplugged = false;
          _scanMessage = 'Unable to identify USB badge. $error';
        });
      }
    } finally {
      _scanning = false;
    }
  }

  Future<void> _upload() async {
    final badge = _badge;
    if (badge == null || _busy || _complete || _scanning) return;
    final panel = _saved.length;
    setState(() {
      _busy = true;
      _progress = 0;
      _error = null;
    });
    try {
      await _transport.save(
        badge: badge,
        document: widget.documents[panel],
        session: _session,
        panel: panel,
        count: widget.documents.length,
        leader: _saved.isEmpty ? badge.mac : _saved.first,
        cancelled: () => _cancelled,
        onProgress: (done, total) {
          if (mounted) setState(() => _progress = done / total);
        },
      );
      if (mounted) _saved.add(badge.mac);
    } catch (error) {
      if (mounted) _error = 'Panel ${panel + 1} was not saved. $error';
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _badge = null;
          _progress = null;
        });
        unawaited(_refresh());
      }
    }
  }

  Future<void> _start() async {
    if (!_complete || !_unplugged || _busy) return;
    setState(() {
      _busy = true;
      _checkingStatus = false;
      _error = null;
    });
    try {
      await _handoff.startUsbGroup(_session, _saved);
      if (mounted) {
        setState(() {
          _started = true;
          _busy = false;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '$error';
        });
      }
    }
  }

  Future<void> _checkSyncStatus() async {
    if (!_complete || _busy) return;
    setState(() {
      _busy = true;
      _checkingStatus = true;
      _peerStatuses = null;
    });
    try {
      final statuses = await BadgeGroupUpload().checkUsbGroup(_session, _saved);
      final sources = await _transport.sources();
      if (sources.length > 1) {
        statuses.add(const BadgePeerStatus(
            '', 'Connect only one badge over USB for radio diagnostics.'));
      } else if (sources.isEmpty) {
        statuses.add(const BadgePeerStatus(
            '', 'Connect one badge over USB to read its radio diagnostics.'));
      } else {
        try {
          final badge = await _transport.identify(sources.single);
          final panel = _saved.indexWhere((mac) =>
              formatBadgeMac(mac) == formatBadgeMac(badge.mac));
          if (panel < 0) {
            statuses.add(const BadgePeerStatus(
                '', 'The connected USB badge is not in this group.'));
          } else {
            final diagnostics =
                await _transport.readPeerDiagnostics(sources.single);
            statuses.add(BadgePeerStatus(
                formatBadgeMac(badge.mac),
                'Panel ${panel + 1} radio: ${diagnostics.summary}'));
          }
        } catch (error) {
          statuses.add(BadgePeerStatus(
              '', 'USB radio diagnostics unavailable. $error'));
        }
      }
      if (mounted) setState(() => _peerStatuses = statuses);
    } catch (error) {
      if (mounted) {
        setState(() => _error = 'Could not check sync status. $error');
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _checkingStatus = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final badge = _badge;
    final required = _complete ? 0 : widget.documents[_saved.length].length;
    final fits = badge != null && required <= badge.capacity;
    return AlertDialog(
      title: Text(_complete
          ? 'All badges saved'
          : 'USB upload · panel ${_saved.length + 1} of ${widget.documents.length}'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var panel = 0; panel < _saved.length; panel++)
              Text('Panel ${panel + 1} saved · ${formatBadgeMac(_saved[panel])}'
                  '${panel == 0 ? ' (leader)' : ''}'),
            if (_complete)
              Text(_started
                  ? 'Group sync started. Keep all badges powered on and nearby.'
                  : _unplugged
                      ? 'Keep all badges powered on and nearby.'
                      : 'Unplug the final badge before starting sync.')
            else if (badge == null)
              const Text('Connect the badge for this panel over USB.')
            else ...[
              Text('Badge ${formatBadgeMac(badge.mac)}'),
              Text(
                  '$required bytes required · ${badge.capacity} bytes available'),
              if (!fits)
                const Text('The animation exceeds the badge’s storage.'),
            ],
            if (_scanMessage != null) Text(_scanMessage!),
            if (_peerStatuses != null) ...[
              const SizedBox(height: 8),
              for (final status in _peerStatuses!) Text(status.label),
              const Text(
                  'USB radio details are shown for the connected badge.'),
            ],
            if (_progress != null) ...[
              LinearProgressIndicator(value: _progress),
              if (_progress == 1) const Text('Verifying save…'),
            ] else if (_busy) ...[
              const LinearProgressIndicator(),
              Text(_checkingStatus
                  ? 'Reading badge sync status…'
                  : 'Preparing the group over Bluetooth…'),
            ],
            if (_error != null)
              Text(_error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(_started),
          child: Text(_started ? 'Done' : 'Cancel'),
        ),
        if (_complete) ...[
          TextButton(
            onPressed: !_busy ? _checkSyncStatus : null,
            child: const Text('Check sync status'),
          ),
          FilledButton(
            onPressed: !_busy && _unplugged && !_started ? _start : null,
            child: Text(_started ? 'Sync started' : 'Start group sync'),
          ),
        ] else
          FilledButton(
            onPressed: !_busy && fits ? _upload : null,
            child: Text(_error == null ? 'Save to badge' : 'Retry upload'),
          ),
      ],
    );
  }
}
