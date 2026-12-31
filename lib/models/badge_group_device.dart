import 'dart:typed_data';

import 'package:universal_ble/universal_ble.dart';

class BadgeGroupDevice {
  final BleDevice device;
  final Uint8List? macAddress;

  const BadgeGroupDevice({
    required this.device,
    required this.macAddress,
  });
}
