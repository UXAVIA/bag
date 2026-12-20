/// Taproot primitives: BIP340/341 tweaking, BIP350 bech32m, BIP386/387 scripts.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:bag/services/wallet/wallet_engine.dart';

const x1 =
    'xpub661MyMwAqRbcFtXgS5sYJABqqG9YLmC4Q1Rdap9gSE8NqtwybGhePY2gZ29ESFjqJoCu1Rupje8YtGqsefD265TMg7usUDFdp6W1EGMcet8';
const nums = '50929b74c1a04954b78b4b6035e97a5e078a5a0f28ec96d547bfee9ace803ac0';

Uint8List fromHex(String hex) {
  final h = hex.replaceAll(' ', '');
  return Uint8List.fromList(List.generate(
      h.length ~/ 2, (i) => int.parse(h.substring(i * 2, i * 2 + 2), radix: 16)));
}

String hex(List<int> b) =>
    b.map((v) => v.toRadixString(16).padLeft(2, '0')).join();

void main() {
  group('BIP341 wallet vectors', () {
    final cases = (jsonDecode(
                File('test/wallet/vectors/bip341_wallet_test_vectors.json')
                    .readAsStringSync())['scriptPubKey'] as List)
        .cast<Map<String, dynamic>>();

    Uint8List rootOf(dynamic tree) => tree is Map
        ? tapLeafHash(fromHex(tree['script'] as String),
            leafVersion: tree['leafVersion'] as int)
        : tapBranchHash(rootOf((tree as List)[0]), rootOf(tree[1]));

    test('all 7 scriptPubKey cases produce the published address', () {
      expect(cases, hasLength(7));
      for (final c in cases) {
        final tree = c['given']['scriptTree'];
        final q = taprootOutputKey(
            fromHex(c['given']['internalPubkey'] as String),
            tree == null ? null : rootOf(tree));
        expect(hex(q), c['intermediary']['tweakedPubkey']);
        expect(xOnlyToP2tr(q), c['expected']['bip350Address']);
      }
    });
  });

  group('BIP86', () {
    const vectors = {
      'cc8a4bc64d897bddc5fbc2f670f7a8ba0b386779106cf1223c6fc5d7cd6fc115':
          'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr',
      '83dfe85a3151d2517290da461fe2815591ef69f2b18a2ce63f01697a8b313145':
          'bc1p4qhjn9zdvkux4e44uhx8tc55attvtyu358kutcqkudyccelu0was9fqzwh',
      '399f1b2f4393f29a18c937859c5dd8a77350103157eb880f02e8c08214277cef':
          'bc1p3qkhfews2uk44qtvauqyr2ttdsw7svhkl9nkm9s9c3x4ax5h60wqwruhk7',
    };
    test('key-path-only output keys', () {
      vectors.forEach((k, addr) =>
          expect(xOnlyToP2tr(taprootOutputKey(fromHex(k))), addr));
    });
  });

  group('BIP386 / BIP387 scripts', () {
    final a34 = fromHex(
        'a34b99f22c790c4e36b2b3c2c35a36db06226e41c692fc82b8b56ac1c540c5bd');
    final k669 = fromHex(
        '669b8afcec803a0d323e9a17f3ea8e68e8abe5a278020a929adbec52421adbd0');
    String spk(Uint8List q) => '5120${hex(q)}';

    test(
        'tr(KEY)',
        () => expect(spk(taprootOutputKey(a34)),
            '512077aab6e066f8a7419c5ab714c12c67d25007ed55a43cadcacb4d7a970a093f11'));
    test(
        'tr(KEY,pk(KEY))',
        () => expect(
            spk(taprootOutputKey(a34, tapLeafHash(buildTapPkScript(k669)))),
            '512017cf18db381d836d8923b1bdb246cfcd818da1a9f0e6e7907f187f0b2f937754'));
    test(
        'tr(KEY,multi_a(1,KEY))',
        () => expect(
            spk(taprootOutputKey(
                a34, tapLeafHash(buildMultiAScript(1, [k669])))),
            '5120eb5bd3894327d75093891cc3a62506df7d58ec137fcd104cdd285d67816074f3'));

    test('BIP387 sortedmulti_a(2, xpubA/*, xpubB/0/0/*) under NUMS, indexes 0–2',
        () {
      final a = parseExtendedPubKey(
          'xpub6ERApfZwUNrhLCkDtcHTcxd75RbzS1ed54G1LkBUHQVHQKqhMkhgbmJbZRkrgZw4koxb5JaHWkY4ALHY2grBGRjaDMzQLcgJvLJuZZvRcEL');
      final b = deriveChild(
          deriveChild(
              parseExtendedPubKey(
                  'xpub68NZiKmJWnxxS6aaHmn81bvJeTESw724CRDs6HbuccFQN9Ku14VQrADWgqbhhTHBaohPX4CjNLf9fq9MYo6oDaPPLPxSb7gwQN3ih19Zm4Y'),
              0),
          0);
      const want = [
        '5120abd47468515223f58a1a18edfde709a7a2aab2b696d59ecf8c34f0ba274ef772',
        '5120fe62e7ed20705bd1d3678e072bc999acb014f07795fa02cb8f25a7aa787e8cbd',
        '51201311093750f459039adaa2a5ed23b0f7a8ae2c2ffb07c5390ea37e2fb1050b41',
      ];
      for (var i = 0; i < 3; i++) {
        final keys = sortPubKeysBip67([
          xOnly(deriveChild(a, i).publicKey),
          xOnly(deriveChild(b, i).publicKey),
        ]);
        expect(
            spk(taprootOutputKey(
                fromHex(nums), tapLeafHash(buildMultiAScript(2, keys)))),
            want[i]);
      }
    });

    test('leaf hash of a 274-byte script uses the fd compact size', () {
      final root = deriveChild(parseExtendedPubKey(x1), 0);
      final keys = [
        for (var i = 0; i < 8; i++) xOnly(deriveChild(root, i).publicKey)
      ];
      expect(hex(keys.first),
          '756de182c5dd4b717ea87e693006da62dbb3cddaa4a5cad2ed1f5bbab755f0f5');
      final script = buildMultiAScript(5, keys);
      expect(script, hasLength(274));
      expect(hex(tapLeafHash(script)),
          '7c1a2390f5fdc70b045c0dd50f2b7751b11bc2fdfd5a339186c058fcc9565593');
      expect(
          xOnlyToP2tr(
              taprootOutputKey(fromHex(nums), tapLeafHash(script))),
          'bc1pp6x793ndht2ynf5qfn0gcqkwun768vjem3c62kdw4cru694ns7rs0f4upq');
    });

    test('multi_a rejects 17 keys and a threshold above the key count', () {
      expect(() => buildMultiAScript(1, List.filled(17, k669)),
          throwsA(isA<DescriptorException>()));
      expect(() => buildMultiAScript(2, [k669]),
          throwsA(isA<DescriptorException>()));
      expect(() => buildMultiAScript(0, [k669]),
          throwsA(isA<DescriptorException>()));
    });
  });

  group('unspendable internal key', () {
    test('r = 0 is the NUMS point itself',
        () => expect(hex(taprootUnspendableKey(Uint8List(32))), nums));
    test(
        'Coldcard r= example',
        () => expect(
            hex(taprootUnspendableKey(fromHex(
                '77ec0c0fdb9733e6a3c753b1374c4a465cba80dff52fc196972640a26dd08b76'))),
            '0789a03aa822dc19f16104b8dcacfc6edbc2484292217fe98e9fbfbc2de02d1f'));
    test(
        'r at or above the curve order is refused',
        () => expect(
            () => taprootUnspendableKey(fromHex(
                'fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141')),
            throwsA(isA<DescriptorException>())));
  });

  group('guards', () {
    test('an x coordinate that is not on the curve is refused', () {
      // x = 5: 5^3 + 7 = 132 has no square root mod p (BIP340 lift_x test case).
      final bad = Uint8List(32)..[31] = 5;
      expect(() => taprootOutputKey(bad), throwsA(isA<DescriptorException>()));
    });
    test(
        'bech32 v0 addresses are unchanged',
        () => expect(
            ZpubAddressSource(parseZpub(
                    'zpub6rFR7y4Q2AijBEqTUquhVz398htDFrtymD9xYYfG1m4wAcvPhXNfE3EfH1r1ADqtfSdVCToUG868RvUUkgDKf31mGDtKsAYz2oz2AGutZYs'))
                .addressAt(0, 0),
            'bc1qcr8te4kr609gcawutmrza0j4xv80jy8z306fyu'));
  });
}
