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
const _indexedWriteUuid = '0000f058-0000-1000-8000-00805f9b34fb';

class BadgeUploadNeedsIndexedFirmware implements Exception {
  const BadgeUploadNeedsIndexedFirmware();
}

class BadgeUploadStorageExceeded implements Exception {
  const BadgeUploadStorageExceeded();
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
    if (devices.isEmpty) throw ArgumentError('No badges selected');

    final links = devices.map(_UploadBadge.new).toList();
    var indexedStarted = false;
    var indexedCommitted = false;
    try {
      await Future.wait(links.map((link) => link.prepare()));
      _checkCancelled();
      final indexed = links.every((link) => link.supportsIndexed);
      if (indexed) {
        final documents = [
          for (var panel = 0; panel < links.length; panel++)
            encodeIndexedBadgeFrames(frames, panel, layout, frameDurationMs),
        ];
        final total =
            documents.fold<int>(0, (sum, data) => sum + data.length - 20);
        var completed = 0;
        indexedStarted = true;
        await Future.wait([
          for (var panel = 0; panel < links.length; panel++)
            _stageIndexed(links[panel], documents[panel], (count) {
              completed += count;
              onProgress(completed, total);
            }),
        ]);
        _checkCancelled();
        await Future.wait(links.map((link) => link.writeIndexed([3])));
        _checkCancelled();
        await Future.wait(links.map((link) => link.writeIndexed([4])));
        indexedCommitted = true;
        return;
      }
      if (frames.length > badgeGroupUploadFrameLimit) {
        throw const BadgeUploadNeedsIndexedFirmware();
      }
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

  Future<void> _stageIndexed(
    _UploadBadge link,
    Uint8List document,
    void Function(int) progress,
  ) async {
    await link.writeIndexed([1, ...document.sublist(4, 20)]);
    for (var start = 20; start < document.length; start += 16) {
      _checkCancelled();
      final offset = start - 20;
      final end = (start + 16).clamp(0, document.length);
      await link.writeIndexed([
        2,
        offset & 255,
        offset >> 8,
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

/// BMI1, with a frame dictionary followed by 16-bit timeline references.
Uint8List encodeIndexedBadgeFrames(
  List<List<List<bool>>> frames,
  int panel,
  BadgeGroupLayout layout,
  int frameMs,
) {
  const headerSize = 20;
  const frameSize = 61;
  const flashLimit = 0x7000;
  if (frames.isEmpty || frames.length * 2 + headerSize > flashLimit) {
    throw const BadgeUploadStorageExceeded();
  }
  if (frameMs < 20 || frameMs > 10000) {
    throw ArgumentError.value(frameMs, 'frameMs');
  }
  final origin = layout.panelOrigin(panel);
  final unique = <String, int>{};
  final pixels = BytesBuilder(copy: false);
  final timeline = ByteData(frames.length * 2);
  for (var index = 0; index < frames.length; index++) {
    final frame = frames[index];
    final packed = Uint8List(frameSize);
    for (var row = 0; row < 11; row++) {
      for (var col = 0; col < 44; col++) {
        if (frame[origin.row + row][origin.column + col]) {
          final bit = row * 44 + col;
          packed[bit >> 3] |= 0x80 >> (bit & 7);
        }
      }
    }
    final reference = unique.putIfAbsent(String.fromCharCodes(packed), () {
      if (headerSize +
              (unique.length + 1) * frameSize +
              timeline.lengthInBytes >
          flashLimit) {
        throw const BadgeUploadStorageExceeded();
      }
      pixels.add(packed);
      return unique.length;
    });
    timeline.setUint16(index * 2, reference, Endian.little);
  }
  pixels.add(timeline.buffer.asUint8List());
  final payload = pixels.takeBytes();
  var crc = 0xffffffff;
  for (final byte in payload) {
    crc ^= byte;
    for (var bit = 0; bit < 8; bit++) {
      crc = (crc >>> 1) ^ ((crc & 1) != 0 ? 0xedb88320 : 0);
    }
  }
  final header = ByteData(headerSize)
    ..setUint32(0, 0x424d4931)
    ..setUint16(4, frames.length, Endian.little)
    ..setUint16(6, unique.length, Endian.little)
    ..setUint16(8, frameMs, Endian.little)
    ..setUint16(10, frameSize, Endian.little)
    ..setUint32(12, payload.length, Endian.little)
    ..setUint32(16, crc ^ 0xffffffff, Endian.little);
  return Uint8List.fromList([...header.buffer.asUint8List(), ...payload]);
}

class _UploadBadge {
  static const _timeout = Duration(seconds: 5);
  final BleDevice device;
  bool _ownsConnection = false;
  bool supportsIndexed = false;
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
      supportsIndexed = services
          .where((service) => service.uuid.toLowerCase() == ngServiceUuid)
          .expand((service) => service.characteristics)
          .any((characteristic) =>
              characteristic.uuid.toLowerCase() == _indexedWriteUuid &&
              characteristic.properties.contains(CharacteristicProperty.write));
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
      await UniversalBle.disconnect(_id, timeout: _timeout);
    } catch (_) {
      // The badge may have reset its BLE connection after the final packet.
    }
  }
}
