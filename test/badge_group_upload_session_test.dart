import 'dart:async';
import 'dart:typed_data';

import 'package:badgemagic/communication/badge_group_upload.dart';
import 'package:badgemagic/models/badge_group_layout.dart';
import 'package:badgemagic/others/globals.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:universal_ble/universal_ble.dart';

const sessionUuid = '0000f05c-0000-1000-8000-00805f9b34fb';
const capacityUuid = '0000f05b-0000-1000-8000-00805f9b34fb';
const indexedUuid = '0000f058-0000-1000-8000-00805f9b34fb';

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

  test(
      'Uploads in order, restarts each completed cohort, then permits shutdown',
      () async {
    final ble = _SessionBle();
    await upload(ble);
    expect(ble.saved, {'0', '1', '2', '3'});
    expect(ble.events.where((event) => event.endsWith(':begin')),
        ['0:begin', '1:begin', '2:begin', '3:begin']);
    for (var restart = 1; restart <= 4; restart++) {
      expect(ble.events.where((event) => event.endsWith(':restart$restart')),
          [for (var i = 0; i < restart; i++) '$i:restart$restart']);
      if (restart < 4) {
        expect(ble.events.indexOf('${restart - 1}:restart$restart'),
            lessThan(ble.events.indexOf('$restart:begin')));
      }
    }
    expect(ble.finished, {'0', '1', '2', '3'});
    expect(ble.events.indexOf('3:restart4'),
        lessThan(ble.events.indexOf('0:finish')));
  });

  test(
      'Parallel uploads overlap and confirm a final group restart before shutdown',
      () async {
    final ble = _SessionBle(holdFirstUntilSecondSaved: true);
    await upload(ble, parallel: true);
    expect(ble.saved, {'0', '1', '2', '3'});
    expect(
        ble.events.indexOf('1:save'), lessThan(ble.events.indexOf('0:save')));
    expect(ble.events.where((event) => event.contains(':restart')),
        [for (var i = 0; i < 4; i++) '$i:restart4']);
    final firstRestart = ble.events.indexOf('0:restart4');
    for (var i = 0; i < 4; i++) {
      expect(ble.events.indexOf('$i:save'), lessThan(firstRestart));
      expect(ble.events.indexOf('$i:finish'), greaterThan(firstRestart));
    }
    expect(ble.finished, {'0', '1', '2', '3'});
  });

  test(
      'A parallel transfer failure keeps completed data and withholds shutdown',
      () async {
    final ble = _SessionBle(failUpload: '1');
    await expectLater(
        upload(ble, parallel: true), throwsA(isA<BadgeUploadException>()));
    expect(ble.saved, {'0', '2', '3'});
    expect(ble.finished, isEmpty);
    expect(ble.events.where((event) => event.contains(':restart')), isEmpty);
  });

  test(
      'A later upload failure preserves completed playback and withholds all-ready',
      () async {
    final ble = _SessionBle(failUpload: '1');
    await expectLater(
        upload(ble, count: 2), throwsA(isA<BadgeUploadException>()));
    expect(ble.saved, {'0'});
    expect(ble.finished, isEmpty);
    expect(ble.events, contains('0:restart1'));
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

  test('A missing restart confirmation prevents Bluetooth shutdown', () async {
    final ble = _SessionBle(wrongRestart: true);
    await expectLater(
        upload(ble, count: 2), throwsA(isA<BadgeUploadException>()));
    expect(ble.finished, isEmpty);
  });

  test('Rejects mixed firmware before writing any animation', () async {
    final ble = _SessionBle(oldDevice: '1');
    await expectLater(
        upload(ble, count: 2), throwsA(isA<BadgeUploadNeedsSessionFirmware>()));
    expect(ble.events, isEmpty);
  });

  test('A partial finish failure does not invalidate saved animations',
      () async {
    final ble = _SessionBle(failFinish: '1');
    await expectLater(
        upload(ble, count: 2), throwsA(isA<BadgeUploadException>()));
    expect(ble.saved, {'0', '1'});
    expect(ble.finished, {'0'});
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
    expect(ble.finished, {'0', '1', '2', '3'});
    for (final id in ['0', '2', '3']) {
      expect(ble.events.where((event) => event == '$id:begin'), hasLength(1));
    }
    expect(ble.events.where((event) => event == '1:begin'), hasLength(2));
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
}

class _SessionBle extends UniversalBlePlatform {
  final clock = Stopwatch()..start();
  final events = <String>[];
  final saved = <String>{};
  final finished = <String>{};
  final sessions = <String, int>{};
  final restarts = <String, int>{};
  final deadlines = <String, int>{};
  String? failUpload;
  final String? failFinish, oldDevice;
  final bool wrongRestart;
  final bool holdFirstUntilSecondSaved;
  final _secondSaved = Completer<void>();
  final void Function()? onSecondBegin;

  _SessionBle(
      {this.failUpload,
      this.failFinish,
      this.oldDevice,
      this.wrongRestart = false,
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
  Future<List<BleService>> discoverServices(
          String deviceId, bool withDescriptors,
          {DiscoverServicesPlatformConfig? platformConfig}) async =>
      [
        BleService(ngServiceUuid, [
          BleCharacteristic(indexedUuid, [CharacteristicProperty.write], []),
          BleCharacteristic(capacityUuid, [CharacteristicProperty.read], []),
          if (deviceId != oldDevice)
            BleCharacteristic(sessionUuid, [CharacteristicProperty.read], []),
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
      case 5:
        events.add('$deviceId:cancel');
      case 4:
        events.add('$deviceId:legacyCommit');
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
