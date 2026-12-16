import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:logging/logging.dart';
import 'package:trezor_flutter/src/api/api.dart';
import 'package:trezor_flutter/src/operations/trezor/thp_ack_operation.dart';
import 'package:trezor_flutter/src/operations/trezor/v1_operation.dart';
import 'package:trezor_flutter/src/operations/trezor_operations.dart';
import 'package:trezor_flutter/src/trezor/protobuf/messages-management.pb.dart';
import 'package:trezor_flutter/src/trezor/protobuf/utils.dart';
import 'package:trezor_flutter/src/trezor/protocol/decoder.dart';
import 'package:trezor_flutter/src/trezor/protocol/thp_ack.dart';
import 'package:trezor_flutter/src/trezor/transformer/v1_transformer.dart';
import 'package:trezor_flutter/src/utils/buffer.dart';
import 'package:trezor_flutter/src/utils/exception_utils.dart';
import 'package:trezor_flutter/trezor_flutter.dart';
import 'package:trezor_usb_transport/trezor_usb_transport.dart';
import 'package:trezor_usb_transport/usb_device.dart';
import 'package:universal_platform/universal_platform.dart';

import 'protocol/constants/constants_v2.dart';

final _log = Logger('trezor_flutter.usb');

/// Upper bound of ACKs / retransmitted replies skipped while waiting for a single response.
const _maxSkippedPackets = 16;

class TrezorUsbManager extends ConnectionManager {
  bool _disposed = false;

  Uint8List? _lastRxMessage;

  final _usbTransport = TrezorUsbTransport();

  TrezorUsbManager();

  @override
  Future<void> connect(TrezorDevice device) async {
    if (_disposed) throw TrezorManagerDisposedException(connectionType);

    try {
      final usbDevice = UsbDevice.fromIdentifier(device.id);
      await _usbTransport.requestPermission(usbDevice);
      await _usbTransport.open(usbDevice);
      _lastRxMessage = null;
    } on PlatformException catch (ex) {
      throw TrezorExceptionUtils.fromPlatformException(ex, connectionType);
    }
  }

  @override
  Future<void> disconnect(String deviceId) async {
    if (_disposed) throw TrezorManagerDisposedException(connectionType);

    _lastRxMessage = null;
    try {
      await _usbTransport.close();
    } on PlatformException catch (ex) {
      throw TrezorExceptionUtils.fromPlatformException(ex, connectionType);
    }
  }

  @override
  Future<T> sendRawOperation<T>(
    TrezorDevice device,
    TrezorOperation<T> operation,
    TrezorTransformer? transformer,
  ) async {
    if (_disposed) throw TrezorManagerDisposedException(connectionType);

    try {
      final writer = ByteDataWriter();
      final payload = await operation.write(writer);
      await _usbTransport.transferOut(payload);

      final reader = ByteDataReader();
      if (operation is TrezorThpAckOperation) {
        _log.fine('Sent THP ACK ${toHex(payload)}');
        return operation.read(reader);
      }

      final response = await _readThpResponse();

      if (transformer != null) {
        final transformed = await transformer.onTransform([response.asUint8List()]);
        reader.add(transformed);
      } else {
        reader.add(response.asUint8List());
      }

      return operation.read(reader);
    } on PlatformException catch (ex) {
      throw TrezorExceptionUtils.fromPlatformException(ex, connectionType);
    }
  }

  @override
  Future<void> sendOutOfBand(TrezorDevice device, TrezorOperation operation) async {
    if (_disposed) throw TrezorManagerDisposedException(connectionType);

    try {
      final writer = ByteDataWriter();
      final payload = await operation.write(writer);
      await _usbTransport.transferOut(payload);
    } on PlatformException catch (ex) {
      throw TrezorExceptionUtils.fromPlatformException(ex, connectionType);
    }
  }

  @override // TODO this may need to be implemented
  Stream<BleConnectionState> get deviceStateChanges {
    if (_disposed) throw TrezorManagerDisposedException(connectionType);

    return const Stream.empty();
  }

  final Map<String, TrezorDevice> _usbDevices = {};

  @override
  Future<List<TrezorDevice>> get devices async {
    if (_disposed) throw TrezorManagerDisposedException(connectionType);

    try {
      final usbDevices = await _usbTransport.listDevices();

      for (final device in usbDevices) {
        final tDevice = TrezorDevice.usb(device);
        if (_usbDevices.keys.contains(tDevice.id)) continue;

        await connect(tDevice);

        try {
          final initialize = await sendRawOperation(
            tDevice,
            TrezorV1Operation(
              data: Initialize().writeToBuffer(),
              messageType: TrezorMessageType.initialize.raw,
            ),
            const V1Transformer(),
          );

          final feature = Features.fromBuffer(initialize.payload);

          _usbDevices[tDevice.id] = TrezorDevice.usb(
            device,
            TrezorDeviceType.fromInternalModel(feature.internalModel),
          );
        } on TrezorFailureException catch (e) {
          // Code 17 is invalid protocol happening only on Safe 7
          if (e.code == 17) {
            _usbDevices[tDevice.id] = TrezorDevice.usb(device, TrezorDeviceType.safe7);
          }
        } finally {
          disconnect(tDevice.id);
        }
      }

      return _usbDevices.values.toList();
    } on PlatformException catch (ex) {
      throw TrezorExceptionUtils.fromPlatformException(ex, connectionType);
    }
  }

  @override
  Future<AvailabilityState> get status async =>
      UniversalPlatform.isIOS ? AvailabilityState.unsupported : AvailabilityState.poweredOn;

  @override
  Stream<AvailabilityState> get statusStateChanges {
    if (_disposed) throw TrezorManagerDisposedException(connectionType);

    return const Stream.empty();
  }

  @override
  final ConnectionType connectionType = ConnectionType.usb;

  @override
  Future<void> dispose() async {
    _usbDevices.clear();

    if (_disposed) return;
    _disposed = true;

    try {
      await _usbTransport.close();
    } on PlatformException catch (ex) {
      throw TrezorExceptionUtils.fromPlatformException(ex, connectionType);
    }
  }

  Future<TrezorPackage> _readThpResponse() async {
    for (var skipped = 0; skipped <= _maxSkippedPackets; skipped++) {
      final response = await _readResponse();
      if (response is! TrezorPackageV2) return response;

      final controlByte = THPControlByte.decode(response.headers.controlByteRaw);
      if (controlByte == THPControlByte.ackMessage) {
        _log.fine('Device ACK (bit ${(response.headers.controlByteRaw >> 3) & 1}) skipped');
        continue;
      }
      if (!isThpDataMessage(controlByte)) return response;

      final bytes = response.asUint8List();
      final last = _lastRxMessage;
      if (last != null && listEquals(last, bytes)) {
        final ack = buildThpAckFor(bytes);
        _log.warning(
            'Device retransmitted its last reply (seq bit ${thpSeqBit(bytes)}), re-sending ACK ${toHex(ack)}');
        await _usbTransport.transferOut(ack);
        continue;
      }

      _log.fine('Received THP data message (seq bit ${thpSeqBit(bytes)}, ${bytes.length} bytes)');
      _lastRxMessage = bytes;
      return response;
    }

    throw TimeoutException(
        'No THP response from device after skipping $_maxSkippedPackets ACKs/retransmissions');
  }

  Future<TrezorPackage> _readResponse() async {
    final firstPackageRaw = await _usbTransport.transferIn();
    var package = TrezorDecoder.decodePackage(firstPackageRaw!);

    while (package.needsContinuationPacket) {
      final packageRaw = await _usbTransport.transferIn();
      final continuationPacket = TrezorDecoder.decodePackage(packageRaw!);

      if (package is TrezorPackageV1) {
        package = TrezorDecoder.reconstructV1Payload([package, continuationPacket]);
      } else if (package is TrezorPackageV2) {
        package = TrezorDecoder.reconstructV2Payload([package, continuationPacket]);
      }
    }

    return package;
  }
}
