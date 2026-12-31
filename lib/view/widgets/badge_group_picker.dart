import 'dart:async';
import 'dart:typed_data';

import 'package:badgemagic/communication/badge_identity.dart';
import 'package:badgemagic/l10n/app_localizations.dart';
import 'package:badgemagic/models/badge_group_device.dart';
import 'package:badgemagic/models/badge_group_layout.dart';
import 'package:badgemagic/others/app_logger.dart';
import 'package:badgemagic/others/globals.dart';
import 'package:material_ui/material_ui.dart';
import 'package:universal_ble/universal_ble.dart';

String badgeDeviceName(BleDevice device) {
  final name = device.name;
  return name != null && name.isNotEmpty ? name : device.deviceId;
}

class BadgeGroupPicker extends StatefulWidget {
  final int count;
  final BleDevice? connectedBadge;
  final BadgeGroupLayout layout;
  final String? actionLabel;
  final List<String>? allowedNames;
  final bool requireMacAddresses;

  const BadgeGroupPicker({
    super.key,
    required this.count,
    this.connectedBadge,
    this.layout = BadgeGroupLayout.horizontal,
    this.actionLabel,
    this.allowedNames,
    this.requireMacAddresses = false,
  });

  @override
  State<BadgeGroupPicker> createState() => _BadgeGroupPickerState();
}

class _BadgeGroupPickerState extends State<BadgeGroupPicker> {
  final _found = <String, BleDevice>{};
  final _macAddresses = <String, Uint8List>{};
  final _identityErrors = <String, Object>{};
  final _selected = <String>[];
  Completer<void>? _stopScan;
  Future<void>? _scanTask;
  bool _scanFailed = false;
  bool _identifying = false;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    final connected = widget.connectedBadge;
    if (connected != null) _found[connected.deviceId] = connected;
    _startScan();
  }

  void _startScan() {
    final stop = _stopScan = Completer<void>();
    _scanFailed = false;
    _identityErrors.clear();
    _scanTask = _scan(stop);
  }

  Future<void> _scan(Completer<void> stop) async {
    final subscription = UniversalBle.scanStream.listen(
      (device) {
        if (!mounted ||
            _closing ||
            _found.containsKey(device.deviceId) ||
            device.connectable == false ||
            (widget.allowedNames != null &&
                !widget.allowedNames!.any(
                  (name) =>
                      name.trim().toLowerCase() ==
                      (device.name ?? '').trim().toLowerCase(),
                )) ||
            !device.services.any(
              (uuid) => uuid == serviceUuid || uuid == ngServiceUuid,
            )) {
          return;
        }
        setState(() => _found[device.deviceId] = device);
      },
      onError: (Object error) {
        logger.w('Could not scan for badges: $error');
        _scanFailed = true;
        _requestStop();
      },
    );

    Timer? timeout;
    try {
      // Open firmware also advertises the legacy service. The streaming
      // write/notify characteristics are checked after connecting.
      await UniversalBle.startScan(
        scanFilter: ScanFilter(withServices: [serviceUuid, ngServiceUuid]),
        skipDuplicates: true,
      );
      timeout = Timer(const Duration(seconds: 10), _requestStop);
      await stop.future;
    } catch (error) {
      logger.w('Could not scan for badges: $error');
      _scanFailed = true;
    } finally {
      timeout?.cancel();
      await subscription.cancel();
      try {
        await UniversalBle.stopScan();
      } catch (error) {
        logger.w('Could not stop scanning for badges: $error');
      }
      if (mounted && !_closing) {
        setState(() => _identifying = true);
        await _readBadgeMacs();
        if (mounted) setState(() => _identifying = false);
      }
      if (mounted) setState(() => _stopScan = null);
    }
  }

  Future<void> _readBadgeMacs() async {
    for (final device in _found.values.toList()) {
      if (!mounted || _closing) return;
      try {
        final address = await readBadgeMac(device);
        if (mounted && !_closing) {
          setState(() => _macAddresses[device.deviceId] = address);
        }
      } catch (error) {
        logger.w('Could not read MAC address for ${device.deviceId}: $error');
        if (mounted && !_closing) {
          setState(() => _identityErrors[device.deviceId] = error);
        }
      }
    }
  }

  void _requestStop() {
    final stop = _stopScan;
    if (stop != null && !stop.isCompleted) stop.complete();
  }

  Future<void> _close({required bool selected}) async {
    setState(() => _closing = true);
    _requestStop();
    await _scanTask;
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    Navigator.pop(
      context,
      selected
          ? _selected
              .map(
                (id) => BadgeGroupDevice(
                  device: _found[id]!,
                  macAddress: _macAddresses[id],
                ),
              )
              .toList()
          : null,
    );
  }

  @override
  void dispose() {
    _requestStop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final scanning = _stopScan != null || _identifying;

    return AlertDialog(
      scrollable: true,
      title: Text(l10n.groupChooseBadges),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (widget.count > 1)
              Text(switch (widget.layout) {
                BadgeGroupLayout.horizontal => l10n.groupChooseOrder(
                    widget.count,
                  ),
                BadgeGroupLayout.vertical => l10n.groupChooseVerticalOrder(
                    widget.count,
                  ),
              }),
            const SizedBox(height: 8),
            if (scanning) const LinearProgressIndicator(),
            if (_identifying) const Text('Reading badge MAC addresses...'),
            if (_scanFailed) Text(l10n.groupScanFailed),
            if (!scanning && !_scanFailed && _found.isEmpty)
              Text(l10n.noBadgesFound),
            for (final device in _found.values) _deviceTile(device),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _closing ? null : () => _close(selected: false),
          child: Text(l10n.cancel),
        ),
        TextButton(
          onPressed: scanning || _closing ? null : () => setState(_startScan),
          child: Text(l10n.groupScanAgain),
        ),
        FilledButton(
          onPressed: _closing || _selected.length != widget.count
              ? null
              : () => _close(selected: true),
          child: Text(widget.actionLabel ?? l10n.groupPlayOnBadges),
        ),
      ],
    );
  }

  Widget _deviceTile(BleDevice device) {
    final id = device.deviceId;
    final index = _selected.indexOf(id);
    final name = badgeDeviceName(device);
    final shortId = id.substring((id.length - 8).clamp(0, id.length));
    final macAddress = _macAddresses[id];
    final subtitle = macAddress != null
        ? 'MAC: ${formatBadgeMac(macAddress)}'
        : _identityErrors.containsKey(id)
            ? 'MAC unavailable ($shortId)'
            : 'MAC: checking...';
    final duplicateMac = macAddress != null &&
        _selected.any((selectedId) {
          final selectedMac = _macAddresses[selectedId];
          return selectedMac != null && _sameMac(selectedMac, macAddress);
        });
    final selectable = index >= 0 ||
        _selected.length < widget.count &&
            (!widget.requireMacAddresses ||
                widget.count == 1 ||
                macAddress != null && !duplicateMac);

    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      title: Text(name),
      subtitle: Text(subtitle),
      leading: CircleAvatar(
        child: index < 0 ? const Icon(Icons.bluetooth) : Text('${index + 1}'),
      ),
      selected: index >= 0,
      enabled: !_closing && selectable,
      onTap: () => setState(() {
        if (index >= 0) {
          _selected.removeAt(index);
        } else {
          _selected.add(id);
        }
      }),
    );
  }

  bool _sameMac(List<int> first, List<int> second) {
    if (first.length != second.length) return false;
    for (var index = 0; index < first.length; index++) {
      if (first[index] != second[index]) return false;
    }
    return true;
  }
}
