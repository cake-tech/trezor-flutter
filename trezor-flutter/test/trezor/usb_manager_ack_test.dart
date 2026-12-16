import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:test/test.dart';
import 'package:trezor_flutter/src/models/trezor_device.dart';
import 'package:trezor_flutter/src/operations/trezor_operations.dart';
import 'package:trezor_flutter/src/trezor/crypto/crc32.dart';
import 'package:trezor_flutter/src/trezor/trezor_device_type.dart';
import 'package:trezor_flutter/src/trezor/trezor_usb_manager.dart';
import 'package:trezor_flutter/src/utils/buffer.dart';
import 'package:trezor_usb_transport/trezor_usb_transport_platform_interface.dart';
import 'package:trezor_usb_transport/usb_device.dart';

const _channel = [0x12, 0x34];

Uint8List _crc(List<int> data) {
  final crc = CRC32.compute(data);
  return Uint8List.fromList([crc >> 24 & 0xff, crc >> 16 & 0xff, crc >> 8 & 0xff, crc & 0xff]);
}

/// THP data message: [control | channel | length | payload | crc].
Uint8List _dataMessage(int seqBit, List<int> payload) {
  final header = [0x04 | (seqBit << 4), ..._channel, 0x00, payload.length + 4, ...payload];
  return Uint8List.fromList([...header, ..._crc(header)]);
}

Uint8List _ack(int ackBit) {
  final header = [0x20 | (ackBit << 3), ..._channel, 0x00, 0x04];
  return Uint8List.fromList([...header, ..._crc(header)]);
}

/// Pads to a 64-byte USB packet, like the device does.
Uint8List _usbPacket(Uint8List data) => Uint8List(64)..setRange(0, data.length, data);

class _FakeOperation extends TrezorOperation<Uint8List> {
  final Uint8List bytes;

  _FakeOperation(this.bytes);

  @override
  Future<Uint8List> write(ByteDataWriter writer) async => bytes;

  @override
  Future<Uint8List> read(ByteDataReader reader) async => reader.read(reader.remainingLength);
}

class _FakeUsb extends TrezorUsbPlatform {
  final incoming = Queue<Uint8List>();
  final writes = <Uint8List>[];

  /// Repeats this packet once [incoming] runs dry.
  Uint8List? repeat;

  void queue(Iterable<Uint8List> messages) => incoming.addAll(messages.map(_usbPacket));

  @override
  Future<Uint8List?> transferIn(int packetSize, int timeout) async =>
      incoming.isNotEmpty ? incoming.removeFirst() : _usbPacket(repeat!);

  @override
  Future<int> transferOut(Uint8List data, int timeout) async {
    writes.add(data);
    return data.length;
  }

  @override
  Future<bool> close() async => true;

  @override
  Future<List<UsbDevice>> getDevices() async => [];

  @override
  Future<bool> open(UsbDevice usbDevice) async => true;

  @override
  Future<bool> requestPermission(UsbDevice usbDevice) async => true;
}

void main() {
  late _FakeUsb usb;
  late TrezorUsbManager manager;
  final device = TrezorDevice.ble(id: 'trezor', name: 'Safe 7', deviceInfo: TrezorDeviceType.safe7);

  Future<Uint8List> send(Uint8List message) =>
      manager.sendRawOperation(device, _FakeOperation(message), null);

  setUp(() {
    usb = _FakeUsb();
    TrezorUsbPlatform.instance = usb;
    manager = TrezorUsbManager();
  });

  test('skips device ACKs before the reply', () async {
    final reply = _dataMessage(0, [9, 9]);
    usb.queue([_ack(0), _ack(1), _ack(0), reply]);

    expect(await send(_dataMessage(0, [1])), reply);
  });

  test('re-ACKs a retransmitted reply instead of treating it as the next reply', () async {
    final firstReply = _dataMessage(0, [1, 1]);
    final secondReply = _dataMessage(1, [2, 2]);

    usb.queue([_ack(0), firstReply]);
    expect(await send(_dataMessage(0, [0])), firstReply);

    // Our ACK for firstReply was lost: the device retransmits it before answering.
    usb.writes.clear();
    usb.queue([firstReply, firstReply, _ack(1), secondReply]);
    expect(await send(_dataMessage(1, [0])), secondReply);

    final acks = usb.writes.where((w) => w[0] & 0xf7 == 0x20).toList();
    expect(acks, hasLength(2));
    for (final ack in acks) {
      expect(listEquals(ack, _ack(0)), isTrue, reason: 'ACK must carry the retransmitted seq bit');
    }
  });

  test('a different reply with the same seq bit is not a retransmission', () async {
    final firstReply = _dataMessage(0, [1, 1]);
    final secondReply = _dataMessage(0, [3, 3]);

    usb.queue([firstReply]);
    expect(await send(_dataMessage(0, [0])), firstReply);
    usb.queue([secondReply]);
    expect(await send(_dataMessage(1, [0])), secondReply);
  });

  test('gives up instead of looping forever on endless retransmissions', () async {
    final reply = _dataMessage(0, [1]);
    usb.queue([reply]);
    expect(await send(_dataMessage(0, [0])), reply);

    usb.repeat = reply;
    await expectLater(send(_dataMessage(1, [0])), throwsA(isA<TimeoutException>()));
  });
}
