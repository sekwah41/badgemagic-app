import 'dart:async';

import 'package:badgemagic/models/badge_group_layout.dart';
import 'package:badgemagic/others/app_logger.dart';
import 'package:badgemagic/others/globals.dart';
import 'package:badgemagic/providers/next_gen_provider.dart';
import 'package:flutter/foundation.dart';
import 'package:universal_ble/universal_ble.dart';

class BadgePlaybackException implements Exception {
  final BleDevice device;
  final bool unsupported;
  final Object? cause;

  const BadgePlaybackException(this.device,
      {this.unsupported = false, this.cause});

  @override
  String toString() =>
      'Badge ${device.deviceId}: ${cause ?? 'live streaming unavailable'}';
}

/// A session streams one frame at a time to an ordered group of badges.
class BadgeGroupPlayback {
  final _stop = Completer<void>();

  void stop() {
    if (!_stop.isCompleted) _stop.complete();
  }

  Future<void> play({
    required List<BleDevice> devices,
    required List<List<List<bool>>> frames,
    required Duration frameDuration,
    required void Function(int) onFrame,
    BadgeGroupLayout layout = BadgeGroupLayout.horizontal,
  }) async {
    if (_stop.isCompleted) return;
    final links = devices.map(_StreamingBadge.new).toList();
    final payloads = [
      for (final frame in frames)
        [
          for (var i = 0; i < links.length; i++)
            NgCommand.streamFrame(frame, panel: i, layout: layout)
        ],
    ];

    try {
      await Future.wait(links.map((link) => link.prepare()));
      if (_stop.isCompleted) return;
      await Future.wait(links.map((link) => link.enter()));

      var index = 0;
      while (!_stop.isCompleted) {
        final started = Stopwatch()..start();
        await Future.wait([
          for (var i = 0; i < links.length; i++)
            links[i].send(payloads[index][i]),
        ]);
        if (_stop.isCompleted) break;
        onFrame(index);
        index = (index + 1) % payloads.length;

        final remaining = frameDuration - started.elapsed;
        if (remaining > Duration.zero) {
          await Future.any([Future<void>.delayed(remaining), _stop.future]);
        }
      }
    } finally {
      await Future.wait(links.map((link) => link.close()));
    }
  }
}

class _StreamingBadge {
  static const _ioTimeout = Duration(seconds: 3);
  static const _frameTimeout = Duration(seconds: 1);

  final BleDevice device;
  bool _ownsConnection = false;
  bool _subscribed = false;
  bool _entered = false;
  StreamSubscription<Uint8List>? _notifications;
  Completer<int>? _ack;

  _StreamingBadge(this.device);

  String get _id => device.deviceId;

  Future<void> prepare() async {
    try {
      if (await UniversalBle.getConnectionState(_id) !=
          BleConnectionState.connected) {
        _ownsConnection = true;
        await UniversalBle.connect(_id, timeout: const Duration(seconds: 10));
      }

      final services =
          await UniversalBle.discoverServices(_id, timeout: _ioTimeout);
      final characteristics = services
          .where((service) => service.uuid == ngServiceUuid)
          .expand((service) => service.characteristics);
      final hasWrite = characteristics.any((characteristic) =>
          characteristic.uuid == ngWriteCharUuid &&
          characteristic.properties.contains(CharacteristicProperty.write));
      final hasNotify = characteristics.any((characteristic) =>
          characteristic.uuid == ngNotifyCharUuid &&
          characteristic.properties.contains(CharacteristicProperty.notify));
      if (!hasWrite || !hasNotify) {
        throw BadgePlaybackException(device, unsupported: true);
      }

      if (defaultTargetPlatform == TargetPlatform.android) {
        // The frame is 89 bytes plus the three-byte ATT header.
        final mtu =
            await UniversalBle.requestMtu(_id, 128, timeout: _ioTimeout);
        if (mtu < 92) throw StateError('Bluetooth MTU is too small: $mtu');
      }

      _notifications = UniversalBle.characteristicValueStream(
        _id,
        ngNotifyCharUuid,
        serviceId: ngServiceUuid,
      ).listen(
        (value) {
          final ack = _ack;
          if (value.isNotEmpty && ack != null && !ack.isCompleted) {
            ack.complete(value[0]);
          }
        },
        onError: (Object error) {
          logger.w('Badge notification failed: $error');
          final ack = _ack;
          if (ack != null && !ack.isCompleted) ack.complete(-1);
        },
      );
      _subscribed = true;
      await UniversalBle.subscribeNotifications(
          _id, ngServiceUuid, ngNotifyCharUuid,
          timeout: _ioTimeout);
    } on BadgePlaybackException {
      rethrow;
    } catch (error) {
      throw BadgePlaybackException(device, cause: error);
    }
  }

  Future<void> enter() async {
    _entered = true;
    await send(Uint8List.fromList(NgCommand.enterStreaming()));
  }

  Future<void> send(Uint8List payload) async {
    final ack = _ack = Completer<int>();
    try {
      await Future.wait<void>([
        _write(payload, _frameTimeout),
        ack.future.timeout(_frameTimeout).then((status) {
          if (status != 0) {
            throw StateError('Unexpected badge response: $status');
          }
        }),
      ]);
    } catch (error) {
      throw BadgePlaybackException(device, cause: error);
    } finally {
      _ack = null;
    }
  }

  Future<void> _write(Uint8List payload, Duration timeout) =>
      UniversalBle.write(
        _id,
        ngServiceUuid,
        ngWriteCharUuid,
        payload,
        timeout: timeout,
      );

  Future<void> close() async {
    if (_entered) {
      await _cleanup(() =>
          _write(Uint8List.fromList(NgCommand.leaveStreaming()), _ioTimeout));
    }
    final notifications = _notifications;
    if (notifications != null) await _cleanup(notifications.cancel);
    if (_subscribed) {
      await _cleanup(() => UniversalBle.unsubscribe(
          _id, ngServiceUuid, ngNotifyCharUuid,
          timeout: _ioTimeout));
    }
    if (_ownsConnection) {
      await _cleanup(() => UniversalBle.disconnect(_id, timeout: _ioTimeout));
    }
  }

  Future<void> _cleanup(Future<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      logger.w('Could not release badge connection: $error');
    }
  }
}
