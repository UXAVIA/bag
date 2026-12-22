part of 'wallet_engine.dart';

/// Taproot building blocks: BIP340 tagged hashes and x-only keys, BIP341
/// output-key tweaking and leaf/branch hashes, BIP387 `multi_a` scripts and
/// the BIP341 NUMS unspendable internal key. Nothing here logs a key, script
/// or address.

/// x-only hex of the BIP341 NUMS point H = lift_x(sha256(G uncompressed)).
const String taprootNumsKeyHex =
    '50929b74c1a04954b78b4b6035e97a5e078a5a0f28ec96d547bfee9ace803ac0';

final BigInt _fieldP = BigInt.parse(
    'fffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2f',
    radix: 16);

const _invalidKeyMessage = 'Descriptor contains a key that is not a valid point';

/// BIP340 tagged hash: sha256(sha256(tag) || sha256(tag) || msg).
Uint8List taggedHash(String tag, Uint8List msg) {
  final t = _sha256(Uint8List.fromList(tag.codeUnits));
  return _sha256(Uint8List.fromList([...t, ...t, ...msg]));
}

/// Drops the prefix byte of a 33-byte compressed key.
Uint8List xOnly(Uint8List compressedPubKey) {
  if (compressedPubKey.length != 33) {
    throw ArgumentError('Expected 33-byte compressed public key');
  }
  return Uint8List.fromList(compressedPubKey.sublist(1));
}

Uint8List _bigIntTo32(BigInt v) {
  final out = Uint8List(32);
  var x = v;
  for (var i = 31; i >= 0; i--) {
    out[i] = (x & BigInt.from(0xff)).toInt();
    x = x >> 8;
  }
  return out;
}

/// BIP340 lift_x: the curve point with this x and an even y, or null.
ECPoint? _liftX(Uint8List xBytes) {
  if (xBytes.length != 32) return null;
  final x = _bytesToBigInt(xBytes);
  if (x >= _fieldP) return null;
  final c = (x.modPow(BigInt.from(3), _fieldP) + BigInt.from(7)) % _fieldP;
  var y = c.modPow((_fieldP + BigInt.one) >> 2, _fieldP);
  if ((y * y) % _fieldP != c) return null;
  if (y.isOdd) y = _fieldP - y;
  return _secp256k1Params.curve.createPoint(x, y);
}

/// x(P + t·G) for the tweak [t] (already reduced), as 32 bytes.
Uint8List _tweakedX(ECPoint p, BigInt t) {
  final q = p + (_secp256k1Params.G * t)!;
  if (q == null || q.isInfinity) throw const Bip32InvalidChildException();
  return _bigIntTo32(q.x!.toBigInteger()!);
}

/// BIP341 output key: x(lift_x(internalKey) + t·G) with
/// t = TapTweak(internalKey || merkleRoot).
Uint8List taprootOutputKey(Uint8List internalKey, [Uint8List? merkleRoot]) {
  final p = _liftX(internalKey);
  if (p == null) throw const DescriptorException(_invalidKeyMessage);
  final t = _bytesToBigInt(taggedHash(
      'TapTweak', Uint8List.fromList([...internalKey, ...?merkleRoot])));
  if (t >= _curveN) throw const Bip32InvalidChildException();
  return _tweakedX(p, t);
}

List<int> _compactSize(int n) =>
    n < 253 ? [n] : [0xfd, n & 0xff, (n >> 8) & 0xff];

/// BIP341 leaf hash.
Uint8List tapLeafHash(Uint8List script, {int leafVersion = 0xc0}) =>
    taggedHash('TapLeaf',
        Uint8List.fromList([leafVersion, ..._compactSize(script.length), ...script]));

/// BIP341 branch hash; the two children are ordered lexicographically.
Uint8List tapBranchHash(Uint8List a, Uint8List b) {
  var aFirst = true;
  for (var i = 0; i < a.length && i < b.length; i++) {
    if (a[i] != b[i]) {
      aFirst = a[i] < b[i];
      break;
    }
  }
  return taggedHash('TapBranch',
      Uint8List.fromList(aFirst ? [...a, ...b] : [...b, ...a]));
}

/// `<key> OP_CHECKSIG` (BIP386 pk()).
Uint8List buildTapPkScript(Uint8List key) =>
    Uint8List.fromList([0x20, ...key, 0xac]);

/// BIP387 multi_a: `<k1> CHECKSIG <k2> CHECKSIGADD … <t> NUMEQUAL`, keys in the
/// order given.
Uint8List buildMultiAScript(int threshold, List<Uint8List> keys) {
  if (keys.length > 16) {
    throw const DescriptorException(
        'multi_a supports at most 16 keys per script path');
  }
  if (threshold < 1 || threshold > keys.length) {
    throw const DescriptorException('Threshold cannot exceed the number of keys');
  }
  final out = <int>[];
  for (var i = 0; i < keys.length; i++) {
    out.addAll([0x20, ...keys[i], i == 0 ? 0xac : 0xba]);
  }
  out.addAll([0x50 + threshold, 0x9c]);
  return Uint8List.fromList(out);
}

/// x(lift_x(NUMS) + r·G) for a 32-byte big-endian [r]; r = 0 gives NUMS.
Uint8List taprootUnspendableKey(Uint8List r) {
  final rv = _bytesToBigInt(r);
  if (r.length != 32 || rv >= _curveN) {
    throw const DescriptorException(
        'The r value of the internal key is out of range');
  }
  final h = _liftX(_hexTo32(taprootNumsKeyHex))!;
  if (rv == BigInt.zero) return _bigIntTo32(h.x!.toBigInteger()!);
  return _tweakedX(h, rv);
}

Uint8List _hexTo32(String h) => Uint8List.fromList(
    [for (var i = 0; i < 64; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);
