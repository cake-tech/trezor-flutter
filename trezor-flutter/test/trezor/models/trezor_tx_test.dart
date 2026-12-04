import 'package:test/test.dart';
import 'package:trezor_flutter/src/models/trezor_tx.dart';
import 'package:trezor_flutter/src/utils/hex_utils.dart';

// BIP32 test vector 1: https://github.com/bitcoin/bips/blob/master/bip-0032.mediawiki#test-vector-1
const kMasterXpub =
    "xpub661MyMwAqRbcFtXgS5sYJABqqG9YLmC4Q1Rdap9gSE8NqtwybGhePY2gZ29ESFjqJoCu1Rupje8YtGqsefD265TMg7usUDFdp6W1EGMcet8";
const kChildXpub =
    "xpub68Gmy5EdvgibQVfPdqkBBCHxA5htiqg55crXYuXoQRKfDBFA1WEjWgP6LHhwBZeNK1VTsfTFUHCdrfp1bgwQ9xv5ski8PX9rL2dZXvgGDnw";

void main() {
  group('TrezorHDNode.fromXpub', () {
    test('parses master xpub (m)', () {
      final node = TrezorHDNode.fromXpub(kMasterXpub);

      expect(node.depth, 0);
      expect(node.fingerprint, 0);
      expect(node.childNum, 0);
      expect(hex.encode(node.chainCode),
          "873dff81c02f525623fd1fe5167eac3a55a049de3d314bb42ee227ffed37d508");
      expect(hex.encode(node.publicKey),
          "0339a36013301597daef41fbe593a02cc513d0b55527ec2df1050e2e8ff49c85c2");
    });

    test('parses hardened child xpub (m/0H)', () {
      final node = TrezorHDNode.fromXpub(kChildXpub);

      expect(node.depth, 1);
      expect(node.fingerprint, 0x3442193e);
      expect(node.childNum, 0x80000000);
      expect(hex.encode(node.chainCode),
          "47fdacbd0f1097043b78c63c20c34ef4ed9a111d980047ad16282c7ae6236141");
      expect(hex.encode(node.publicKey),
          "035a784662a4a20a65bf6aab9ae98a6c068a81c52e4b032c0fb5400c706cfccc56");
    });

    test('toProtoBuf carries all fields', () {
      final node = TrezorHDNode.fromXpub(kChildXpub);
      final proto = node.toProtoBuf();

      expect(proto.depth, node.depth);
      expect(proto.fingerprint, node.fingerprint);
      expect(proto.childNum, node.childNum);
      expect(proto.chainCode, node.chainCode);
      expect(proto.publicKey, node.publicKey);
      expect(proto.hasPrivateKey(), isFalse);
    });

    test('rejects invalid checksum', () {
      final tampered = kMasterXpub.substring(0, kMasterXpub.length - 1) +
          (kMasterXpub.endsWith('8') ? '9' : '8');

      expect(() => TrezorHDNode.fromXpub(tampered), throwsArgumentError);
    });

    test('rejects invalid length', () {
      expect(() => TrezorHDNode.fromXpub(kMasterXpub.substring(0, 60)), throwsArgumentError);
    });
  });
}
