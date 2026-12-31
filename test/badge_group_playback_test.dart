import 'dart:async';

import 'package:badgemagic/communication/badge_group_playback.dart';
import 'package:badgemagic/constants.dart';
import 'package:badgemagic/l10n/app_localizations.dart';
import 'package:badgemagic/models/badge_group_layout.dart';
import 'package:badgemagic/models/badge_group_device.dart';
import 'package:badgemagic/others/globals.dart';
import 'package:badgemagic/providers/draw_badge_provider.dart';
import 'package:badgemagic/providers/next_gen_provider.dart';
import 'package:badgemagic/view/widgets/badge_group_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:universal_ble/universal_ble.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final devices = [
    BleDevice(deviceId: 'left', name: 'Badge'),
    BleDevice(deviceId: 'right', name: 'Badge'),
  ];

  List<List<List<bool>>> frames() => [
        for (var row = 0; row < 2; row++)
          List.generate(
              badgePanelRows,
              (i) => List.generate(
                    2 * badgePanelColumns,
                    (col) =>
                        i == row &&
                        (col == badgePanelColumns - 1 ||
                            col == badgePanelColumns),
                  )),
      ];

  test('Encodes the pixels on either side of the panel boundary separately',
      () {
    final drawing = DrawBadgeProvider(cols: badgePanelColumns * 2);
    addTearDown(drawing.dispose);
    drawing.setCell(0, badgePanelColumns - 1, true);
    drawing.setCell(10, badgePanelColumns, true);

    final left = NgCommand.streamFrame(drawing.snapshot());
    final right = NgCommand.streamFrame(drawing.snapshot(), panel: 1);
    expect(left, hasLength(89));
    expect(right, hasLength(89));
    expect(left.first, 0x03);
    expect(left.sublist(1, 87), everyElement(0));
    expect(left.sublist(87), [1, 0]);
    expect(right.sublist(1, 3), [0, 4]);
    expect(right.sublist(3), everyElement(0));
  });

  test('Waits for both badges before advancing and returns them to normal mode',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final ble = _TestBle();
    UniversalBle.setInstance(ble);
    addTearDown(() async {
      debugDefaultTargetPlatformOverride = null;
      await ble.frames.close();
    });
    final playback = BadgeGroupPlayback();
    final progress = <int>[];
    final firstFrame = ble.frames.stream.take(2).toList();

    final done = playback.play(
      devices: devices,
      frames: frames(),
      frameDuration: Duration.zero,
      onFrame: progress.add,
    );
    expect(await firstFrame, unorderedEquals(['left', 'right']));
    expect(ble.frameWrites['left']!.single.sublist(87), [1, 0]);
    expect(ble.frameWrites['right']!.single.sublist(1, 3), [1, 0]);
    final secondFrame = ble.frames.stream.take(2).toList();
    ble.ack('left');
    await Future<void>.delayed(Duration.zero);
    expect(progress, isEmpty);
    expect(ble.frameWrites['left'], hasLength(1));

    ble.ack('right');
    expect(await secondFrame, unorderedEquals(['left', 'right']));
    expect(progress, [0]);
    expect(ble.frameWrites['left']!.last.sublist(87), [2, 0]);
    expect(ble.frameWrites['right']!.last.sublist(1, 3), [2, 0]);

    playback.stop();
    ble.ack('left');
    ble.ack('right');
    await done;
    expect(ble.leftStreaming, unorderedEquals(['left', 'right']));
    expect(ble.connected, isEmpty);
  });

  test('Streams the upper and lower rows to the corresponding badges',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final ble = _TestBle();
    UniversalBle.setInstance(ble);
    final drawing = DrawBadgeProvider(rows: badgePanelRows * 2);
    addTearDown(() async {
      debugDefaultTargetPlatformOverride = null;
      drawing.dispose();
      await ble.frames.close();
    });
    drawing.setCell(badgePanelRows - 1, 0, true);
    drawing.setCell(badgePanelRows, 0, true);

    final playback = BadgeGroupPlayback();
    final sent = ble.frames.stream.take(2).toList();
    final done = playback.play(
      devices: devices,
      layout: BadgeGroupLayout.vertical,
      frames: [drawing.snapshot()],
      frameDuration: Duration.zero,
      onFrame: (_) => playback.stop(),
    );
    await sent;
    expect(ble.frameWrites['left']!.single.sublist(1, 3), [0, 4]);
    expect(ble.frameWrites['right']!.single.sublist(1, 3), [1, 0]);
    ble.ack('left');
    ble.ack('right');
    await done;
  });

  test(
      'Leaves both badges and preserves a pre-existing link after a frame error',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final ble = _TestBle()..connected.add('right');
    UniversalBle.setInstance(ble);
    addTearDown(() async {
      debugDefaultTargetPlatformOverride = null;
      await ble.frames.close();
    });
    final firstFrame = ble.frames.stream.take(2).toList();
    final done = BadgeGroupPlayback().play(
      devices: devices,
      frames: frames(),
      frameDuration: Duration.zero,
      onFrame: (_) => fail('A rejected frame should not advance playback'),
    );
    final failed = expectLater(done, throwsA(isA<BadgePlaybackException>()));
    await firstFrame;
    ble.ack('left', 0xff);
    ble.ack('right');
    await failed;
    expect(ble.leftStreaming, unorderedEquals(['left', 'right']));
    expect(ble.connected, {'right'});
  });

  testWidgets(
      'Returns selected badges in top-to-bottom order on a short screen',
      (tester) async {
    tester.view.physicalSize = const Size(680, 320);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final ble = _TestBle(discoveries: [
      BleDevice(
          deviceId: 'bottom', name: 'Bottom badge', services: [serviceUuid]),
      BleDevice(deviceId: 'top', name: 'Top badge', services: [serviceUuid]),
    ]);
    UniversalBle.setInstance(ble);
    addTearDown(ble.frames.close);
    List<BadgeGroupDevice>? ordered;
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      home: Scaffold(
        body: Builder(
            builder: (context) => TextButton(
                  onPressed: () async {
                    ordered = await showDialog<List<BadgeGroupDevice>>(
                      context: context,
                      builder: (_) => const BadgeGroupPicker(
                        count: 2,
                        layout: BadgeGroupLayout.vertical,
                      ),
                    );
                  },
                  child: const Text('Open picker'),
                )),
      ),
    ));
    await tester.tap(find.text('Open picker'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('Choose badges'), findsOneWidget);
    expect(
        find.text('Select 2 badges in top-to-bottom order.'), findsOneWidget);
    await tester.ensureVisible(find.text('Top badge'));
    await tester.pump();
    await tester.tap(find.text('Top badge'));
    await tester.pump();
    await tester.ensureVisible(find.text('Bottom badge'));
    await tester.pump();
    await tester.tap(find.text('Bottom badge'));
    await tester.pump();
    final playButton = find.widgetWithText(FilledButton, 'Play on badges');
    expect(tester.widget<FilledButton>(playButton).onPressed, isNotNull);
    await tester.tap(playButton);
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();

    expect(ordered?.map((badge) => badge.device.deviceId), ['top', 'bottom']);
    expect(tester.takeException(), isNull);
  });
}

class _TestBle extends UniversalBlePlatform {
  final frames = StreamController<String>.broadcast();
  final frameWrites = <String, List<Uint8List>>{};
  final connected = <String>{};
  final leftStreaming = <String>[];
  final List<BleDevice> discoveries;

  _TestBle({this.discoveries = const []});

  @override
  Future<void> startScan(
      {ScanFilter? scanFilter, PlatformConfig? platformConfig}) async {
    for (final device in discoveries) {
      updateScanResult(device);
    }
  }

  @override
  Future<void> stopScan() async {}

  void ack(String id, [int status = 0]) {
    updateCharacteristicValue(
        id, ngNotifyCharUuid, Uint8List.fromList([status]), null,
        serviceId: ngServiceUuid);
  }

  @override
  Future<BleConnectionState> getConnectionState(String deviceId) async =>
      connected.contains(deviceId)
          ? BleConnectionState.connected
          : BleConnectionState.disconnected;

  @override
  Future<void> connect(
    String deviceId, {
    Duration? connectionTimeout,
    bool autoConnect = false,
    ConnectionPlatformConfig? platformConfig,
  }) async {
    connected.add(deviceId);
    updateConnection(deviceId, true);
  }

  @override
  Future<void> disconnect(String deviceId) async {
    connected.remove(deviceId);
    updateConnection(deviceId, false);
  }

  @override
  Future<List<BleService>> discoverServices(
          String deviceId, bool withDescriptors,
          {DiscoverServicesPlatformConfig? platformConfig}) async =>
      [
        BleService(ngServiceUuid, [
          BleCharacteristic(
              ngWriteCharUuid, [CharacteristicProperty.write], []),
          BleCharacteristic(
              ngNotifyCharUuid, [CharacteristicProperty.notify], []),
        ]),
      ];

  @override
  Future<void> setNotifiable(String deviceId, String service,
      String characteristic, BleInputProperty bleInputProperty) async {}

  @override
  Future<void> writeValue(
      String deviceId,
      String service,
      String characteristic,
      Uint8List value,
      BleOutputProperty bleOutputProperty) async {
    if (value.first == 0x03) {
      frameWrites.putIfAbsent(deviceId, () => []).add(value);
      frames.add(deviceId);
    } else if (value[1] == 0) {
      ack(deviceId);
    } else {
      leftStreaming.add(deviceId);
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
