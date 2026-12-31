import 'dart:typed_data';

import 'package:badgemagic/communication/badge_identity.dart';
import 'package:badgemagic/others/globals.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:universal_ble/universal_ble.dart';

const macAddressUuid = '0000f05d-0000-1000-8000-00805f9b34fb';

void main() {
  test('reads the firmware MAC characteristic for badge identity', () async {
    final ble = _IdentityBle();
    UniversalBle.setInstance(ble);
    final device = BleDevice(deviceId: 'badge-1', name: 'Badge');

    final address = await readBadgeMac(device);

    expect(address, [0x38, 0x3b, 0x26, 0xcc, 0x03, 0xc1]);
    expect(ble.readService, ngServiceUuid);
    expect(ble.readCharacteristic, macAddressUuid);
  });

  test('rejects firmware without a readable MAC characteristic', () async {
    final ble = _IdentityBle(exposesAddress: false);
    UniversalBle.setInstance(ble);

    await expectLater(
      readBadgeMac(BleDevice(deviceId: 'badge-1', name: 'Badge')),
      throwsA(isA<UnsupportedError>()),
    );
    expect(ble.readCharacteristic, isNull);
  });

  test('formats a six-byte MAC in the displayed byte order', () {
    expect(
      formatBadgeMac([0x38, 0x3b, 0x26, 0xcc, 0x03, 0xc1]),
      '38:3B:26:CC:03:C1',
    );
  });

  test('rejects invalid MAC lengths and byte values', () {
    expect(() => formatBadgeMac([1, 2, 3]), throwsFormatException);
    expect(
      () => formatBadgeMac([0, 0, 0, 0, 0, 0x100]),
      throwsFormatException,
    );
  });
}

class _IdentityBle extends UniversalBlePlatform {
  final bool exposesAddress;
  final Uint8List address = Uint8List.fromList(
    [0x38, 0x3b, 0x26, 0xcc, 0x03, 0xc1],
  );
  String? readService;
  String? readCharacteristic;

  _IdentityBle({this.exposesAddress = true});

  @override
  Future<BleConnectionState> getConnectionState(String deviceId) async =>
      BleConnectionState.connected;

  @override
  Future<List<BleService>> discoverServices(
    String deviceId,
    bool withDescriptors, {
    DiscoverServicesPlatformConfig? platformConfig,
  }) async =>
      [
        BleService(ngServiceUuid, [
          if (exposesAddress)
            BleCharacteristic(
              macAddressUuid,
              [CharacteristicProperty.read],
              [],
            ),
        ]),
      ];

  @override
  Future<Uint8List> readValue(
    String deviceId,
    String service,
    String characteristic, {
    Duration? timeout,
  }) async {
    readService = service;
    readCharacteristic = characteristic;
    return address;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
