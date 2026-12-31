import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:badgemagic/communication/badge_identity.dart';
import 'package:badgemagic/models/badge_group_layout.dart';
import 'package:badgemagic/models/badge_group_document.dart';
import 'package:badgemagic/models/data.dart';
import 'package:badgemagic/models/messages.dart';
import 'package:badgemagic/models/mode.dart';
import 'package:badgemagic/models/speed.dart';
import 'package:badgemagic/others/app_logger.dart';
import 'package:badgemagic/others/data_to_bytearray_converter.dart';
import 'package:badgemagic/others/globals.dart';
import 'package:universal_ble/universal_ble.dart';

const int badgeGroupUploadFrameLimit = 32;
const _sessionUuid = '0000f05c-0000-1000-8000-00805f9b34fb';
const _capacityV3Uuid = '0000f05b-0000-1000-8000-00805f9b34fb';
const _capacityV2Uuid = '0000f05a-0000-1000-8000-00805f9b34fb';
const _badgeMacUuid = '0000f05d-0000-1000-8000-00805f9b34fb';
const _peerStatusUuid = '0000f05e-0000-1000-8000-00805f9b34fb';
const _indexedHeaderSize = 20;
const _indexedFrameSize = 61;
const _checkpointInterval = 16;
const _capacityUuid = '0000f059-0000-1000-8000-00805f9b34fb';
const _indexedWriteUuid = '0000f058-0000-1000-8000-00805f9b34fb';

class BadgePeerStatus {
  final String address;
  final String label;
  const BadgePeerStatus(this.address, this.label);
}

class BadgeUploadNeedsIndexedFirmware implements Exception {
  const BadgeUploadNeedsIndexedFirmware();
}

class BadgeUploadNeedsSessionFirmware implements Exception {
  const BadgeUploadNeedsSessionFirmware();
}

class BadgeUploadNeedsPeerSyncFirmware implements Exception {
  const BadgeUploadNeedsPeerSyncFirmware();
}

class BadgeUploadNeedsDepthFirmware implements Exception {
  const BadgeUploadNeedsDepthFirmware();
}

class BadgeUploadStorageExceeded implements Exception {
  const BadgeUploadStorageExceeded();
}

class BadgeStorageInfo {
  final BleDevice device;
  final int requiredBytes;
  final int capacityBytes;
  const BadgeStorageInfo(this.device, this.requiredBytes, this.capacityBytes);
}

class BadgeStorageReportUnavailable implements Exception {
  final BleDevice device;
  const BadgeStorageReportUnavailable(this.device);
}

class BadgeUploadCancelled implements Exception {
  const BadgeUploadCancelled();
}

class BadgeUploadException implements Exception {
  final BleDevice device;
  final Object cause;

  const BadgeUploadException(this.device, this.cause);

  @override
  String toString() => 'Badge ${device.deviceId}: $cause';
}

/// Saves badge animations, then starts multi-badge playback through the leader.
/// A single badge retains its phone-coordinated restart flow.
class BadgeGroupUpload {
  final _cancelled = Completer<void>();
  final _clock = Stopwatch()..start();

  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }

  Future<void> upload({
    required List<BleDevice> devices,
    List<Uint8List?>? macAddresses,
    required List<List<List<int>>> frames,
    int colorDepth = 1,
    bool parallel = false,
    Future<bool> Function(BleDevice device, Object error)? retryBadge,
    required BadgeGroupLayout layout,
    required int frameDurationMs,
    required void Function(int completed, int total) onProgress,
    required Future<bool> Function(List<BadgeStorageInfo>) confirmStorage,
  }) async {
    if (frames.isEmpty) throw ArgumentError('Animation has no frames');
    if (devices.isEmpty) throw ArgumentError('No badges selected');

    final selectedMacs =
        macAddresses ?? List<Uint8List?>.filled(devices.length, null);
    if (selectedMacs.length != devices.length ||
        devices.length > 1 &&
            selectedMacs
                .any((address) => address == null || address.length != 6)) {
      throw const BadgeUploadNeedsPeerSyncFirmware();
    }

    final links = devices.map(_UploadBadge.new).toList();
    var indexedStarted = false;
    var indexedCommitted = false;
    try {
      await Future.wait(links.map((link) => link.prepare()));
      _checkCancelled();
      if (colorDepth > 1 &&
          links.any((link) => !link.supportsV3 || !link.supportsIndexed)) {
        throw const BadgeUploadNeedsDepthFirmware();
      }
      if (links.length > 1 && links.any((link) => !link.supportsSession)) {
        throw const BadgeUploadNeedsSessionFirmware();
      }
      if (links.length > 1 && links.any((link) => !link.supportsPeerSync)) {
        throw const BadgeUploadNeedsPeerSyncFirmware();
      }
      final indexed = links.every((link) => link.supportsIndexed);
      if (indexed) {
        final animations = [
          for (var panel = 0; panel < links.length; panel++)
            IndexedBadgeAnimation.levels(
              frames,
              panel,
              layout,
              supportsV2: links[panel].supportsV2,
              colorDepth: colorDepth,
            ),
        ];
        final capacities = await Future.wait(
          links.map((link) => link.readCapacity()),
        );
        final storage = [
          for (var i = 0; i < links.length; i++)
            BadgeStorageInfo(
                devices[i], animations[i].storageSize, capacities[i]),
        ];
        _checkCancelled();
        if (!await confirmStorage(storage)) throw const BadgeUploadCancelled();
        _checkCancelled();
        if (storage.any((item) => item.requiredBytes > item.capacityBytes)) {
          throw const BadgeUploadStorageExceeded();
        }
        final documents = [
          for (final animation in animations) animation.encode(frameDurationMs),
        ];
        final total = documents.fold<int>(
          0,
          (sum, data) => sum + data.length - _indexedHeaderSize,
        );
        var completed = 0;
        indexedStarted = true;
        if (links.every((link) => link.supportsSession)) {
          final session = math.Random.secure().nextInt(0xffffffff) + 1;
          var retryPrompts = Future<void>.value();
          Future<void> transferPanel(int panel) async {
            var transferred = 0;
            var reconnect = false;
            while (true) {
              _checkCancelled();
              try {
                if (reconnect) {
                  await links[panel].prepare();
                }
                await links[panel].writeIndexed([9, ..._uint32(session)]);
                await _stageIndexed(links[panel], documents[panel], (count) {
                  transferred += count;
                  completed += count;
                  onProgress(completed, total);
                });
                _checkCancelled();
                if (links.length > 1) {
                  await links[panel].writeIndexed([
                    13,
                    ..._uint32(session),
                    links.length,
                    panel == 0 ? 1 : 2,
                    ...selectedMacs.first!,
                  ]);
                }
                await links[panel].writeIndexed([3]);
                await links[panel].writeIndexed([10, ..._uint32(session)]);
                return;
              } on BadgeUploadException catch (error) {
                if (retryBadge == null) rethrow;
                var retry = false;
                retryPrompts = retryPrompts.then((_) async {
                  _checkCancelled();
                  retry = await retryBadge(links[panel].device, error);
                });
                await retryPrompts;
                if (!retry) rethrow;
                _checkCancelled();
                completed -= transferred;
                transferred = 0;
                onProgress(completed, total);
                reconnect = true;
              }
            }
          }

          if (parallel) {
            await Future.wait([
              for (var panel = 0; panel < links.length; panel++)
                transferPanel(panel),
            ]);
          } else {
            final savedLinks = <_UploadBadge>[];
            BadgeUploadException? failure;
            for (var panel = 0; panel < links.length; panel++) {
              try {
                await transferPanel(panel);
              } on BadgeUploadException catch (error) {
                failure ??= error;
                continue;
              }
              savedLinks.add(links[panel]);
              if (links.length == 1) {
                await _restartTogether(savedLinks, session, savedLinks.length);
              }
            }
            if (failure != null) throw failure;
          }
          _checkCancelled();
          if (links.length > 1) {
            await _startPeerGroup(links, session);
          } else if (parallel) {
            await _restartTogether(links, session, 1);
          }
          // A single saved badge still uses the phone-coordinated restart.
          if (links.length == 1) {
            await Future.wait(links.map((link) => link.writeIndexed(
                [12, ..._uint32(session), ..._uint32(links.length)])));
          }
        } else {
          // Retain single-badge compatibility with older indexed firmware.
          await _stageIndexed(links.single, documents.single, (count) {
            completed += count;
            onProgress(completed, total);
          });
          _checkCancelled();
          await links.single.writeIndexed([3]);
          await links.single.writeIndexed([4]);
        }
        indexedCommitted = true;
        return;
      }
      if (frames.length > badgeGroupUploadFrameLimit) {
        throw const BadgeUploadNeedsIndexedFirmware();
      }
      final binaryFrames = [
        for (final frame in frames)
          [
            for (final row in frame)
              row.map((level) => badgePixelLevel(level, 1) != 0).toList()
          ],
      ];
      final packets = [
        for (var panel = 0; panel < devices.length; panel++)
          _packetsForPanel(
            frames: binaryFrames,
            panel: panel,
            layout: layout,
            frameDurationMs: frameDurationMs,
          ),
      ];
      final totals = packets.fold<int>(0, (sum, p) => sum + p.length);
      var completed = 0;
      final stagedPacketCount = packets.first.length - 1;
      for (var packetIndex = 0;
          packetIndex < stagedPacketCount;
          packetIndex++) {
        _checkCancelled();
        await Future.wait([
          for (var i = 0; i < links.length; i++)
            links[i].write(packets[i][packetIndex]),
        ]);
        completed += links.length;
        onProgress(completed, totals);
        if (packetIndex + 1 < stagedPacketCount) {
          await Future.any([
            Future<void>.delayed(const Duration(milliseconds: 120)),
            _cancelled.future,
          ]);
        }
      }

      _checkCancelled();
      // The final write is issued to all links in one event-loop turn.
      final results = await Future.wait([
        for (var i = 0; i < links.length; i++)
          links[i]
              .write(packets[i].last)
              .then<Object?>((_) => null, onError: (Object error) => error),
      ]);
      completed += links.length;
      onProgress(completed, totals);
      final failed = results.indexWhere((result) => result is Object);
      if (failed >= 0) {
        throw BadgeUploadException(devices[failed], results[failed]!);
      }
    } on BadgeStorageReportUnavailable {
      rethrow;
    } on BadgeUploadNeedsSessionFirmware {
      rethrow;
    } on BadgeUploadNeedsPeerSyncFirmware {
      rethrow;
    } on BadgeUploadNeedsDepthFirmware {
      rethrow;
    } on BadgeUploadNeedsIndexedFirmware {
      rethrow;
    } on BadgeUploadStorageExceeded {
      rethrow;
    } on BadgeUploadCancelled {
      rethrow;
    } on BadgeUploadException {
      rethrow;
    } catch (error) {
      final failed = links.indexWhere((link) => link.lastError != null);
      throw BadgeUploadException(
        failed < 0 ? devices.first : devices[failed],
        failed < 0 ? error : links[failed].lastError!,
      );
    } finally {
      if (indexedStarted && !indexedCommitted) {
        await Future.wait(links.map((link) => link.cancelIndexed()));
      }
      await Future.wait(links.map((link) => link.close()));
    }
  }

  static List<int> _uint32(int value) => [
        for (var byte = 0; byte < 4; byte++) (value >> (byte * 8)) & 255,
      ];

  /// Matches iOS Bluetooth identifiers to the saved USB roster using GATT.
  Future<void> startUsbGroup(int session, List<Uint8List> roster) async {
    final addresses = roster.map(formatBadgeMac).toList();
    final candidates = <String, BleDevice>{};
    final resolved = <String>{};
    final matches = <String, BleDevice>{};
    // A badge can take several seconds to restart advertising after USB save.
    // Rescan instead of relying on the first short advertisement window.
    for (var attempt = 0; attempt < 3; attempt++) {
      final discovered = await _scanUsbGroup();
      for (final device in discovered) {
        candidates[device.deviceId] = device;
      }
      for (final device in candidates.values) {
        if (resolved.contains(device.deviceId)) continue;
        _checkCancelled();
        if (await _matchUsbBadge(device, addresses, matches)) {
          resolved.add(device.deviceId);
        }
      }
      if (matches.length == addresses.length) break;
    }
    _checkCancelled();
    final missing = addresses.indexWhere((mac) => !matches.containsKey(mac));
    if (missing >= 0) {
      throw StateError(
        'Could not identify panel ${missing + 1} (${addresses[missing]}) over '
        'Bluetooth. Keep every badge powered on and try Start group sync again.',
      );
    }
    final links = [
      for (final address in addresses) _UploadBadge(matches[address]!),
    ];
    await _stageUsbGroup(links, session, roster);
  }

  Future<List<BadgePeerStatus>> checkUsbGroup(
      int session, List<Uint8List> roster) async {
    final addresses = roster.map(formatBadgeMac).toList();
    final discovered = await _scanUsbGroup();
    final matches = <String, BleDevice>{};
    for (final device in discovered) {
      _checkCancelled();
      try {
        final address = formatBadgeMac(await readBadgeMac(device));
        if (addresses.contains(address)) matches[address] = device;
      } catch (error, stack) {
        logger.w('Could not identify a badge for sync status',
            error: error, stackTrace: stack);
      }
    }
    final status = <BadgePeerStatus>[];
    for (var panel = 0; panel < addresses.length; panel++) {
      final address = addresses[panel];
      final device = matches[address];
      if (device == null) {
        status.add(BadgePeerStatus(
            address, 'Panel ${panel + 1}: not found over Bluetooth'));
        continue;
      }
      final badge = _UploadBadge(device);
      try {
        await badge.prepare();
        final sessionStatus = await badge.readSession();
        if (!sessionStatus.saved || sessionStatus.session != session) {
          status.add(BadgePeerStatus(address,
              'Panel ${panel + 1}: saved animation session does not match'));
          continue;
        }
        final peerStatus = await UniversalBle.read(
            device.deviceId, ngServiceUuid, _peerStatusUuid,
            timeout: const Duration(seconds: 5));
        if (peerStatus.length != 13 ||
            ByteData.sublistView(peerStatus).getUint32(1, Endian.little) !=
                session) {
          status.add(BadgePeerStatus(address,
              'Panel ${panel + 1}: peer status unavailable or session differs'));
          continue;
        }
        final state = peerStatus[0];
        final label = switch (state) {
          1 => 'waiting for the other badges to join',
          2 => 'all followers joined, scheduled to start',
          3 => 'group sync failed',
          4 => 'playing with the group',
          _ => 'unknown peer state $state',
        };
        status.add(BadgePeerStatus(address, 'Panel ${panel + 1}: $label'));
      } catch (error) {
        status.add(BadgePeerStatus(address,
            'Panel ${panel + 1}: could not read Bluetooth status ($error)'));
      } finally {
        await badge.close();
      }
    }
    return status;
  }

  Future<List<BleDevice>> _scanUsbGroup() async {
    try {
      await UniversalBle.requestPermissions();
      final state = await UniversalBle.getBluetoothAvailabilityState();
      if (state != AvailabilityState.poweredOn) {
        throw StateError('Turn on Bluetooth and allow access for Badge Magic.');
      }
    } catch (error) {
      throw StateError('Bluetooth is unavailable for group sync. $error');
    }
    _checkCancelled();

    final discovered = <String, BleDevice>{};
    final scanFinished = Completer<void>();
    Object? scanError;
    final subscription = UniversalBle.scanStream.listen((device) {
      if (device.connectable != false) discovered[device.deviceId] = device;
    }, onError: (Object error) {
      scanError = error;
      if (!scanFinished.isCompleted) scanFinished.complete();
    });
    Timer? timer;
    var scanning = false;
    try {
      await UniversalBle.startScan(
        scanFilter: ScanFilter(withServices: [serviceUuid, ngServiceUuid]),
        skipDuplicates: true,
      );
      scanning = true;
      timer = Timer(const Duration(seconds: 4), () {
        if (!scanFinished.isCompleted) scanFinished.complete();
      });
      await Future.any([scanFinished.future, _cancelled.future]);
      if (scanError != null) throw scanError!;
    } catch (error) {
      throw StateError(
          'Could not scan for saved badges over Bluetooth. $error');
    } finally {
      timer?.cancel();
      await subscription.cancel();
      if (scanning) {
        try {
          await UniversalBle.stopScan();
        } catch (error) {
          logger.w('Could not stop the group Bluetooth scan: $error');
        }
      }
    }
    return discovered.values.toList();
  }

  // A false result means the BLE operation failed and can be retried once.
  Future<bool> _matchUsbBadge(BleDevice device, List<String> addresses,
      Map<String, BleDevice> matches) async {
    try {
      final mac = formatBadgeMac(await readBadgeMac(device));
      if (addresses.contains(mac)) matches[mac] = device;
      return true;
    } on UnsupportedError {
      // Service discovery can briefly return an incomplete database just
      // after a badge restarts advertising. Leave it eligible for the next
      // scan round instead of permanently ruling it out on the first read.
      return false;
    } catch (error, stack) {
      logger.w('Could not identify USB badge ${device.deviceId} over Bluetooth',
          error: error, stackTrace: stack);
      return false;
    }
  }

  Future<void> _stageUsbGroup(
      List<_UploadBadge> links, int session, List<Uint8List> roster) async {
    final id = _uint32(session);
    // Prepare the full roster on every badge before arming any of them.
    for (var panel = 0; panel < links.length; panel++) {
      _checkCancelled();
      final link = links[panel];
      try {
        await link.prepare();
        final status = await link.readSession();
        if (!link.supportsPeerSync ||
            !status.saved ||
            status.session != session) {
          throw StateError(
              'Panel ${panel + 1} no longer has this USB upload session.');
        }
        for (var slot = 0; slot < roster.length; slot++) {
          await link.writeIndexed([15, ...id, slot, ...roster[slot]]);
        }
      } catch (error) {
        throw StateError('Could not prepare panel ${panel + 1}: $error');
      } finally {
        await link.close();
      }
    }
    // Arm the leader before followers can discover it. If a follower connects
    // while the leader is still unarmed, it can occupy the leader's radio and
    // suppress advertising before the phone sends the leader's begin command.
    for (final panel in [0, ...List.generate(links.length - 1, (i) => i + 1)]) {
      _checkCancelled();
      final link = links[panel];
      try {
        await link.prepare();
        await link.writeIndexed([14, ...id]);
        await link.disconnect(force: true);
      } catch (error) {
        throw StateError('Could not start panel ${panel + 1}: $error');
      } finally {
        await link.close();
      }
    }
  }

  Future<void> _startPeerGroup(List<_UploadBadge> links, int session) async {
    final request = [14, ..._uint32(session)];
    for (final follower in links.skip(1)) {
      _checkCancelled();
      await follower.writeIndexed(request);
    }
    _checkCancelled();
    await links.first.writeIndexed(request);
    await Future.wait(links.map((link) => link.disconnect(force: true)));
    _checkCancelled();
  }

  Future<void> _restartTogether(
      List<_UploadBadge> links, int session, int restart) async {
    // Use the shortest of three round trips to reduce asymmetric queue delay.
    final offsets = <int>[];
    var slowest = 0;
    for (final link in links) {
      var shortest = 0x7fffffff;
      var offset = 0;
      for (var sample = 0; sample < 3; sample++) {
        _checkCancelled();
        final before = _clock.elapsedMicroseconds;
        final status = await link.readSession();
        final after = _clock.elapsedMicroseconds;
        if (status.session != session || !status.saved || status.finished) {
          throw BadgeUploadException(link.device,
              StateError('The badge has no saved animation for this upload'));
        }
        if (after - before < shortest) {
          shortest = after - before;
          offset = status.clock - ((before + after) ~/ 2 ~/ 625);
        }
      }
      offsets.add(offset);
      slowest = math.max(slowest, shortest);
    }
    _checkCancelled();
    final lead = math.max(1000000, slowest * 4 + 500000);
    if (lead > 8000000) {
      throw StateError('Bluetooth is too slow to schedule a group restart');
    }
    final targetMicros = _clock.elapsedMicroseconds + lead;
    final targetTicks = targetMicros ~/ 625;
    final deadlines = [
      for (final offset in offsets) (targetTicks + offset) & 0xffffffff
    ];
    await Future.wait([
      for (var i = 0; i < links.length; i++)
        links[i].writeIndexed([
          11,
          ..._uint32(session),
          ..._uint32(restart),
          ..._uint32(deadlines[i]),
        ]),
    ]);
    final wait = targetMicros + 100000 - _clock.elapsedMicroseconds;
    if (wait > 0) {
      await Future.any([
        Future<void>.delayed(Duration(microseconds: wait)),
        _cancelled.future,
      ]);
    }
    _checkCancelled();
    await Future.wait([
      for (var i = 0; i < links.length; i++)
        links[i].readSession().then((status) {
          if (status.session != session ||
              !status.saved ||
              status.armed ||
              status.finished ||
              status.restart != restart ||
              status.deadline != deadlines[i]) {
            throw BadgeUploadException(links[i].device,
                StateError('The badge did not confirm the scheduled restart'));
          }
        }),
    ]);
  }

  Future<void> _stageIndexed(
    _UploadBadge link,
    Uint8List document,
    void Function(int) progress,
  ) async {
    final version2 = link.supportsV2;
    final chunkSize = version2 ? 15 : 16;
    await link.writeIndexed([
      document[3] == 0x33
          ? 8
          : version2
              ? 6
              : 1,
      ...document.sublist(4, _indexedHeaderSize),
    ]);
    for (var start = _indexedHeaderSize;
        start < document.length;
        start += chunkSize) {
      _checkCancelled();
      final offset = start - _indexedHeaderSize;
      final end = (start + chunkSize).clamp(0, document.length);
      await link.writeIndexed([
        version2 ? 7 : 2,
        offset & 255,
        (offset >> 8) & 255,
        if (version2) ...[(offset >> 16) & 255, (offset >> 24) & 255],
        ...document.sublist(start, end),
      ]);
      progress(end - start);
    }
  }

  void _checkCancelled() {
    if (_cancelled.isCompleted) throw const BadgeUploadCancelled();
  }

  static List<List<int>> _packetsForPanel({
    required List<List<List<bool>>> frames,
    required int panel,
    required BadgeGroupLayout layout,
    required int frameDurationMs,
  }) {
    final speed = _speedForDuration(frameDurationMs);
    final tiles = <String>[];
    for (final frame in frames) {
      final physicalFrame = layout.rearrangeFrame(
        frame,
        from: layout,
        panels: layout == BadgeGroupLayout.horizontal
            ? frame.first.length ~/ 44
            : frame.length ~/ 11,
      );
      final origin = layout.panelOrigin(panel);
      for (var block = 0; block < 6; block++) {
        final bytes = StringBuffer();
        for (var row = 0; row < 11; row++) {
          var bits = 0;
          for (var col = 0; col < 8; col++) {
            final panelColumn = block * 8 + col;
            if (panelColumn < 44 &&
                physicalFrame[origin.row + row][origin.column + panelColumn]) {
              bits |= 1 << (7 - col);
            }
          }
          bytes.write(bits.toRadixString(16).padLeft(2, '0'));
        }
        tiles.add(bytes.toString());
      }
    }

    final data = Data(
      messages: [Message(text: tiles, mode: Mode.animation, speed: speed)],
    );
    final allPackets = DataToByteArrayConverter().convert(data);
    final payloadBytes = tiles.length * 11;
    final packetCount = (64 + payloadBytes + 15) ~/ 16;
    return allPackets.take(packetCount).toList();
  }

  static Speed _speedForDuration(int frameDurationMs) {
    // Stock badge animation rates are discrete. Pick the closest documented
    // hardware interval to the editor preview duration.
    const intervalsMs = [833, 769, 500, 417, 357, 222, 133, 67];
    var selected = 0;
    for (var i = 1; i < intervalsMs.length; i++) {
      if ((intervalsMs[i] - frameDurationMs).abs() <
          (intervalsMs[selected] - frameDurationMs).abs()) {
        selected = i;
      }
    }
    return Speed.values[selected];
  }
}

/// A frame dictionary and timeline for one physical badge.
class IndexedBadgeAnimation {
  final bool supportsV2;
  final int colorDepth;
  int get _frameSize => _indexedFrameSize * colorDepth;
  final _unique = <Uint8List>[];
  final _timeline = <int>[];
  List<Uint8List>? _xorRecords;
  int _recordBytes = 0;

  IndexedBadgeAnimation(
    List<List<List<bool>>> frames,
    int panel,
    BadgeGroupLayout layout, {
    bool supportsV2 = true,
  }) : this.levels(
          [
            for (final frame in frames)
              [for (final row in frame) row.map((on) => on ? 7 : 0).toList()]
          ],
          panel,
          layout,
          supportsV2: supportsV2,
        );

  IndexedBadgeAnimation.levels(
    List<List<List<int>>> frames,
    int panel,
    BadgeGroupLayout layout, {
    this.supportsV2 = true,
    this.colorDepth = 1,
  }) {
    if (colorDepth < 1 || colorDepth > 3 || (!supportsV2 && colorDepth != 1)) {
      throw ArgumentError.value(colorDepth, 'colorDepth');
    }
    final origin = layout.panelOrigin(panel);
    final references = <String, int>{};
    for (final frame in frames) {
      final packed = Uint8List(_frameSize);
      for (var row = 0; row < 11; row++) {
        for (var col = 0; col < 44; col++) {
          final level = badgePixelLevel(
              frame[origin.row + row][origin.column + col], colorDepth);
          final bit = row * 44 + col;
          for (var plane = 0; plane < colorDepth; plane++) {
            if ((level & (1 << plane)) != 0) {
              packed[plane * _indexedFrameSize + (bit >> 3)] |=
                  0x80 >> (bit & 7);
            }
          }
        }
      }
      _timeline.add(references.putIfAbsent(String.fromCharCodes(packed), () {
        _unique.add(packed);
        return _unique.length - 1;
      }));
    }

    if (supportsV2 && _unique.isNotEmpty) {
      final records = <Uint8List>[];
      var bytes = 0;
      for (var index = 0; index < _unique.length; index++) {
        final frame = _unique[index];
        final delta = index % _checkpointInterval == 0
            ? frame
            : _xorDelta(_unique[index - 1], frame);
        final record = delta.length < frame.length ? delta : frame;
        records.add(record);
        bytes += record.length;
      }
      if (_offsetTableBytes + bytes < _unique.length * _frameSize) {
        _xorRecords = records;
        _recordBytes = bytes;
      }
    }
  }

  int get _offsetTableBytes => 4 * (_unique.length + 1);

  int get storageSize =>
      _indexedHeaderSize +
      2 * _timeline.length +
      (_xorRecords == null
          ? _unique.length * _frameSize
          : _offsetTableBytes + _recordBytes);

  static Uint8List _xorDelta(Uint8List previous, Uint8List current) {
    final changes = Uint8List(current.length);
    for (var i = 0; i < changes.length; i++) {
      changes[i] = previous[i] ^ current[i];
    }
    final encoded = BytesBuilder(copy: false);
    for (var start = 0; start < changes.length;) {
      final zero = changes[start] == 0;
      var end = start + 1;
      while (end < changes.length &&
          end - start < 128 &&
          (changes[end] == 0) == zero) {
        end++;
      }
      encoded.addByte((zero ? 0 : 0x80) | (end - start - 1));
      if (!zero) encoded.add(Uint8List.sublistView(changes, start, end));
      start = end;
    }
    return encoded.takeBytes();
  }

  Uint8List encode(int frameMs) {
    if (_timeline.isEmpty ||
        _timeline.length > 65535 ||
        (!supportsV2 && storageSize - _indexedHeaderSize > 65535)) {
      throw const BadgeUploadStorageExceeded();
    }
    if (frameMs < 20 || frameMs > 10000) {
      throw ArgumentError.value(frameMs, 'frameMs');
    }

    final document = Uint8List(storageSize);
    final data = ByteData.sublistView(document);
    var position = _indexedHeaderSize;
    final records = _xorRecords;
    if (records == null) {
      for (final frame in _unique) {
        document.setRange(position, position + frame.length, frame);
        position += frame.length;
      }
    } else {
      final recordStart = _indexedHeaderSize + _offsetTableBytes;
      position = recordStart;
      for (var i = 0; i < records.length; i++) {
        final record = records[i];
        data.setUint32(
            _indexedHeaderSize + 4 * i, position - recordStart, Endian.little);
        document.setRange(position, position + record.length, record);
        position += record.length;
      }
      data.setUint32(_indexedHeaderSize + 4 * records.length,
          position - recordStart, Endian.little);
    }

    for (final reference in _timeline) {
      data.setUint16(position, reference, Endian.little);
      position += 2;
    }
    var crc = 0xffffffff;
    for (var i = _indexedHeaderSize; i < document.length; i++) {
      crc ^= document[i];
      for (var bit = 0; bit < 8; bit++) {
        crc = (crc >>> 1) ^ ((crc & 1) != 0 ? 0xedb88320 : 0);
      }
    }
    data
      ..setUint32(
          0,
          colorDepth > 1
              ? 0x424d4933
              : supportsV2
                  ? 0x424d4932
                  : 0x424d4931)
      ..setUint16(4, _timeline.length, Endian.little)
      ..setUint16(6, _unique.length, Endian.little)
      ..setUint16(8, frameMs, Endian.little)
      ..setUint16(
          10,
          records == null
              ? _frameSize
              : colorDepth == 1
                  ? 0
                  : 0x8000 | _frameSize,
          Endian.little)
      ..setUint32(12, storageSize - _indexedHeaderSize, Endian.little)
      ..setUint32(16, crc ^ 0xffffffff, Endian.little);
    return document;
  }
}

/// Size of a frame dictionary for badges that support BMI1.
int indexedBadgeStorageSize(
  List<List<List<bool>>> frames,
  int panel,
  BadgeGroupLayout layout,
) =>
    IndexedBadgeAnimation(frames, panel, layout, supportsV2: false).storageSize;

/// Encode a frame dictionary for badges that support BMI1.
Uint8List encodeIndexedBadgeFrames(
  List<List<List<bool>>> frames,
  int panel,
  BadgeGroupLayout layout,
  int frameMs,
) =>
    IndexedBadgeAnimation(frames, panel, layout, supportsV2: false)
        .encode(frameMs);

class _UploadBadge {
  static const _timeout = Duration(seconds: 5);
  final BleDevice device;
  bool _ownsConnection = false;
  bool supportsIndexed = false;
  bool supportsSession = false;
  bool supportsPeerSync = false;
  String? _reportedCapacityUuid;
  bool get supportsV3 => _reportedCapacityUuid == _capacityV3Uuid;
  bool get supportsV2 => supportsV3 || _reportedCapacityUuid == _capacityV2Uuid;
  Object? lastError;

  _UploadBadge(this.device);

  String get _id => device.deviceId;

  Future<void> prepare() async {
    try {
      if (await UniversalBle.getConnectionState(_id) !=
          BleConnectionState.connected) {
        _ownsConnection = true;
        await UniversalBle.connect(_id, timeout: const Duration(seconds: 10));
      }
      final services = await UniversalBle.discoverServices(
        _id,
        timeout: _timeout,
      );
      final canWrite = services
          .where((service) => service.uuid.toLowerCase() == serviceUuid)
          .expand((service) => service.characteristics)
          .any(
            (characteristic) =>
                characteristic.uuid.toLowerCase() == characteristicUuid &&
                characteristic.properties.contains(
                  CharacteristicProperty.write,
                ),
          );
      supportsIndexed = services
          .where((service) => service.uuid.toLowerCase() == ngServiceUuid)
          .expand((service) => service.characteristics)
          .any(
            (characteristic) =>
                characteristic.uuid.toLowerCase() == _indexedWriteUuid &&
                characteristic.properties.contains(
                  CharacteristicProperty.write,
                ),
          );
      final readable = services
          .where((service) => service.uuid.toLowerCase() == ngServiceUuid)
          .expand((service) => service.characteristics)
          .where((characteristic) =>
              characteristic.properties.contains(CharacteristicProperty.read))
          .map((characteristic) => characteristic.uuid.toLowerCase())
          .toSet();
      supportsSession = supportsIndexed && readable.contains(_sessionUuid);
      supportsPeerSync = supportsSession &&
          readable.contains(_badgeMacUuid) &&
          readable.contains(_peerStatusUuid);
      if (readable.contains(_capacityV3Uuid)) {
        _reportedCapacityUuid = _capacityV3Uuid;
      } else if (readable.contains(_capacityV2Uuid)) {
        _reportedCapacityUuid = _capacityV2Uuid;
      } else if (readable.contains(_capacityUuid)) {
        _reportedCapacityUuid = _capacityUuid;
      }
      if (!canWrite && !supportsIndexed) {
        throw StateError('Saved badge transfer is unavailable');
      }
    } catch (error) {
      lastError = error;
      throw BadgeUploadException(device, error);
    }
  }

  Future<void> write(List<int> packet) async {
    try {
      await UniversalBle.write(
        _id,
        serviceUuid,
        characteristicUuid,
        Uint8List.fromList(packet),
        withoutResponse: false,
        timeout: _timeout,
      );
    } catch (error) {
      lastError = error;
      rethrow;
    }
  }

  Future<_SessionStatus> readSession() async {
    try {
      final value = await UniversalBle.read(_id, ngServiceUuid, _sessionUuid,
          timeout: _timeout);
      if (value.length != 20 || value[0] != 1) {
        throw const FormatException('Unsupported badge session status');
      }
      return _SessionStatus(value);
    } catch (error) {
      throw BadgeUploadException(device, error);
    }
  }

  Future<int> readCapacity() async {
    final capacityUuid = _reportedCapacityUuid;
    if (capacityUuid == null) throw BadgeStorageReportUnavailable(device);
    try {
      final value = await UniversalBle.read(
        _id,
        ngServiceUuid,
        capacityUuid,
        timeout: _timeout,
      );
      if (value.length != 4) {
        throw const FormatException('Invalid storage capacity');
      }
      final capacity = ByteData.sublistView(value).getUint32(0, Endian.little);
      if (capacity < 20) {
        throw const FormatException('Invalid storage capacity');
      }
      return capacity;
    } catch (_) {
      throw BadgeStorageReportUnavailable(device);
    }
  }

  Future<void> writeIndexed(List<int> packet) async {
    try {
      await UniversalBle.write(
        _id,
        ngServiceUuid,
        _indexedWriteUuid,
        Uint8List.fromList(packet),
        withoutResponse: false,
        timeout: _timeout,
      );
    } catch (error) {
      throw BadgeUploadException(device, error);
    }
  }

  Future<void> cancelIndexed() async {
    try {
      await writeIndexed([5]);
    } catch (_) {
      // The badge also discards its staging state when the link drops.
    }
  }

  Future<void> close() async {
    if (!_ownsConnection) return;
    try {
      await disconnect();
    } catch (_) {
      // The badge may have reset its BLE connection after the final packet.
    }
  }

  Future<void> disconnect({bool force = false}) async {
    if (!_ownsConnection && !force) return;
    if (force) _ownsConnection = true;
    await UniversalBle.disconnect(_id, timeout: _timeout);
    _ownsConnection = false;
  }
}

class _SessionStatus {
  final Uint8List bytes;
  _SessionStatus(this.bytes);

  bool get saved => bytes[1] & 4 != 0;
  bool get armed => bytes[1] & 8 != 0;
  bool get finished => bytes[1] & 16 != 0;
  int get clock => ByteData.sublistView(bytes).getUint32(4, Endian.little);
  int get session => ByteData.sublistView(bytes).getUint32(8, Endian.little);
  int get restart => ByteData.sublistView(bytes).getUint32(12, Endian.little);
  int get deadline => ByteData.sublistView(bytes).getUint32(16, Endian.little);
}
