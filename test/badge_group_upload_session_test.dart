import 'dart:async';
import 'dart:typed_data';

import 'package:badgemagic/communication/badge_group_upload.dart';
import 'package:badgemagic/models/badge_group_layout.dart';
import 'package:badgemagic/others/globals.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:universal_ble/universal_ble.dart';

const sessionUuid = '0000f05c-0000-1000-8000-00805f9b34fb';
const capacityUuid = '0000f05b-0000-1000-8000-00805f9b34fb';
const macAddressUuid = '0000f05d-0000-1000-8000-00805f9b34fb';
const peerStatusUuid = '0000f05e-0000-1000-8000-00805f9b34fb';
const indexedUuid = '0000f058-0000-1000-8000-00805f9b34fb';

Uint8List _macAddress(int index) =>
    Uint8List.fromList([0x38, 0x3b, 0x26, 0xcc, 0x03, 0xc0 + index]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> upload(_SessionBle ble,
      {BadgeGroupUpload? uploader,
      int count = 4,
      bool parallel = false,
      Future<bool> Function(BleDevice, Object)? retryBadge}) {
    UniversalBle.setInstance(ble);
    return (uploader ?? BadgeGroupUpload()).upload(
      devices: [
        for (var i = 0; i < count; i++)
          BleDevice(deviceId: '$i', name: 'Badge $i')
      ],
      macAddresses: List.generate(count, _macAddress),
      frames: [List.generate(11 * count, (_) => List.filled(44, 7))],
      colorDepth: 3,
      parallel: parallel,
      retryBadge: retryBadge,
      layout: BadgeGroupLayout.vertical,
      frameDurationMs: 20,
      onProgress: (_, __) {},
      confirmStorage: (_) async => true,
    );
  }

  test('Configures selection zero as leader and starts it after followers',
      () async {
    final ble = _SessionBle();
    await upload(ble);
    expect(ble.saved, {'0', '1', '2', '3'});
    expect(ble.events.where((event) => event.endsWith(':begin')),
        ['0:begin', '1:begin', '2:begin', '3:begin']);
    expect(ble.roles, {'0': 1, '1': 2, '2': 2, '3': 2});
    expect(ble.groupSizes.values.toSet(), {4});
    expect(
      ble.leaderAddresses.values,
      everyElement([0x38, 0x3b, 0x26, 0xcc, 0x03, 0xc0]),
    );
    expect(
      ble.events.where((event) => event.endsWith(':peerBegin')),
      ['1:peerBegin', '2:peerBegin', '3:peerBegin', '0:peerBegin'],
    );
    final leaderStart = ble.events.indexOf('0:peerBegin');
    for (var i = 0; i < 4; i++) {
      expect(ble.events.indexOf('$i:disconnect'), greaterThan(leaderStart));
    }
    for (var i = 0; i < 4; i++) {
      expect(
        ble.events.indexOf('$i:configure'),
        lessThan(ble.events.indexOf('$i:save')),
      );
    }
    expect(ble.finished, isEmpty);
    expect(ble.events.where((event) => event.contains(':restart')), isEmpty);
  });

  test('Parallel uploads overlap and start followers before the leader',
      () async {
    final ble = _SessionBle(holdFirstUntilSecondSaved: true);
    await upload(ble, parallel: true);
    expect(ble.saved, {'0', '1', '2', '3'});
    expect(
        ble.events.indexOf('1:save'), lessThan(ble.events.indexOf('0:save')));
    expect(ble.events.where((event) => event.endsWith(':peerBegin')),
        ['1:peerBegin', '2:peerBegin', '3:peerBegin', '0:peerBegin']);
    expect(ble.finished, isEmpty);
  });

  test(
      'A parallel transfer failure keeps completed data and withholds shutdown',
      () async {
    final ble = _SessionBle(failUpload: '1');
    await expectLater(
        upload(ble, parallel: true), throwsA(isA<BadgeUploadException>()));
    expect(ble.saved, {'0', '2', '3'});
    expect(ble.finished, isEmpty);
    expect(ble.events.where((event) => event.endsWith(':peerBegin')), isEmpty);
  });

  test('A later upload failure preserves saved data and withholds peer start',
      () async {
    final ble = _SessionBle(failUpload: '1');
    await expectLater(
        upload(ble, count: 2), throwsA(isA<BadgeUploadException>()));
    expect(ble.saved, {'0'});
    expect(ble.finished, isEmpty);
    expect(ble.events.where((event) => event.endsWith(':peerBegin')), isEmpty);
    expect(ble.events.where((event) => event.contains(':restart')), isEmpty);
    expect(ble.events, contains('1:cancel'));
  });

  test('Cancellation after a saved badge withholds all-ready', () async {
    final uploader = BadgeGroupUpload();
    final ble = _SessionBle(onSecondBegin: uploader.cancel);
    await expectLater(upload(ble, uploader: uploader, count: 2),
        throwsA(isA<BadgeUploadCancelled>()));
    expect(ble.saved, {'0'});
    expect(ble.finished, isEmpty);
  });

  test('A missing single-badge restart confirmation prevents shutdown',
      () async {
    final ble = _SessionBle(wrongRestart: true);
    await expectLater(
        upload(ble, count: 1), throwsA(isA<BadgeUploadException>()));
    expect(ble.finished, isEmpty);
  });

  test('Rejects mixed firmware before writing any animation', () async {
    final ble = _SessionBle(oldDevice: '1');
    await expectLater(
        upload(ble, count: 2), throwsA(isA<BadgeUploadNeedsSessionFirmware>()));
    expect(ble.events, isEmpty);
  });

  test('Requires peer-sync firmware before multi-badge upload', () async {
    final ble = _SessionBle(peerSupported: false);
    await expectLater(
      upload(ble, count: 2),
      throwsA(isA<BadgeUploadNeedsPeerSyncFirmware>()),
    );
    expect(ble.events, isEmpty);
  });

  test('A partial finish failure does not invalidate saved animations',
      () async {
    final ble = _SessionBle(failFinish: '0');
    await expectLater(
        upload(ble, count: 1), throwsA(isA<BadgeUploadException>()));
    expect(ble.saved, {'0'});
    expect(ble.finished, isEmpty);
  });

  test('Retry resends only the failed badge while parallel peers finish',
      () async {
    final ble = _SessionBle(failUpload: '1');
    var retries = 0;
    await upload(ble, parallel: true, retryBadge: (device, error) async {
      expect(device.deviceId, '1');
      while (!ble.saved.contains('3')) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      retries++;
      ble.failUpload = null;
      return true;
    });
    expect(retries, 1);
    expect(ble.events.where((event) => event.endsWith(':peerBegin')),
        ['1:peerBegin', '2:peerBegin', '3:peerBegin', '0:peerBegin']);
    expect(ble.finished, isEmpty);
    for (final id in ['0', '2', '3']) {
      expect(ble.events.where((event) => event == '$id:begin'), hasLength(1));
    }
    expect(ble.events.where((event) => event == '1:begin'), hasLength(2));
  });

  test('Retry handles a badge that fails to start its upload session',
      () async {
    final ble = _SessionBle(failSessionStart: '1');
    var retries = 0;
    await upload(ble, retryBadge: (device, error) async {
      expect(device.deviceId, '1');
      retries++;
      ble.failSessionStart = null;
      return true;
    });
    expect(retries, 1);
    expect(ble.events.where((event) => event.endsWith(':peerBegin')),
        ['1:peerBegin', '2:peerBegin', '3:peerBegin', '0:peerBegin']);
    expect(ble.finished, isEmpty);
  });

  test('Sequential failure still allows the remaining badges to finish',
      () async {
    final ble = _SessionBle(failUpload: '1');
    await expectLater(upload(ble), throwsA(isA<BadgeUploadException>()));
    expect(ble.saved, {'0', '2', '3'});
    expect(ble.finished, isEmpty);
  });

  test('An older single badge still uses the original commit', () async {
    final ble = _SessionBle(oldDevice: '0');
    await upload(ble, count: 1);
    expect(ble.events, contains('0:legacyCommit'));
  });

  test('USB handoff retries a failed MAC read and arms the leader first',
      () async {
    final ble = _UsbSessionBle();
    UniversalBle.setInstance(ble);
    await BadgeGroupUpload()
        .startUsbGroup(123, [_macAddress(0), _macAddress(1)]);

    expect(ble.events.where((event) => event == 'scan'), hasLength(2));
    expect(ble.events.where((event) => event == 'stopScan'), hasLength(2));
    expect(ble.events.where((event) => event.endsWith(':mac')),
        ['1:mac', '0:mac', '1:mac']);
    expect(ble.events.indexOf('0:peerBegin'),
        lessThan(ble.events.indexOf('1:peerBegin')));
    expect(ble.events.where((event) => event.endsWith(':member0')),
        ['0:member0', '1:member0']);
  });

  test('USB handoff withholds all writes if a saved badge is missing',
      () async {
    final ble = _UsbSessionBle();
    UniversalBle.setInstance(ble);
    await expectLater(
      BadgeGroupUpload().startUsbGroup(123, [_macAddress(0), _macAddress(2)]),
      throwsA(isA<StateError>().having((error) => error.message, 'message',
          contains('Could not identify panel 2'))),
    );
    expect(ble.events.where((event) => event == 'scan'), hasLength(3));
    expect(ble.events.where((event) => event == 'stopScan'), hasLength(3));
    expect(ble.events.where((event) => event.endsWith(':mac')), hasLength(3));
  });
}

class _UsbSessionBle extends _SessionBle {
  bool _failedMacRead = false;

  _UsbSessionBle() {
    saved.addAll(['0', '1']);
    sessions.addAll({'0': 123, '1': 123});
    groupSizes.addAll({'0': 2, '1': 2});
  }

  @override
  Future<void> requestPermissions(
      {bool withAndroidFineLocation = false}) async {
    events.add('permission');
  }

  @override
  Future<AvailabilityState> getBluetoothAvailabilityState() async {
    events.add('adapter');
    return AvailabilityState.poweredOn;
  }

  @override
  Future<void> startScan(
      {ScanFilter? scanFilter, PlatformConfig? platformConfig}) async {
    events.add('scan');
    for (final id in ['1', '0']) {
      updateScanResult(BleDevice(deviceId: id, name: 'Badge $id'));
    }
  }

  @override
  Future<void> stopScan() async {
    events.add('stopScan');
  }

  @override
  Future<void> disconnect(String deviceId, {Duration? timeout}) async {
    await super.disconnect(deviceId, timeout: timeout);
    updateConnection(deviceId, false);
  }

  @override
  Future<Uint8List> readValue(
      String deviceId, String service, String characteristic,
      {Duration? timeout}) async {
    if (characteristic == macAddressUuid) {
      events.add('$deviceId:mac');
      if (deviceId == '1' && !_failedMacRead) {
        _failedMacRead = true;
        throw StateError('Future not complete');
      }
      return _macAddress(int.parse(deviceId));
    }
    return super.readValue(deviceId, service, characteristic, timeout: timeout);
  }

  @override
  Future<void> writeValue(
      String deviceId,
      String service,
      String characteristic,
      Uint8List value,
      BleOutputProperty bleOutputProperty) async {
    if (value[0] == 15) {
      expect(uint32(value, 1), sessions[deviceId]);
      final slot = value[5];
      expect(value.sublist(6), _macAddress(slot));
      events.add('$deviceId:member$slot');
    } else {
      await super.writeValue(
          deviceId, service, characteristic, value, bleOutputProperty);
    }
  }
}

class _SessionBle extends UniversalBlePlatform {
  final clock = Stopwatch()..start();
  final events = <String>[];
  final saved = <String>{};
  final finished = <String>{};
  final sessions = <String, int>{};
  final restarts = <String, int>{};
  final deadlines = <String, int>{};
  final roles = <String, int>{};
  final groupSizes = <String, int>{};
  final leaderAddresses = <String, List<int>>{};
  String? failUpload;
  String? failSessionStart;
  final String? failFinish, oldDevice;
  final bool wrongRestart;
  final bool peerSupported;
  final bool holdFirstUntilSecondSaved;
  final _secondSaved = Completer<void>();
  final void Function()? onSecondBegin;

  _SessionBle(
      {this.failUpload,
      this.failSessionStart,
      this.failFinish,
      this.oldDevice,
      this.wrongRestart = false,
      this.peerSupported = true,
      this.holdFirstUntilSecondSaved = false,
      this.onSecondBegin});

  // Distinct badge clocks, including a wrap during the test.
  int ticks(String id) =>
      (clock.elapsedMicroseconds ~/ 625 +
          (id == '0' ? 0xfffffc00 : int.parse(id) * 123456)) &
      0xffffffff;

  bool armed(String id) {
    final remaining = ((deadlines[id] ?? 0) - ticks(id)) & 0xffffffff;
    return deadlines.containsKey(id) && remaining > 0 && remaining < 0x80000000;
  }

  int uint32(Uint8List bytes, int offset) =>
      ByteData.sublistView(bytes).getUint32(offset, Endian.little);

  @override
  Future<BleConnectionState> getConnectionState(String deviceId) async =>
      BleConnectionState.connected;

  @override
  Future<void> disconnect(String deviceId, {Duration? timeout}) async {
    events.add('$deviceId:disconnect');
  }

  @override
  Future<List<BleService>> discoverServices(
          String deviceId, bool withDescriptors,
          {DiscoverServicesPlatformConfig? platformConfig}) async =>
      [
        BleService(ngServiceUuid, [
          BleCharacteristic(indexedUuid, [CharacteristicProperty.write], []),
          BleCharacteristic(capacityUuid, [CharacteristicProperty.read], []),
          if (deviceId != oldDevice)
            BleCharacteristic(sessionUuid, [CharacteristicProperty.read], []),
          if (peerSupported) ...[
            BleCharacteristic(
                macAddressUuid, [CharacteristicProperty.read], []),
            BleCharacteristic(
                peerStatusUuid, [CharacteristicProperty.read], []),
          ],
        ]),
      ];

  @override
  Future<Uint8List> readValue(
      String deviceId, String service, String characteristic,
      {Duration? timeout}) async {
    if (characteristic == capacityUuid) {
      return (ByteData(4)..setUint32(0, 266240, Endian.little))
          .buffer
          .asUint8List();
    }
    final bytes = ByteData(20)
      ..setUint8(0, 1)
      ..setUint8(
          1,
          (saved.contains(deviceId) ? 4 : 0) |
              (armed(deviceId) ? 8 : 0) |
              (finished.contains(deviceId) ? 16 : 0))
      ..setUint32(4, ticks(deviceId), Endian.little)
      ..setUint32(8, sessions[deviceId] ?? 0, Endian.little)
      ..setUint32(
          12, wrongRestart ? 99 : restarts[deviceId] ?? 0, Endian.little)
      ..setUint32(16, deadlines[deviceId] ?? 0, Endian.little);
    return bytes.buffer.asUint8List();
  }

  @override
  Future<void> writeValue(
      String deviceId,
      String service,
      String characteristic,
      Uint8List value,
      BleOutputProperty bleOutputProperty) async {
    switch (value[0]) {
      case 9:
        if (deviceId == failSessionStart) {
          throw StateError('Session start interrupted');
        }
        sessions[deviceId] = uint32(value, 1);
      case 8:
        events.add('$deviceId:begin');
        if (deviceId == '1') onSecondBegin?.call();
      case 7:
        if (deviceId == '0' && holdFirstUntilSecondSaved) {
          await _secondSaved.future;
        }
        if (deviceId == failUpload) throw StateError('Transfer interrupted');
      case 10:
        expect(uint32(value, 1), sessions[deviceId]);
        saved.add(deviceId);
        events.add('$deviceId:save');
        if (deviceId == '1' && !_secondSaved.isCompleted) {
          _secondSaved.complete();
        }
      case 11:
        expect(saved, contains(deviceId));
        expect(uint32(value, 1), sessions[deviceId]);
        restarts[deviceId] = uint32(value, 5);
        deadlines[deviceId] = uint32(value, 9);
        expect(armed(deviceId), isTrue);
        events.add('$deviceId:restart${restarts[deviceId]}');
      case 12:
        expect(armed(deviceId), isFalse);
        expect(uint32(value, 5), restarts[deviceId]);
        if (deviceId == failFinish) throw StateError('Finish interrupted');
        finished.add(deviceId);
        events.add('$deviceId:finish');
      case 13:
        expect(uint32(value, 1), sessions[deviceId]);
        groupSizes[deviceId] = value[5];
        roles[deviceId] = value[6];
        leaderAddresses[deviceId] = value.sublist(7, 13);
        events.add('$deviceId:configure');
      case 14:
        expect(uint32(value, 1), sessions[deviceId]);
        expect(saved, hasLength(groupSizes[deviceId]!));
        events.add('$deviceId:peerBegin');
      case 5:
        events.add('$deviceId:cancel');
      case 4:
        events.add('$deviceId:legacyCommit');
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
