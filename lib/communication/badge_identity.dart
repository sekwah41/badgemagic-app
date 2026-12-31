import 'dart:typed_data';

import 'package:badgemagic/others/app_logger.dart';
import 'package:badgemagic/others/globals.dart';
import 'package:universal_ble/universal_ble.dart';

const String ngMacAddressCharUuid = '0000f05d-0000-1000-8000-00805f9b34fb';

Future<Uint8List> readBadgeMac(BleDevice device) async {
  var ownsConnection = false;
  try {
    if (await UniversalBle.getConnectionState(device.deviceId) !=
        BleConnectionState.connected) {
      ownsConnection = true;
      await UniversalBle.connect(
        device.deviceId,
        timeout: const Duration(seconds: 10),
      );
    }

    final services = await UniversalBle.discoverServices(
      device.deviceId,
      timeout: const Duration(seconds: 5),
    );
    final hasMacAddress = services
        .where((service) => service.uuid.toLowerCase() == ngServiceUuid)
        .expand((service) => service.characteristics)
        .any(
          (characteristic) =>
              characteristic.uuid.toLowerCase() == ngMacAddressCharUuid &&
              characteristic.properties.contains(CharacteristicProperty.read),
        );
    if (!hasMacAddress) {
      throw UnsupportedError('Badge firmware does not expose its MAC address');
    }

    final address = await UniversalBle.read(
      device.deviceId,
      ngServiceUuid,
      ngMacAddressCharUuid,
      timeout: const Duration(seconds: 5),
    );
    if (address.length != 6) {
      throw FormatException(
        'Expected a six-byte badge MAC address, received ${address.length} bytes',
      );
    }
    return address;
  } finally {
    if (ownsConnection) {
      try {
        await UniversalBle.disconnect(
          device.deviceId,
          timeout: const Duration(seconds: 5),
        );
      } catch (error) {
        logger.w('Could not disconnect after reading badge MAC: $error');
      }
    }
  }
}

String formatBadgeMac(List<int> address) {
  if (address.length != 6 || address.any((byte) => byte < 0 || byte > 0xff)) {
    throw FormatException('A badge MAC address must contain six bytes');
  }
  return address
      .map((byte) => byte.toRadixString(16).padLeft(2, '0').toUpperCase())
      .join(':');
}
