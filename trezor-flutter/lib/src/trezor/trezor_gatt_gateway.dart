import 'dart:async';
import 'dart:collection';
import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';
import 'package:trezor_flutter/src/api/api.dart';
import 'package:trezor_flutter/src/exceptions/trezor_exception.dart';
import 'package:trezor_flutter/src/models/connection_type.dart';
import 'package:trezor_flutter/src/models/discovered_device.dart';
import 'package:trezor_flutter/src/operations/trezor/thp_ack_operation.dart';
import 'package:trezor_flutter/src/operations/trezor_operations.dart';
import 'package:trezor_flutter/src/trezor/crypto/crc32.dart';
import 'package:trezor_flutter/src/trezor/protocol/constants/constants_v2.dart';
import 'package:trezor_flutter/src/trezor/protocol/decoder.dart';
import 'package:trezor_flutter/src/trezor/trezor_packer.dart';
import 'package:trezor_flutter/src/utils/buffer.dart';
import 'package:universal_ble/universal_ble.dart';
import 'package:universal_platform/universal_platform.dart';

const _bleWriteTimeout = Duration(seconds: 10);

// MAX_RETRANSMISSION_COUNT from the THP spec (trezor-thp `channel/mod.rs`)
const _defaultMaxRetransmits = 50;

// backoff from retransmit_after_ms (trezor-thp `channel/mod.rs`)
Duration _retransmitAfter(int retry) => Duration(milliseconds: 10300 - 1010000 ~/ (retry + 100));

bool _isThpDataMessage(THPControlByte? controlByte) => const {
      THPControlByte.handshakeInitReq,
      THPControlByte.handshakeInitRes,
      THPControlByte.handshakeCompReq,
      THPControlByte.handshakeCompRes,
      THPControlByte.encrypted,
    }.contains(controlByte);

final _log = Logger('trezor_flutter.ble');

class TrezorGattGateway extends GattGateway {
  final DiscoveredDevice trezor;

  BleCharacteristic? characteristicWrite;
  BleCharacteristic? characteristicNotify;
  int _mtu;
  final BlePacker _packer;

  bool _disposed = false;

  final int _maxRetransmits;

  final _pendingOperations = ListQueue<_Request>();
  final Function? _onError;

  _PendingAck? _pendingAck;

  Uint8List? _lastRxFirstPacket;

  bool _droppingRetransmission = false;

  TrezorGattGateway({
    required this.trezor,
    BlePacker? packer,
    int mtu = 244,
    Function? onError,
    int maxRetransmits = _defaultMaxRetransmits,
  })  : _mtu = mtu,
        _maxRetransmits = maxRetransmits,
        _packer = packer ?? TrezorPacker(),
        _onError = onError;

  /// Pair the device if needed.
  Future<void> _pairDeviceIfNeeded() async {
    /// [Android] Pairing seems to work well
    if (!UniversalPlatform.isAndroid) {
      /// [iOS] Pairing HANGS ENDLESSLY ; seems to work well without requesting explicit pairing
      /// [Web] Not sure what happens ; seems to work well without requesting explicit pairing
      return;
    }

    final isPaired = await UniversalBle.isPaired(
      trezor.device.id,
      pairingCommand: BleCommand(
        service: trezor.device.deviceInfo.serviceId,
        characteristic: trezor.device.deviceInfo.writeCharacteristicKey,
      ),
    );

    final pairCompleter = Completer<void>();
    if (isPaired == false) {
      try {
        UniversalBle.onPairingStateChange = (deviceId, isPaired) {
          if (isPaired) {
            pairCompleter.complete();
          } else {
            pairCompleter.completeError(Exception('Failed to pair'));
          }
        };
        await UniversalBle.pair(trezor.device.id);
      } catch (err) {
        pairCompleter.completeError(err);
      }
    } else {
      pairCompleter.complete();
    }
    try {
      await pairCompleter.future;
    } finally {
      UniversalBle.onPairingStateChange = (deviceId, isPaired) {};
    }
  }

  @override
  Future<void> start() async {
    try {
      final supported = await isRequiredServiceSupported();
      if (!supported) {
        throw ServiceNotSupportedException(
          connectionType: ConnectionType.ble,
          message: "Required service not supported. "
              "Write characteristic: ${characteristicWrite != null}, "
              "Notify characteristic: ${characteristicNotify != null}",
        );
      }

      if (UniversalPlatform.isWeb) {
        _mtu = 23;
      } else {
        try {
          _mtu = await UniversalBle.requestMtu(trezor.device.id, _mtu);
        } catch (e) {
          _mtu = 23;
        }
      }

      await _pairDeviceIfNeeded();

      await UniversalBle.subscribeNotifications(
        trezor.device.id,
        trezor.device.deviceInfo.serviceId,
        characteristicNotify!.uuid,
      );


      _lastRxFirstPacket = null;
      _droppingRetransmission = false;

      // TODO this would cause issues if we have multiple gatt gateway instances in parallel
      UniversalBle.onValueChange = (
        final String deviceId,
        final String characteristicId,
        final Uint8List rawData,
        final int? timestamp,
      ) async {
        if (trezor.device.id != deviceId) return;
        if (_disposed) return;
        if (rawData.isEmpty) return;

        final controlByte = THPControlByte.decode(rawData.first);

        if (controlByte == THPControlByte.ackMessage) {
          _onAckReceived(rawData.first);
          return;
        }

        final isContinuation = rawData.first == THPControlByte.continuationPacket.byte;
        final isDataStart = _isThpDataMessage(controlByte);

        if (isContinuation && _droppingRetransmission) return;

        if (isDataStart) {
          _droppingRetransmission = false;

          final last = _lastRxFirstPacket;
          if (last != null && listEquals(last, rawData)) {
            _log.warning('Device retransmitted its last reply, re-sending ACK');
            _droppingRetransmission = true;
            unawaited(_sendAckFor(rawData).catchError(
                (Object e) => _log.warning('Failed to re-send ACK: $e')));
            return;
          }

          // reply is an implicit ACK
          _completePendingAck();
        }

        if (_pendingOperations.isEmpty) {
          if (!_disposed) {
            // if not disposed, this is a WTF level error
            _onError?.call(
              const UnexpectedDataPacketException(
                reason: UnexpectedDataPacketReason.receivedDataWithNoPendingRequest,
                connectionType: ConnectionType.ble,
              ),
            );
          }
          return;
        }

        try {
          final request = _pendingOperations.first;

          if (isDataStart) {
            request.decodedPackage = null;
            request.firstPacket = rawData;
          }

          if (request.decodedPackage == null) {
            request.decodedPackage = TrezorDecoder.decodePackage(rawData);

            if (request.decodedPackage!.needsContinuationPacket) return;
          }

          if (request.decodedPackage!.needsContinuationPacket) {
            final continuationPacket = TrezorDecoder.decodePackage(rawData);

            request.decodedPackage =
                TrezorDecoder.reconstructV2Payload([request.decodedPackage!, continuationPacket]);
            if (request.decodedPackage!.needsContinuationPacket) return;
          }

          final data = request.decodedPackage!.asUint8List();
          final transformer = request.transformer;
          final reader = ByteDataReader();
          if (transformer != null) {
            final transformed = await transformer.onTransform([data]);
            reader.add(transformed);
          } else {
            reader.add(data);
          }

          final response = await request.operation.read(reader);

          if (request.firstPacket != null) {
            _lastRxFirstPacket = request.firstPacket;
          }
          _pendingOperations.remove(request);
          request.completer.complete(response);
        } on TrezorException catch (ex) {
          _handleOnError(ex);
          _onError?.call(ex);
        } catch (ex) {
          _log.warning('Malformed packet ignored: $ex');
          if (_pendingOperations.isNotEmpty) {
            _pendingOperations.first.decodedPackage = null;
          }
        }
      };
    } catch (e) {
      await disconnect();
      rethrow;
    }
  }

  @override
  Future<void> disconnect() async {
    _disposed = true;
    const error = DeviceNotConnectedException(
      connectionType: ConnectionType.ble,
      requestedOperation: 'gatt_gateway: disconnect',
    );
    final pendingAck = _pendingAck;
    _pendingAck = null;
    if (pendingAck != null && !pendingAck.completer.isCompleted) {
      pendingAck.completer.completeError(error);
    }
    while (_pendingOperations.isNotEmpty) {
      final request = _pendingOperations.removeFirst();
      if (!request.completer.isCompleted) request.completer.completeError(error);
    }

    await UniversalBle.disconnect(trezor.device.id);
  }

  @override
  Future<T> sendOperation<T>(
    TrezorOperation operation, {
    TrezorTransformer? transformer,
  }) async {
    final supported = await isRequiredServiceSupported();
    if (!supported) {
      throw ServiceNotSupportedException(
        connectionType: ConnectionType.ble,
        message: "Required service not supported. "
            "Write characteristic: ${characteristicWrite != null}, "
            "Notify characteristic: ${characteristicNotify != null}",
      );
    }

    final completer = Completer<T>.sync();

    if (operation is TrezorThpAckOperation) {
      await _writePayloads(operation);
      completer.complete();
      return completer.future;
    }

    completer.future.ignore();
    final request = _Request(operation, transformer, completer);
    _pendingOperations.addFirst(request);

    try {
      await _writePayloads(operation);
    } catch (_) {
      _pendingOperations.remove(request);
      rethrow;
    }

    return completer.future;
  }

  @override
  Future<void> sendWriteOnly(TrezorOperation operation) => _writePayloads(operation);

  /// Encodes [operation] exactly once and sends it.
  ///
  /// [TrezorOperation.write] advances the THP sequence bit and nonce, so a retransmission must
  /// resend the same bytes and never re-encode.
  Future<void> _writePayloads(TrezorOperation operation) async {
    final writer = ByteDataWriter();
    final output = await operation.write(writer);
    final payloads = _packer.pack(output, 244);

    // Only THP data messages (handshake + encrypted) are ACKed by the device. Skip ACK tracking if
    // another message is already waiting for one (e.g. an out-of-band cancel).
    if (_isThpDataMessage(THPControlByte.decode(output.first)) && _pendingAck == null) {
      await _sendWithRetransmit(payloads, ackBit: (output.first >> 4) & 1);
    } else {
      await _sendPackets(payloads);
    }
  }

  /// Sends [payloads] and waits for the device's ACK, retrying the same bytes with the
  /// [_retransmitAfter]-backoff.
  Future<void> _sendWithRetransmit(List<Uint8List> payloads, {required int ackBit}) async {
    final pendingAck = _PendingAck(ackBit);
    pendingAck.completer.future.ignore(); // errors are observed via the loop below
    _pendingAck = pendingAck;
    try {
      final elapsed = Stopwatch()..start();
      for (var attempt = 0; attempt <= _maxRetransmits; attempt++) {
        if (_disposed) {
          throw const DeviceNotConnectedException(
            connectionType: ConnectionType.ble,
            requestedOperation: 'gatt_gateway: retransmit',
          );
        }
        if (attempt > 0) {
          _log.fine('No ACK from device yet, retransmitting (attempt $attempt/$_maxRetransmits)');
        }

        try {
          await _sendPackets(payloads);
        } catch (e) {
          if (pendingAck.completer.isCompleted) break;
          _log.warning('BLE write failed (attempt $attempt): $e');
        }

        try {
          await pendingAck.completer.future.timeout(_retransmitAfter(attempt));
          if (attempt > 0) {
            _log.info('ACK after $attempt retransmits (${elapsed.elapsedMilliseconds} ms)');
          }
          return;
        } on TimeoutException {
          // send again
        }
      }

      if (pendingAck.completer.isCompleted) {
        return pendingAck.completer.future;
      }
      _log.warning('No ACK from device after $_maxRetransmits retransmits (${elapsed.elapsed})');
      throw TimeoutException('No THP ACK from device after ${elapsed.elapsed}');
    } finally {
      if (identical(_pendingAck, pendingAck)) _pendingAck = null;
    }
  }

  void _onAckReceived(int controlByte) {
    final ackBit = (controlByte >> 3) & 1;
    final pendingAck = _pendingAck;
    if (pendingAck != null && pendingAck.ackBit == ackBit) {
      _completePendingAck();
    } else {
      _log.finer('Unexpected ACK (bit $ackBit) ignored');
    }
  }

  void _completePendingAck() {
    final pendingAck = _pendingAck;
    if (pendingAck != null && !pendingAck.completer.isCompleted) {
      pendingAck.completer.complete();
    }
  }

  Future<void> _sendAckFor(Uint8List firstPacket) {
    final seqBit = (firstPacket[0] >> 4) & 1;
    final writer = ByteDataWriter()
      ..writeUint8(THPControlByte.ackMessage.byte | (seqBit << 3))
      ..write(firstPacket.sublist(1, 3)) // channel
      ..writeUint16(crcLength);
    writer.writeUint32(CRC32.compute(writer.toBytes()));
    return _sendPackets(_packer.pack(writer.toBytes(), 244));
  }

  Future<void> _sendPackets(List<Uint8List> payloads) async {
    for (final payload in payloads) {
      await UniversalBle.write(
        trezor.device.id,
        trezor.device.deviceInfo.serviceId,
        characteristicWrite!.uuid,
        payload,
        withoutResponse: false,
        timeout: _bleWriteTimeout,
      );
    }
  }

  @override
  Future<bool> isRequiredServiceSupported() async {
    characteristicWrite = null;
    characteristicNotify = null;

    try {
      final bleDeviceInfo = trezor.device.deviceInfo;
      final service = await getService(bleDeviceInfo.serviceId);
      if (service != null) {
        characteristicWrite =
            await getCharacteristic(service, bleDeviceInfo.writeCharacteristicKey);
        characteristicNotify =
            await getCharacteristic(service, bleDeviceInfo.notifyCharacteristicKey);
      }
    } catch (e) {
      throw ServiceNotSupportedException(
        connectionType: ConnectionType.ble,
        nestedError: e,
        message: 'Required service not supported. '
            'Write characteristic: ${characteristicWrite != null}, '
            'Notify characteristic: ${characteristicNotify != null}',
      );
    }

    return characteristicWrite != null &&
        characteristicNotify != null &&
        characteristicWrite!.properties.contains(CharacteristicProperty.write) &&
        characteristicNotify!.properties.contains(CharacteristicProperty.notify);
  }

  @override
  Future<BleCharacteristic?> getCharacteristic(
    BleService service,
    String characteristic,
  ) async {
    try {
      return service.characteristics.firstWhere(
        (c) => c.uuid.toLowerCase() == characteristic.toLowerCase(),
        orElse: () => throw Exception('Characteristic not found'),
      );
    } catch (e) {
      return null;
    }
  }

  @override
  void onServicesInvalidated() {
    characteristicWrite = null;
    characteristicNotify = null;
  }

  int get mtu => _mtu;

  @override
  Future<BleService?> getService(String serviceId) async {
    try {
      final services = await UniversalBle.discoverServices(trezor.device.id);

      final targetUuid = serviceId.toLowerCase();

      return services.firstWhere(
        (s) =>
            s.uuid.toLowerCase() == targetUuid ||
            s.uuid.toLowerCase().startsWith(targetUuid),
        orElse: () => throw Exception('Service not found'),
      );
    } catch (e) {
      return null;
    }
  }

  @override
  Future<void> close() => disconnect();

  void _handleOnError(dynamic ex) {
    if (_pendingOperations.isEmpty) return;

    final request = _pendingOperations.removeFirst();
    request.completer.completeError(ex);
  }
}

class _Request {
  final TrezorOperation operation;
  final TrezorTransformer? transformer;
  final Completer completer;
  TrezorPackage? decodedPackage;
  Uint8List? firstPacket;

  _Request(this.operation, this.transformer, this.completer);
}

class _PendingAck {
  final int ackBit;
  final completer = Completer<void>();

  _PendingAck(this.ackBit);
}
