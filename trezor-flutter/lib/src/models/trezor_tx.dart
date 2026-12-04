import 'dart:typed_data';

import 'package:fast_base58/fast_base58.dart';
import 'package:fixnum/fixnum.dart';
import 'package:pointycastle/digests/sha256.dart';
import 'package:trezor_flutter/src/trezor/protobuf/messages-bitcoin.pb.dart';
import 'package:trezor_flutter/src/trezor/protobuf/messages-common.pb.dart';

class TrezorPrevTx {
  final TrezorPrevTxMeta meta;
  final List<TrezorPrevInput> inputs;
  final List<TrezorPrevOutput> outputs;
  final Uint8List extraData;

  TrezorPrevTx({
    required this.meta,
    required this.inputs,
    required this.outputs,
    Uint8List? extraData,
  }) : extraData = extraData ?? Uint8List(0);
}

class TrezorSignedTx {
  final Uint8List serializedTx;
  final List<Uint8List> signatures;

  const TrezorSignedTx({required this.serializedTx, required this.signatures});
}

class TrezorTxInput {
  /// previous transaction hash (reversed)
  final List<int> prevHash;

  /// previous transaction index
  final int prevIndex;

  final int amount;
  final int? sequence;

  final List<int>? origHash; // RBF
  final int? origIndex; // RBF

  /// required if script_type=EXTERNAL
  final List<int>? scriptPubkey;

  /// bit field of coinjoin-specific flags
  final int? coinjoinFlags;

  /// used by EXTERNAL, depending on script_pubkey
  final List<int>? scriptSig;

  /// used by EXTERNAL, depending on script_pubkey
  final List<int>? witness;

  /// used by EXTERNAL, depending on script_pubkey
  final List<int>? ownershipProof;

  /// used by EXTERNAL, depending on ownership_proof
  final List<int>? commitmentData;

  final List<int> addressPath;

  /// SPENDADDRESS, SPENDMULTISIG, SPENDWITNESS, SPENDP2SHWITNESS, SPENDTAPROOT
  final String? scriptType;

  final TrezorMultisig? multisig;

  const TrezorTxInput({
    required this.addressPath,
    required this.prevHash,
    required this.prevIndex,
    required this.amount,
    this.sequence,
    this.origHash,
    this.origIndex,
    this.scriptPubkey,
    this.coinjoinFlags,
    this.scriptSig,
    this.witness,
    this.ownershipProof,
    this.commitmentData,
    this.scriptType,
    this.multisig,
  });

  TxInput toProtoBuf() => TxInput(
        addressN: addressPath,
        prevHash: prevHash,
        prevIndex: prevIndex,
        scriptSig: scriptSig,
        sequence: sequence,
        scriptType: _getInputScriptType(scriptType),
        amount: Int64(amount),
        witness: witness,
        ownershipProof: ownershipProof,
        commitmentData: commitmentData,
        origHash: origHash,
        origIndex: origIndex,
        scriptPubkey: scriptPubkey,
        coinjoinFlags: coinjoinFlags,
        multisig: multisig?.toProtoBuf(),
      );

  InputScriptType? _getInputScriptType(String? inputScriptType) => switch (inputScriptType) {
        "SPENDADDRESS" => InputScriptType.SPENDADDRESS, // Legacy P2PKH
        "SPENDMULTISIG" => InputScriptType.SPENDMULTISIG,
        "SPENDP2SHWITNESS" => InputScriptType.SPENDP2SHWITNESS, // Nested SegWit
        "SPENDWITNESS" => InputScriptType.SPENDWITNESS, // Native SegWit
        "SPENDTAPROOT" => InputScriptType.SPENDTAPROOT, // Taproot
        _ => null,
      };
}

class TrezorTxOutput {
  final String? address;
  final List<int>? addressPath;
  final int amount;
  final String? scriptType;
  final List<int>? origHash; // RBF
  final int? origIndex; // RBF
  final TrezorMultisig? multisig;

  const TrezorTxOutput({
    this.address,
    this.addressPath,
    required this.amount,
    this.scriptType,
    this.origHash,
    this.origIndex,
    this.multisig,
  });

  TxOutput toProtoBuf() => TxOutput(
        address: address,
        addressN: addressPath,
        amount: Int64(amount),
        scriptType: _getOutputScriptType(scriptType),
        origHash: origHash,
        origIndex: origIndex,
        multisig: multisig?.toProtoBuf(),
      );

  OutputScriptType? _getOutputScriptType(String? inputScriptType) => switch (inputScriptType) {
        "PAYTOADDRESS" => OutputScriptType.PAYTOADDRESS,
        "PAYTOSCRIPTHASH" => OutputScriptType.PAYTOSCRIPTHASH,
        "PAYTOMULTISIG" => OutputScriptType.PAYTOMULTISIG,
        "PAYTOOPRETURN" => OutputScriptType.PAYTOOPRETURN,
        "PAYTOWITNESS" => OutputScriptType.PAYTOWITNESS,
        "PAYTOP2SHWITNESS" => OutputScriptType.PAYTOP2SHWITNESS,
        "PAYTOTAPROOT" => OutputScriptType.PAYTOTAPROOT,
        _ => null,
      };
}

class TrezorPrevTxMeta {
  final int? version;
  final int? lockTime;
  final int? inputsCount;
  final int? outputsCount;
  final int? extraDataLen;
  final int? expiry;
  final int? versionGroupId;
  final int? timestamp;
  final int? branchId;

  TrezorPrevTxMeta({
    this.version,
    this.lockTime,
    this.inputsCount,
    this.outputsCount,
    this.extraDataLen,
    this.expiry,
    this.versionGroupId,
    this.timestamp,
    this.branchId,
  });

  PrevTx toProtoBuf() => PrevTx(
        version: version,
        lockTime: lockTime,
        inputsCount: inputsCount,
        outputsCount: outputsCount,
        extraDataLen: extraDataLen,
        expiry: expiry,
        versionGroupId: versionGroupId,
        timestamp: timestamp,
        branchId: branchId,
      );
}

class TrezorPrevInput {
  final List<int> prevHash;
  final int prevIndex;
  final List<int> scriptSig;
  final int? sequence;

  const TrezorPrevInput({
    required this.prevHash,
    required this.prevIndex,
    required this.scriptSig,
    required this.sequence,
  });

  PrevInput toProtoBuf() => PrevInput(
        prevHash: prevHash,
        prevIndex: prevIndex,
        scriptSig: scriptSig,
        sequence: sequence,
      );
}

class TrezorPrevOutput {
  final int amount;
  final List<int> scriptPubkey;

  const TrezorPrevOutput({
    required this.amount,
    required this.scriptPubkey,
  });

  PrevOutput toProtoBuf() => PrevOutput(amount: Int64(amount), scriptPubkey: scriptPubkey);
}

class TrezorHDNode {
  final int depth;
  final int fingerprint;
  final int childNum;
  final Uint8List chainCode;
  final Uint8List publicKey;

  const TrezorHDNode({
    required this.depth,
    required this.fingerprint,
    required this.childNum,
    required this.chainCode,
    required this.publicKey,
  });

  factory TrezorHDNode.fromXpub(String xpub) {
    final raw = Uint8List.fromList(Base58Decode(xpub));
    if (raw.length != 82) throw ArgumentError("Invalid xpub length");

    final payload = raw.sublist(0, 78);
    final checksum = SHA256Digest().process(SHA256Digest().process(payload)).sublist(0, 4);
    for (var i = 0; i < 4; i++) {
      if (checksum[i] != raw[78 + i]) throw ArgumentError("Invalid xpub checksum");
    }

    final data = ByteData.sublistView(payload);
    return TrezorHDNode(
      depth: payload[4],
      fingerprint: data.getUint32(5),
      childNum: data.getUint32(9),
      chainCode: payload.sublist(13, 45),
      publicKey: payload.sublist(45, 78),
    );
  }

  HDNodeType toProtoBuf() => HDNodeType(
        depth: depth,
        fingerprint: fingerprint,
        childNum: childNum,
        chainCode: chainCode,
        publicKey: publicKey,
      );
}

class TrezorMultisig {
  final List<TrezorHDNode> nodes;

  final List<int> addressPath;

  final int m;

  final List<Uint8List>? signatures;

  /// true = sortedmulti (BIP67). Must match how the wallet descriptor was created.
  final bool sortedPubkeys;

  const TrezorMultisig({
    required this.nodes,
    required this.addressPath,
    required this.m,
    this.signatures,
    this.sortedPubkeys = true,
  });

  MultisigRedeemScriptType toProtoBuf() => MultisigRedeemScriptType(
        nodes: nodes.map((n) => n.toProtoBuf()),
        addressN: addressPath,
        m: m,
        signatures: signatures ?? List.filled(nodes.length, Uint8List(0)),
        pubkeysOrder:
            sortedPubkeys ? MultisigPubkeysOrder.LEXICOGRAPHIC : MultisigPubkeysOrder.PRESERVED,
      );
}
