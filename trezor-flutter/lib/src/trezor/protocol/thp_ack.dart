import 'dart:typed_data';

import 'package:trezor_flutter/src/trezor/crypto/crc32.dart';
import 'package:trezor_flutter/src/trezor/protocol/constants/constants_v2.dart';
import 'package:trezor_flutter/src/utils/buffer.dart';

bool isThpDataMessage(THPControlByte? controlByte) => const {
      THPControlByte.handshakeInitReq,
      THPControlByte.handshakeInitRes,
      THPControlByte.handshakeCompReq,
      THPControlByte.handshakeCompRes,
      THPControlByte.encrypted,
    }.contains(controlByte);

int thpSeqBit(Uint8List firstPacket) => (firstPacket[0] >> 4) & 1;

Uint8List buildThpAckFor(Uint8List firstPacket) {
  final writer = ByteDataWriter()
    ..writeUint8(THPControlByte.ackMessage.byte | (thpSeqBit(firstPacket) << 3))
    ..write(firstPacket.sublist(1, 3)) // channel
    ..writeUint16(crcLength);
  writer.writeUint32(CRC32.compute(writer.toBytes()));
  return writer.toBytes();
}

String toHex(Uint8List bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
