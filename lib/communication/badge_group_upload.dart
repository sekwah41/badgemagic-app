import 'dart:async';
import 'dart:typed_data';

import 'package:badgemagic/models/badge_group_layout.dart';
import 'package:badgemagic/models/data.dart';
import 'package:badgemagic/models/messages.dart';
import 'package:badgemagic/models/mode.dart';
import 'package:badgemagic/models/speed.dart';
import 'package:badgemagic/others/data_to_bytearray_converter.dart';
import 'package:badgemagic/others/globals.dart';
import 'package:universal_ble/universal_ble.dart';

const int badgeGroupUploadFrameLimit = 32;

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

/// Writes one complete, saved animation to each selected badge.
///
/// Every payload except the final protocol packet is written first. The final
/// packet tells the badge that its declared message is complete, so holding it
/// until all badges are staged keeps their restart times as close together as
/// the operating system's BLE scheduler permits.
class BadgeGroupUpload {
  final _cancelled = Completer<void>();

  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }

  Future<void> upload({
    required List<BleDevice> devices,
    required List<List<List<bool>>> frames,
    required BadgeGroupLayout layout,
    required int frameDurationMs,
    required void Function(int completed, int total) onProgress,
  }) async {
    if (frames.isEmpty) throw ArgumentError('Animation has no frames');
    if (frames.length > badgeGroupUploadFrameLimit) {
      throw ArgumentError('Animation exceeds the stored frame limit');
    }
    if (devices.isEmpty) throw ArgumentError('No badges selected');

    final links = devices.map(_UploadBadge.new).toList();
    final packets = [
      for (var panel = 0; panel < devices.length; panel++)
        _packetsForPanel(
          frames: frames,
          panel: panel,
          layout: layout,
          frameDurationMs: frameDurationMs,
        ),
    ];
    final totals = packets.fold<int>(0, (sum, p) => sum + p.length);
    var completed = 0;
    try {
      await Future.wait(links.map((link) => link.prepare()));
      _checkCancelled();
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
    } on BadgeUploadException {
      rethrow;
    } catch (error) {
      final failed = links.indexWhere((link) => link.lastError != null);
      throw BadgeUploadException(
        failed < 0 ? devices.first : devices[failed],
        failed < 0 ? error : links[failed].lastError!,
      );
    } finally {
      await Future.wait(links.map((link) => link.close()));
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

    final data = Data(messages: [
      Message(text: tiles, mode: Mode.animation, speed: speed),
    ]);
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

class _UploadBadge {
  static const _timeout = Duration(seconds: 5);
  final BleDevice device;
  bool _ownsConnection = false;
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
      final services =
          await UniversalBle.discoverServices(_id, timeout: _timeout);
      final canWrite = services
          .where((service) => service.uuid.toLowerCase() == serviceUuid)
          .expand((service) => service.characteristics)
          .any((characteristic) =>
              characteristic.uuid.toLowerCase() == characteristicUuid &&
              characteristic.properties.contains(CharacteristicProperty.write));
      if (!canWrite) throw StateError('Saved badge transfer is unavailable');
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

  Future<void> close() async {
    if (!_ownsConnection) return;
    try {
      await UniversalBle.disconnect(_id, timeout: _timeout);
    } catch (_) {
      // The badge may have reset its BLE connection after the final packet.
    }
  }
}
