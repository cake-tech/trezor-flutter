import 'dart:math';
import 'dart:typed_data';

import 'package:fixnum/fixnum.dart';
import 'package:logging/logging.dart';
import 'package:pointycastle/digests/keccak.dart';
import 'package:trezor_flutter/src/trezor/protobuf/coins/messages-monero.pb.dart';
import 'package:trezor_flutter/src/trezor/protobuf/utils.dart';
import 'package:trezor_flutter/src/utils/hex_utils.dart';
import 'package:trezor_flutter/trezor_flutter.dart';

final _log = Logger('trezor_flutter.monero.syncKeyImages');

/// Transfer details sent per [MoneroKeyImageSyncStepRequest].
///
/// A THP device (Safe 7) holds a whole message in a fixed 8704 byte buffer, in both directions,
/// and the step answer takes ~131 bytes per key image. A step with more than 66 transfer
/// details is therefore refused with `Failure_FirmwareError: Failed to get a sufficiently large
/// buffer`. 10 is the batch size of Monero's own Trezor client (device_trezor.cpp).
const moneroKeyImageSyncBatchSize = 10;

/// ChaCha20-Poly1305 nonce of an exported key image
const _ivLength = 12;

/// Key image and its signature (3 * 32 bytes) plus the Poly1305 tag
const _blobLength = 96 + 16;

const _encKeyLength = 32;

Future<MoneroKeyImageResponse> moneroSyncKeyImages(TrezorClient client,
    {required List<MoneroKeyImageTxData> tdis, required Iterable<int> addressN}) async {
  _log.info('Syncing ${tdis.length} key images');
  final stopwatch = Stopwatch()..start();

  // Compute hash of all tdis for verification
  final tdHashes = <Uint8List>[];
  for (final tdi in tdis) {
    final kck = KeccakDigest(256)
      ..update(Uint8List.fromList(hex.decode(tdi.outKey)), 0, 32)
      ..update(Uint8List.fromList(hex.decode(tdi.txPubKey)), 0, 32);

    for (final addKeyRaw in tdi.additionalTxPubKeys) {
      final addKey = Uint8List.fromList(hex.decode(addKeyRaw));
      kck.update(addKey, 0, addKey.length);
    }

    final indexVarint = _encodeVarint(tdi.internalOutputIndex);
    kck.update(indexVarint, 0, indexVarint.length);

    final hash = Uint8List(kck.digestSize);
    kck.doFinal(hash, 0);
    tdHashes.add(hash);
  }

  final finalKck = KeccakDigest(256);
  for (final hash in tdHashes) {
    finalKck.update(hash, 0, hash.length);
  }

  final hashBytes = Uint8List(finalKck.digestSize);
  finalKck.doFinal(hashBytes, 0);

  _log.fine('ExportInit: hash=${hex.encode(hashBytes)}');
  final initResponse = await client.call(
    MoneroKeyImageExportInitRequest(
      num: Int64(tdis.length),
      addressN: addressN,
      hash: hashBytes,
    ).writeToBuffer(),
    TrezorMessageType.moneroKeyImageExportInitRequest,
  );
  _expectType(initResponse.$1, TrezorMessageType.moneroKeyImageExportInitAck);

  final allKeyImages = <MoneroExportedKeyImage>[];

  for (var start = 0; start < tdis.length; start += moneroKeyImageSyncBatchSize) {
    final batch = tdis.sublist(start, min(start + moneroKeyImageSyncBatchSize, tdis.length));

    final syncStepRequest = MoneroKeyImageSyncStepRequest(
      tdis: batch.map(
        (e) => MoneroKeyImageSyncStepRequest_MoneroTransferDetails(
          outKey: hex.decode(e.outKey),
          txPubKey: hex.decode(e.txPubKey),
          additionalTxPubKeys: e.additionalTxPubKeys.map((a) => hex.decode(a)),
          internalOutputIndex: Int64(e.internalOutputIndex),
          subAddrMajor: e.subAddrMajor,
          subAddrMinor: e.subAddrMinor,
        ),
      ),
    );
    final stepRequestBytes = syncStepRequest.writeToBuffer();
    _log.fine('SyncStep: transfer details $start-${start + batch.length - 1} of ${tdis.length} '
        '(${stepRequestBytes.length} bytes)');
    final stepResponse = await client.call(
      stepRequestBytes,
      TrezorMessageType.moneroKeyImageSyncStepRequest,
    );
    _expectType(stepResponse.$1, TrezorMessageType.moneroKeyImageSyncStepAck);
    final stepData = MoneroKeyImageSyncStepAck.fromBuffer(stepResponse.$2);

    // A short answer would be imported as a complete one for the first outputs of the wallet,
    // so only accept exactly one well-formed key image per transfer detail.
    if (stepData.kis.length != batch.length) {
      throw TrezorProtocolException(
          'Key image sync: got ${stepData.kis.length} key images for ${batch.length} outputs');
    }
    for (final ki in stepData.kis) {
      if (ki.iv.length != _ivLength || ki.blob.length != _blobLength) {
        throw TrezorProtocolException('Key image sync: malformed key image '
            '(iv ${ki.iv.length} bytes, blob ${ki.blob.length} bytes)');
      }
    }

    allKeyImages.addAll(
      stepData.kis.map((e) => MoneroExportedKeyImage(hex.encode(e.iv), hex.encode(e.blob))),
    );

    _log.fine('SyncStep: received ${stepData.kis.length} key images '
        '(${stepResponse.$2.length} bytes, ${stopwatch.elapsedMilliseconds} ms since start)');
  }

  _log.fine('SyncFinal');
  final finalResponse = await client.call(
    MoneroKeyImageSyncFinalRequest().writeToBuffer(),
    TrezorMessageType.moneroKeyImageSyncFinalRequest,
  );
  _expectType(finalResponse.$1, TrezorMessageType.moneroKeyImageSyncFinalAck);
  final finalData = MoneroKeyImageSyncFinalAck.fromBuffer(finalResponse.$2);
  if (finalData.encKey.length != _encKeyLength) {
    throw TrezorProtocolException(
        'Key image sync: encryption key has ${finalData.encKey.length} bytes');
  }

  _log.info('Synced ${allKeyImages.length} key images in ${stopwatch.elapsedMilliseconds} ms');

  return MoneroKeyImageResponse(allKeyImages, hex.encode(finalData.encKey));
}

void _expectType(int received, TrezorMessageType expected) {
  if (received != expected.raw) {
    throw TrezorProtocolException(
        'Key image sync: expected ${expected.name} (${expected.raw}), got message type $received');
  }
}

Uint8List _encodeVarint(int n) {
  final bytes = <int>[];
  while (n >= 0x80) {
    bytes.add((n & 0x7f) | 0x80);
    n >>= 7;
  }
  bytes.add(n & 0x7f);

  return Uint8List.fromList(bytes);
}

class MoneroExportedKeyImage {
  final String iv;
  final String keyImage;

  const MoneroExportedKeyImage(this.iv, this.keyImage);
}

class MoneroKeyImageResponse {
  final List<MoneroExportedKeyImage> keyImages;
  final String signature;

  const MoneroKeyImageResponse(this.keyImages, this.signature);

  Map<String, dynamic> toMap() => {
        "key_images": keyImages.map((e) => {"iv": e.iv, "key_image": e.keyImage}).toList(),
        "signature": signature,
      };
}
