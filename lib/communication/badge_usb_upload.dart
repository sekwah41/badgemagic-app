import 'dart:typed_data';

import 'package:flutter/services.dart';

List<int> badgeUsbUint32(int value) => [
      for (var byte = 0; byte < 4; byte++) (value >> (byte * 8)) & 255,
    ];

class BadgeUsbDevice {
  const BadgeUsbDevice(
      this.source, this.mac, this.capacity, this.versions, this.chunkSize);

  final int source;
  final Uint8List mac;
  final int capacity;
  final int versions;
  final int chunkSize;
}

class BadgeUsbUpload {
  // Keep the packed SysEx within a single short Core MIDI transfer. Full-size
  // firmware chunks arrive reliably over raw USB but can be dropped by Core MIDI.
  static const _midiChunkLimit = 256;
  static const _channel = MethodChannel('org.fossasia.badgemagic/usb_midi');

  Future<List<int>> sources() async {
    final devices =
        await _channel.invokeListMethod<Map<Object?, Object?>>('devices');
    return [
      for (final device in devices ?? []) device['source'] as int,
    ];
  }

  Future<Uint8List> _request(
      int source, int opcode, List<int> arguments) async {
    final stage = switch (opcode) {
      1 => 'Detecting the badge',
      2 => 'Starting the upload',
      3 =>
        'Sending data at byte ${ByteData.sublistView(Uint8List.fromList(arguments)).getUint32(4, Endian.little)}',
      4 => 'Verifying and saving the animation',
      _ => 'Canceling the upload',
    };
    final Uint8List? reply;
    try {
      reply = await _channel.invokeMethod<Uint8List>('request', {
        'source': source,
        'bytes': Uint8List.fromList([opcode, ...arguments]),
      });
    } on PlatformException catch (error) {
      throw StateError('$stage: ${error.message ?? error.code}');
    }
    if (reply == null || reply.length < 2 || reply.first != opcode) {
      throw const FormatException('Invalid USB badge response.');
    }
    if (reply[1] != 0) {
      throw StateError('$stage: the badge rejected the request.');
    }
    return Uint8List.sublistView(reply, 2);
  }

  Future<BadgeUsbDevice> identify(int source) async {
    final info = await _request(source, 1, []);
    if (info.length != 13) {
      throw const FormatException('Unsupported USB badge firmware.');
    }
    final data = ByteData.sublistView(info);
    final capacity = data.getUint32(6, Endian.little);
    final chunk = data.getUint16(11, Endian.little);
    if (chunk == 0 || chunk > 1024 || capacity <= 20) {
      throw const FormatException('Invalid USB badge capacity.');
    }
    return BadgeUsbDevice(
        source, Uint8List.sublistView(info, 0, 6), capacity, info[10], chunk);
  }

  Future<void> save({
    required BadgeUsbDevice badge,
    required Uint8List document,
    required int session,
    required int panel,
    required int count,
    required Uint8List leader,
    required void Function(int, int) onProgress,
    required bool Function() cancelled,
  }) async {
    final version = document[3] - 0x30;
    if ((badge.versions & (1 << version)) == 0) {
      throw StateError(
          'This badge firmware cannot save this animation format.');
    }
    if (document.length > badge.capacity) {
      throw StateError('The animation exceeds this badge’s storage.');
    }
    final id = badgeUsbUint32(session);
    const headerSize = 20;
    void checkCancelled() {
      if (cancelled()) throw StateError('Upload canceled.');
    }

    try {
      checkCancelled();
      await _request(badge.source, 2, [
        ...id,
        version,
        ...document.sublist(4, headerSize),
        count,
        panel == 0 ? 1 : 2,
        ...leader,
      ]);
      final total = document.length - headerSize;
      for (var offset = 0; offset < total;) {
        checkCancelled();
        final chunk = badge.chunkSize.clamp(1, _midiChunkLimit);
        final end = (offset + chunk).clamp(0, total);
        final ack = await _request(badge.source, 3, [
          ...id,
          ...badgeUsbUint32(offset),
          ...Uint8List.sublistView(
              document, headerSize + offset, headerSize + end),
        ]);
        if (ack.length != 4 ||
            ByteData.sublistView(ack).getUint32(0, Endian.little) != end) {
          throw const FormatException(
              'The badge acknowledged an unexpected upload offset.');
        }
        offset = end;
        onProgress(offset, total);
      }
      checkCancelled();
      await _request(badge.source, 4, id);
    } catch (_) {
      try {
        if ((await sources()).contains(badge.source)) {
          await _request(badge.source, 5, id);
        }
      } on Exception {
        // The badge clears an abandoned transfer after its USB timeout.
      } on StateError {
        // The transfer may already have ended on the badge.
      }
      rethrow;
    }
  }
}
