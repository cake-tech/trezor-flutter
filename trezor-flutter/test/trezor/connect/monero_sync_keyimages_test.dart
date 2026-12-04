import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:trezor_flutter/src/connect/coins/monero/sync_keyimages.dart';
import 'package:trezor_flutter/src/trezor/protobuf/coins/messages-monero.pb.dart';
import 'package:trezor_flutter/src/trezor/protobuf/messages-common.pb.dart';
import 'package:trezor_flutter/src/trezor/protobuf/utils.dart';
import 'package:trezor_flutter/trezor_flutter.dart';

/// THP message buffer of the device (core/src/trezor/wire/thp/memory_manager.py)
const _thpBufferSize = 8704;

/// Session id + message type + AEAD tag (rust/trezor-thp SEND_BUFFER_OVERHEAD)
const _thpOverhead = 3 + 16;

/// Answers like the key image sync of the firmware (core/src/apps/monero/key_image_sync.py),
/// including the size limit of the THP message buffer.
class _FakeDevice implements TrezorClient {
  final stepSizes = <int>[];
  final received = <String>[];
  var _numOutputs = 0;
  var _initialized = false;
  var finalized = false;

  @override
  Future<(int, Uint8List)> call(Uint8List message, TrezorMessageType messageType) async {
    _checkBuffer(message);

    switch (messageType) {
      case TrezorMessageType.moneroKeyImageExportInitRequest:
        _numOutputs = MoneroKeyImageExportInitRequest.fromBuffer(message).num.toInt();
        _initialized = true;
        return _answer(
            TrezorMessageType.moneroKeyImageExportInitAck, MoneroKeyImageExportInitAck());

      case TrezorMessageType.moneroKeyImageSyncStepRequest:
        // The firmware only reads a step while outputs are missing
        if (!_initialized || received.length >= _numOutputs) throw _failure("Unexpected message");

        final step = MoneroKeyImageSyncStepRequest.fromBuffer(message);
        if (step.tdis.isEmpty) throw _failure("Empty");
        if (received.length + step.tdis.length > _numOutputs) throw _failure("Too many outputs");

        stepSizes.add(step.tdis.length);
        final ack = MoneroKeyImageSyncStepAck();
        for (final tdi in step.tdis) {
          received.add(_hex(tdi.outKey));
          // iv = 12 bytes, blob = key image + signature (96 bytes) + tag (16 bytes)
          ack.kis.add(MoneroKeyImageSyncStepAck_MoneroExportedKeyImage(
            iv: tdi.outKey.sublist(0, 12),
            blob: List.filled(112, tdi.outKey.first),
          ));
        }
        return _answer(TrezorMessageType.moneroKeyImageSyncStepAck, ack);

      case TrezorMessageType.moneroKeyImageSyncFinalRequest:
        if (!_initialized || received.length != _numOutputs) throw _failure("Unexpected message");
        finalized = true;
        return _answer(TrezorMessageType.moneroKeyImageSyncFinalAck,
            MoneroKeyImageSyncFinalAck(encKey: List.filled(32, 7)));

      default:
        throw _failure("Unexpected message");
    }
  }

  (int, Uint8List) _answer(TrezorMessageType type, dynamic message) {
    final bytes = message.writeToBuffer() as Uint8List;
    _checkBuffer(bytes);
    return (type.raw, bytes);
  }

  void _checkBuffer(Uint8List message) {
    if (message.length + _thpOverhead > _thpBufferSize) {
      throw TrezorFailureException(Failure(
        code: Failure_FailureType.Failure_FirmwareError,
        message: "Failed to get a sufficiently large buffer",
      ));
    }
  }

  TrezorFailureException _failure(String message) => TrezorFailureException(
      Failure(code: Failure_FailureType.Failure_DataError, message: message));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

String _hex(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

List<MoneroKeyImageTxData> _tdis(int count) => List.generate(
      count,
      (i) => MoneroKeyImageTxData(
        outKey: _hex([i >> 8, i & 0xff, ...List.filled(30, 1)]),
        txPubKey: _hex(List.filled(32, 2)),
        additionalTxPubKeys: [_hex(List.filled(32, 3))],
        internalOutputIndex: i % 16,
        subAddrMajor: 0,
        subAddrMinor: i,
      ),
    );

const _addressN = [0x8000002c, 0x80000080, 0x80000000];

void main() {
  group('moneroSyncKeyImages', () {
    // 66 outputs is the most a single step can answer within the device buffer
    for (final count in [1, 10, 11, 66, 67, 150, 1000]) {
      test('syncs $count outputs in steps the device buffer can hold', () async {
        final device = _FakeDevice();
        final tdis = _tdis(count);

        final result = await moneroSyncKeyImages(device, tdis: tdis, addressN: _addressN);

        expect(device.finalized, isTrue);
        expect(device.stepSizes.every((size) => size <= moneroKeyImageSyncBatchSize), isTrue);
        expect(device.received, tdis.map((e) => e.outKey).toList());
        // Key images come back in the order of the transfer details
        expect(
          result.keyImages.map((e) => e.iv).toList(),
          tdis.map((e) => e.outKey.substring(0, 24)).toList(),
        );
        expect(result.signature, _hex(List.filled(32, 7)));
      });
    }

    test('sends no step for a wallet without outputs', () async {
      final device = _FakeDevice();

      final result = await moneroSyncKeyImages(device, tdis: const [], addressN: _addressN);

      expect(device.finalized, isTrue);
      expect(device.stepSizes, isEmpty);
      expect(result.keyImages, isEmpty);
    });
  });
}
