import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:test/test.dart';
import 'package:trezor_flutter/src/exceptions/trezor_exception.dart';
import 'package:trezor_flutter/src/models/discovered_device.dart';
import 'package:trezor_flutter/src/models/trezor_device.dart';
import 'package:trezor_flutter/src/operations/trezor_operations.dart';
import 'package:trezor_flutter/src/trezor/crypto/crc32.dart';
import 'package:trezor_flutter/src/trezor/trezor_device_type.dart';
import 'package:trezor_flutter/src/trezor/trezor_gatt_gateway.dart';
import 'package:trezor_flutter/src/utils/buffer.dart';
import 'package:universal_ble/universal_ble.dart';

const _deviceId = 'trezor';
const _channel = [0x12, 0x34];

/// THP data message: [control | channel | length | payload | crc]. The CRC is not checked here.
Uint8List _dataMessage(int seqBit, List<int> payload) => Uint8List.fromList([
      0x04 | (seqBit << 4),
      ..._channel,
      0x00,
      payload.length + 4,
      ...payload,
      0, 0, 0, 0,
    ]);

Uint8List _ack(int ackBit) {
  final header = [0x20 | (ackBit << 3), ..._channel, 0x00, 0x04];
  final crc = CRC32.compute(header);
  return Uint8List.fromList([...header, crc >> 24 & 0xff, crc >> 16 & 0xff, crc >> 8 & 0xff, crc & 0xff]);
}

/// Sends a fixed encrypted-type message and returns the raw reply.
class _FakeOperation extends TrezorOperation<Uint8List> {
  final Uint8List bytes;
  int writeCalls = 0;

  _FakeOperation(this.bytes);

  @override
  Future<Uint8List> write(ByteDataWriter writer) async {
    writeCalls++;
    return bytes;
  }

  @override
  Future<Uint8List> read(ByteDataReader reader) async => reader.read(reader.remainingLength);
}

class _FakeBle extends UniversalBlePlatform {
  final writes = <Uint8List>[];

  /// Called for each written packet; simulates the device.
  void Function(Uint8List packet)? onWrite;

  void notify(Uint8List data) =>
      updateCharacteristicValue(_deviceId, TrezorDeviceType.safe7.notifyCharacteristicKey, data, null);

  @override
  Future<void> writeValue(String deviceId, String service, String characteristic, Uint8List value,
      BleOutputProperty bleOutputProperty) async {
    writes.add(value);
    final handler = onWrite;
    if (handler != null) scheduleMicrotask(() => handler(value));
  }

  @override
  Future<List<BleService>> discoverServices(String deviceId, bool withDescriptors) async => [
        BleService(TrezorDeviceType.safe7.serviceId, [
          BleCharacteristic(
              TrezorDeviceType.safe7.writeCharacteristicKey, [CharacteristicProperty.write], []),
          BleCharacteristic(
              TrezorDeviceType.safe7.notifyCharacteristicKey, [CharacteristicProperty.notify], []),
        ]),
      ];

  @override
  Future<void> setNotifiable(String deviceId, String service, String characteristic,
      BleInputProperty bleInputProperty) async {}

  @override
  Future<int> requestMtu(String deviceId, int expectedMtu) async => expectedMtu;

  @override
  Future<void> disconnect(String deviceId) async => updateConnection(deviceId, false);

  @override
  Future<BleConnectionState> getConnectionState(String deviceId) async =>
      BleConnectionState.connected;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}

void main() {
  late _FakeBle ble;
  late TrezorGattGateway gateway;

  setUp(() async {
    ble = _FakeBle();
    UniversalBle.setInstance(ble);
    gateway = TrezorGattGateway(
      trezor: DiscoveredDevice(
        device: TrezorDevice.ble(id: _deviceId, name: 'Safe 7', deviceInfo: TrezorDeviceType.safe7),
        subscription: null,
        services: const [],
      ),
      maxRetransmits: 8, // keeps the "never ACKs" test short
    );
    await gateway.start();
  });

  test('retransmits the identical bytes until the device ACKs', () async {
    final message = _dataMessage(1, [1, 2, 3]);
    final reply = _dataMessage(0, [9, 9]);
    final op = _FakeOperation(message);

    var received = 0;
    ble.onWrite = (packet) {
      received++;
      if (received == 1) return; // first transmission is lost
      ble.notify(_ack(1));
      ble.notify(reply);
    };

    final result = await gateway.sendOperation<Uint8List>(op);

    expect(result, reply);
    expect(op.writeCalls, 1, reason: 'must not re-encode (would advance seq bit / nonce)');
    expect(ble.writes, hasLength(2));
    expect(listEquals(ble.writes[0], ble.writes[1]), isTrue);
  });

  test('ignores an ACK with the wrong bit', () async {
    final op = _FakeOperation(_dataMessage(1, [1]));
    final reply = _dataMessage(0, [7]);

    var received = 0;
    ble.onWrite = (packet) {
      received++;
      if (received == 1) {
        ble.notify(_ack(0)); // stale ACK for a previous message
      } else {
        ble.notify(_ack(1));
        ble.notify(reply);
      }
    };

    expect(await gateway.sendOperation<Uint8List>(op), reply);
    expect(ble.writes, hasLength(2));
  });

  test('fails with TimeoutException when the device never ACKs', () async {
    final op = _FakeOperation(_dataMessage(0, [1]));

    await expectLater(gateway.sendOperation<Uint8List>(op), throwsA(isA<TimeoutException>()));
    expect(ble.writes.length, greaterThan(1));
    expect(listEquals(ble.writes.first, ble.writes.last), isTrue);

    // The stale request must be gone: the next reply goes to the next operation.
    final next = _FakeOperation(_dataMessage(1, [2]));
    final reply = _dataMessage(1, [5]);
    ble.onWrite = (_) {
      ble.notify(_ack(1));
      ble.notify(reply);
    };
    expect(await gateway.sendOperation<Uint8List>(next), reply);
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('re-ACKs a retransmitted reply instead of treating it as the next reply', () async {
    final firstReply = _dataMessage(0, [1, 1]);
    final secondReply = _dataMessage(1, [2, 2]);

    ble.onWrite = (packet) {
      if (packet[0] & 0xf7 == 0x20) return; // host ACKs
      ble.notify(_ack((packet[0] >> 4) & 1));
      ble.notify(firstReply);
    };
    expect(await gateway.sendOperation<Uint8List>(_FakeOperation(_dataMessage(0, [0]))), firstReply);

    // Our ACK for firstReply was lost: the device retransmits it before answering the next message.
    ble.writes.clear();
    ble.onWrite = (packet) {
      if (packet[0] & 0xf7 == 0x20) return;
      ble.notify(firstReply); // retransmission
      ble.notify(_ack((packet[0] >> 4) & 1));
      ble.notify(secondReply);
    };
    expect(
      await gateway.sendOperation<Uint8List>(_FakeOperation(_dataMessage(1, [0]))),
      secondReply,
    );

    final acks = ble.writes.where((w) => w[0] & 0xf7 == 0x20).toList();
    expect(acks, hasLength(1));
    expect(acks.single.sublist(0, 9), _ack(0)); // ACK for the retransmitted seq bit 0
  });

  test('disconnect fails the pending operation instead of hanging', () async {
    ble.onWrite = (packet) => ble.notify(_ack((packet[0] >> 4) & 1)); // ACK, but never reply

    final pending = gateway.sendOperation<Uint8List>(_FakeOperation(_dataMessage(0, [1])));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await gateway.disconnect();

    await expectLater(pending, throwsA(isA<DeviceNotConnectedException>()));
  });
}
