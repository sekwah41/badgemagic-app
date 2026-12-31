import 'dart:typed_data';

import 'package:badgemagic/communication/badge_usb_upload.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('org.fossasia.badgemagic/usb_midi');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final device = BadgeUsbDevice(
    10,
    Uint8List.fromList([1, 2, 3, 4, 5, 6]),
    4096,
    0x0c,
    1024,
  );
  final animation = Uint8List(2070)..[3] = 0x33;

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('Verifies one badge and advances only after bulk acknowledgments',
      () async {
    final commands = <Uint8List>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      final command = call.arguments['bytes'] as Uint8List;
      commands.add(command);
      if (command.first != 3) return Uint8List.fromList([command.first, 0]);
      final offset = ByteData.sublistView(command).getUint32(5, Endian.little);
      return Uint8List.fromList(
          [3, 0, ...badgeUsbUint32(offset + command.length - 9)]);
    });

    final progress = <int>[];
    await BadgeUsbUpload().save(
      badge: device,
      document: animation,
      session: 42,
      panel: 1,
      count: 3,
      leader: Uint8List.fromList([6, 5, 4, 3, 2, 1]),
      cancelled: () => false,
      onProgress: (done, total) => progress.add(done),
    );
    expect(commands.map((command) => command.first), [
      2,
      ...List.filled(9, 3),
      4,
    ]);
    expect(
        commands
            .where((command) => command.first == 3)
            .map((command) => command.length - 9),
        [
          ...List.filled(8, 256),
          2,
        ]);
    expect(commands.first.sublist(22), [3, 2, 6, 5, 4, 3, 2, 1]);
    expect(progress,
        [for (var offset = 256; offset <= 2048; offset += 256) offset, 2050]);
  });

  test('Unexpected ack aborts the transfer without committing', () async {
    final commands = <int>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'devices') {
        return [
          {'source': 10}
        ];
      }
      final command = call.arguments['bytes'] as Uint8List;
      commands.add(command.first);
      return Uint8List.fromList([command.first, 0, 0, 0, 0, 0]);
    });

    await expectLater(
      BadgeUsbUpload().save(
        badge: device,
        document: animation,
        session: 42,
        panel: 0,
        count: 2,
        leader: device.mac,
        cancelled: () => false,
        onProgress: (_, __) => fail('A wrong offset must not advance progress'),
      ),
      throwsFormatException,
    );
    expect(commands, [2, 3, 5]);
  });

  test('Reads phase and result codes from peer radio diagnostics', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      final command = call.arguments['bytes'] as Uint8List;
      expect(command, [6]);
      return Uint8List.fromList([
        6,
        0,
        2,
        3,
        4,
        0,
        0x12,
        0x13,
        0,
        0,
        42,
        0,
        0,
        0,
        3,
      ]);
    });

    final result = await BadgeUsbUpload().readPeerDiagnostics(10);
    expect(result.role, 2);
    expect(result.phase, 4);
    expect(result.gattStatus, 0x13);
    expect(result.peerCount, 0);
    expect(result.session, 42);
    expect(result.groupSize, 3);
    expect(result.summary, contains('peer status read'));
    expect(result.summary, contains('failed'));
    expect(result.summary, contains('GATT 0x13'));
    expect(result.summary, contains('session 0x0000002a'));
  });
}
