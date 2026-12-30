import 'package:badgemagic/communication/completed_state.dart';
import 'package:badgemagic/communication/connect_state.dart';
import 'package:badgemagic/communication/datagenerator.dart';
import 'package:badgemagic/communication/transfer_cancellation.dart';
import 'package:badgemagic/others/localization_service.dart';
import 'package:badgemagic/providers/badge_scan_provider.dart';
import 'package:badgemagic/view/widgets/badge_group_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:get_it/get_it.dart';
import 'package:provider/provider.dart';
import 'package:universal_ble/universal_ble.dart';
import 'base_ble_state.dart';

class ScanState extends NormalBleState {
  final BuildContext context;
  final DataTransferManager manager;
  final TransferCancellation cancellation;
  final BadgeScanMode mode;
  final List<String> allowedNames;

  ScanState({
    required this.cancellation,
    required this.manager,
    required this.mode,
    required this.allowedNames,
    required this.context,
  });

  @override
  Future<BleState?> processState() async {
    manager.clearConnectedDevice();
    if (!context.mounted || cancellation.isCancelled) return null;
    final l10n = GetIt.instance.get<LocalizationService>().l10n;
    final devices = await showDialog<List<BleDevice>>(
      context: context,
      barrierDismissible: false,
      builder: (_) => BadgeGroupPicker(
        count: 1,
        actionLabel: l10n.transferButton,
        allowedNames: mode == BadgeScanMode.any ? null : allowedNames,
      ),
    );
    if (!context.mounted) return null;
    if (devices == null || devices.isEmpty || cancellation.isCancelled) {
      cancellation.cancel();
      if (manager is RawDataTransferManager) {
        (manager as RawDataTransferManager).cancelledByUser = true;
      }
      return CompletedState(
        isSuccess: false,
        message: l10n.transferCanceledByUser,
      );
    }
    Provider.of<BadgeScanProvider>(
      context,
      listen: false,
    ).addBadgeName((devices.first.name ?? '').trim().toLowerCase());
    return ConnectState(
      cancellation: cancellation,
      scanResult: devices.first,
      manager: manager,
      context: context,
    );
  }
}
