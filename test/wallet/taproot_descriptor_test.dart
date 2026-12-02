/// tr() descriptor parsing (BIP386/387/389): accepted forms, merging, refusals.
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:bag/models/wallet_entry.dart';
import 'package:bag/services/wallet/wallet_engine.dart';
import 'package:bag/services/wallet/wallet_store.dart';

const x1 =
    'xpub661MyMwAqRbcFtXgS5sYJABqqG9YLmC4Q1Rdap9gSE8NqtwybGhePY2gZ29ESFjqJoCu1Rupje8YtGqsefD265TMg7usUDFdp6W1EGMcet8';
const x2 =
    'xpub661MyMwAqRbcFW31YEwpkMuc5THy2PSt5bDMsktWQcFF8syAmRUapSCGu8ED9W6oDMSgv6Zz8idoc4a6mr8BDzTJY47LJhkJ8UB7WEGuduB';
const x3 =
    'xpub6BgBgsespWvERF3LHQu6CnqdvfEvtMcQjYrcRzx53QJjSxarj2afYWcLteoGVky7D3UKDP9QyrLprQ3VCECoY49yfdDEHGCtMMj92pReUsQ';
const nums = '50929b74c1a04954b78b4b6035e97a5e078a5a0f28ec96d547bfee9ace803ac0';

Uint8List fromHex(String h) => Uint8List.fromList(
    [for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);

String hex(List<int> b) =>
    b.map((v) => v.toRadixString(16).padLeft(2, '0')).join();

// BIP380 descsum_create, written from the reference implementation.
const _inputCharset =
    "0123456789()[],'/*abcdefgh@:\$%{}IJKLMNOPQRSTUVWXYZ&+-.;<=>?!^_|~ijklmnopqrstuvwxyzABCDEFGH`#\"\\ ";
const _checksumCharset = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';

int _polymod(List<int> symbols) {
  const gen = [0xf5dee51989, 0xa9fdca3312, 0x1bab10e32d, 0x3706b1677a, 0x644d626ffd];
  var chk = 1;
  for (final v in symbols) {
    final top = chk >> 35;
    chk = ((chk & 0x7ffffffff) << 5) ^ v;
    for (var i = 0; i < 5; i++) {
      if ((top >> i) & 1 == 1) chk ^= gen[i];
    }
  }
  return chk;
}

String descsumFor(String body) {
  final symbols = <int>[];
  var clsCount = 0;
  var cls = 0;
  for (final ch in body.split('')) {
    final pos = _inputCharset.indexOf(ch);
    symbols.add(pos & 31);
    cls = cls * 3 + (pos >> 5);
    clsCount++;
    if (clsCount == 3) {
      symbols.add(cls);
      cls = 0;
      clsCount = 0;
    }
  }
  if (clsCount > 0) symbols.add(cls);
  final chk = _polymod([...symbols, 0, 0, 0, 0, 0, 0, 0, 0]) ^ 1;
  return [for (var i = 0; i < 8; i++) _checksumCharset[(chk >> (5 * (7 - i))) & 31]].join();
}

void main() {
DescriptorException? errorOf(String d) {
  try { parseDescriptor(d); return null; } on DescriptorException catch (e) { return e; }
}

group('tr() parsing', () {
  test('single key', () {
    final d = parseDescriptor('tr($x3/<0;1>/*)');
    expect(d.scriptType, DescriptorScriptType.p2tr);
    expect(d.taproot!.tree, isNull);
    expect(d.taproot!.internalKey, isA<TapRangedKey>());
    expect(d.keys, hasLength(1));
    expect((d.keys.single.receiveChain, d.keys.single.changeChain), (0, 1));
    expect(d.isMultisig, isFalse);
    expect(d.summary, 'single key · taproot');
  });

  test("origin markers ' and h are both accepted", () {
    expect(parseDescriptor("tr([73c5da0a/86'/0'/0']$x3/<0;1>/*)").summary, 'single key · taproot');
    expect(parseDescriptor('tr([73c5da0a/86h/0h/0h]$x3/<0;1>/*)').summary, 'single key · taproot');
  });

  test('a single sortedmulti_a leaf under the NUMS key', () {
    final d = parseDescriptor('tr($nums,sortedmulti_a(2,$x1/<0;1>/*,$x2/<0;1>/*,$x3/<0;1>/*))');
    expect(d.taproot!.internalKey, isA<TapFixedKey>());
    final leaf = d.taproot!.tree as TapMultiALeaf;
    expect((leaf.threshold, leaf.sorted, leaf.keys.length), (2, true, 3));
    expect(d.keys, hasLength(3));
    expect((d.isMultisig, d.threshold), (true, 2));
    expect(d.summary, '2-of-3 multisig · taproot');
  });

  test('a tree of leaves', () {
    final d = parseDescriptor('tr($x1/<0;1>/*,{pk($x2/<0;1>/*),{pk($x3/<0;1>/*),sortedmulti_a(2,$x1/<0;1>/*,$x2/<0;1>/*,$x3/<0;1>/*)}})');
    final root = d.taproot!.tree as TapBranch;
    expect(root.left, isA<TapPkLeaf>());
    expect((root.right as TapBranch).right, isA<TapMultiALeaf>());
    expect(d.taproot!.leafCount, 3);
    expect(d.keys, hasLength(6)); // x1, x2, x3, then x1, x2, x3 again
    expect(d.isMultisig, isFalse);
    expect(d.summary, 'taproot · 3 script paths');
  });

  test('one pk leaf reads "1 script path"', () =>
      expect(parseDescriptor('tr($x1/<0;1>/*,pk($x2/<0;1>/*))').summary, 'taproot · 1 script path'));

  test('whitespace after commas is tolerated', () => expect(
      parseDescriptor('tr($nums, sortedmulti_a(2, $x1/<0;1>/*, $x2/<0;1>/*))').summary,
      '2-of-2 multisig · taproot'));

  test('a compressed fixed key is taken as its x coordinate', () {
    final d = parseDescriptor('tr(02$nums,pk($x1/<0;1>/*))');
    expect(hex((d.taproot!.internalKey as TapFixedKey).xOnlyKey), nums);
  });

  test('Coldcard r=<hex> internal key', () {
    final d = parseDescriptor('tr(r=77ec0c0fdb9733e6a3c753b1374c4a465cba80dff52fc196972640a26dd08b76,sortedmulti_a(2,$x1/<0;1>/*,$x2/<0;1>/*))');
    expect(hex((d.taproot!.internalKey as TapFixedKey).xOnlyKey),
        '0789a03aa822dc19f16104b8dcacfc6edbc2484292217fe98e9fbfbc2de02d1f');
  });

  test('a receive-only tr descriptor parses but is flagged', () {
    final d = parseDescriptor('tr($x3/0/*)');
    expect(d.isReceiveOnly, isTrue);
    expect(d.summary, 'single key · taproot · receive-only');
  });
});

group('tr() merging', () {
  test('Core-style receive + change tr descriptors merge into one wallet', () {
    // Checksums are omitted here; the next test covers checksummed input.
    final d = parseDescriptor('tr($x3/0/*)\ntr($x3/1/*)');
    expect((d.keys.single.receiveChain, d.keys.single.changeChain), (0, 1));
    expect(d.taproot, isNotNull);
    expect(d.isReceiveOnly, isFalse);
  });

  test('a tr descriptor with a valid BIP380 checksum is accepted, a wrong one refused', () {
    final ok = errorOf('tr($x3/<0;1>/*)#${descsumFor('tr($x3/<0;1>/*)')}');
    expect(ok, isNull);
    expect(errorOf('tr($x3/<0;1>/*)#qqqqqqqq')!.message, contains('checksum does not match'));
  });

  test('External/Internal halves of a tapscript multisig merge; sortedmulti_a order is free', () {
    final d = parseDescriptor(
        'External: tr($nums,sortedmulti_a(2,$x1/0/*,$x2/0/*))\n'
        'Internal: tr($nums,sortedmulti_a(2,$x2/1/*,$x1/1/*))');
    expect((d.keys.first.receiveChain, d.keys.first.changeChain), (0, 1));
  });

  test('multi_a halves with a different key order are different wallets', () => expect(
      errorOf('tr($nums,multi_a(2,$x1/0/*,$x2/0/*))\ntr($nums,multi_a(2,$x2/1/*,$x1/1/*))')!.message,
      contains('different wallets')));

  test('a tr and a wsh descriptor of the same keys are different wallets', () => expect(
      errorOf('tr($x3/0/*)\nwpkh($x3/1/*)')!.message, contains('different wallets')));

  test('halves with a different internal key are different wallets', () => expect(
      errorOf('tr($x1/0/*,pk($x2/0/*))\ntr($x3/1/*,pk($x2/1/*))')!.message,
      contains('different wallets')));
});

group('tr() refusals', () {
  const cases = <String, String>{
    // descriptor → exact message
    'tr($x1/<0;1>/*,and_v(v:pk($x2/<0;1>/*),older(1000)))':
        "Taproot miniscript wallets aren't supported yet — Bag reads tr() with pk, multi_a and sortedmulti_a script paths",
    'tr($x1/<0;1>/*,{pk($x2/<0;1>/*),or_d(pk($x3/<0;1>/*),older(10))})':
        "Taproot miniscript wallets aren't supported yet — Bag reads tr() with pk, multi_a and sortedmulti_a script paths",
    'tr(musig($x1,$x2)/<0;1>/*)': "MuSig2 (musig) wallets aren't supported yet",
    'tr($x1/<0;1>/*,pk(musig($x2,$x3)/<0;1>/*))': "MuSig2 (musig) wallets aren't supported yet",
    'rawtr($x1/<0;1>/*)': "rawtr() descriptors can't be watched — export the tr() descriptor from your wallet",
    'wsh(tr($x1/<0;1>/*))': 'tr() can only be the outermost descriptor',
    'sh(tr($x1/<0;1>/*))': 'tr() can only be the outermost descriptor',
    'tr($x1/<0;1>/*,sortedmulti(2,$x2/<0;1>/*,$x3/<0;1>/*))': 'Inside tr(...) use multi_a or sortedmulti_a, not multi or sortedmulti',
    'wsh(sortedmulti_a(2,$x1/<0;1>/*,$x2/<0;1>/*))': 'multi_a and sortedmulti_a are only valid inside tr(...)',
    'tr(r=@,sortedmulti_a(2,$x1/<0;1>/*,$x2/<0;1>/*))':
        "This template leaves the internal key to the signing device (r=@). Export the wallet's full descriptor from the device or coordinator instead.",
    'tr($x1/<0;1>/*,pk(r=77ec0c0fdb9733e6a3c753b1374c4a465cba80dff52fc196972640a26dd08b76))':
        'r= is only valid as the internal key of tr(...)',
    'tr($nums)': 'This descriptor describes a single address, not a wallet — Bag needs extended public keys (xpub…/<0;1>/*)',
    'tr($nums,pk($nums))': 'This descriptor describes a single address, not a wallet — Bag needs extended public keys (xpub…/<0;1>/*)',
    'tr(04a34b99f22c790c4e36b2b3c2c35a36db06226e41c692fc82b8b56ac1c540c5bd5b8dec5235a0fa8722476c7709c02559e3aa73aa03918ba2d492eea75abea235,pk($x1/<0;1>/*))':
        'Uncompressed public keys are not valid in a Taproot descriptor',
    'tr($x1/<0;1>/*,sortedmulti_a(3,$x2/<0;1>/*,$x3/<0;1>/*))': 'Invalid threshold 3 for 2 keys',
    'tr($x1/<0;1>/*,sortedmulti_a(0,$x2/<0;1>/*))': 'Invalid threshold 0 for 1 keys',
    'tr($x1/<0;1>/*,sortedmulti_a(a,$x2/<0;1>/*))': 'Multisig threshold is not a number',
    'tr($x1/<0;1>/*,{pk($x2/<0;1>/*)})': 'Malformed Taproot script tree',
    'tr($x1/<0;1>/*,{pk($x2/<0;1>/*),pk($x3/<0;1>/*),pk($x1/<0;1>/*)})': 'Malformed Taproot script tree',
    'tr($x1/<0;1>/*,pk($x2/<0;1>/*),pk($x3/<0;1>/*))': 'Malformed Taproot script tree',
    'tr()': 'Descriptor contains an empty key',
  };
  var n = 0;
  cases.forEach((d, msg) {
    n++;
    test('refuses #$n ${d.split('(').first}… — $msg', () => expect(errorOf(d)?.message, msg));
  });

  group('a bare extended key (no wildcard path) is refused inside tr()', () {
    const msg = 'Descriptor must end in a wildcard path (…/*)';
    test('internal key', () => expect(errorOf('tr($x3)')!.message, msg));
    test('pk leaf', () => expect(errorOf('tr($x1/<0;1>/*,pk($x2))')!.message, msg));
    test('multi_a leaf', () => expect(
        errorOf('tr($nums,sortedmulti_a(2,$x1/<0;1>/*,$x2))')!.message, msg));
    test('trailing slash', () => expect(errorOf('tr($x3/)')!.message, msg));
    test('origin with no path', () =>
        expect(errorOf('tr([73c5da0a/86h/0h/0h]$x3)')!.message, msg));
    test('pk leaf with trailing slash', () =>
        expect(errorOf('tr($x1/<0;1>/*,pk($x2/))')!.message, msg));
    test('origin with a wildcard path parses', () => expect(
        parseDescriptor('tr([73c5da0a/86h/0h/0h]$x3/<0;1>/*)').summary,
        'single key · taproot'));
    test('hardened step still named', () => expect(
        errorOf("tr($x1/0'/*)")!.message, contains('Hardened derivation')));
    test('an explicit /* is still accepted', () =>
        expect(parseDescriptor('tr($x3/*)').summary, 'single key · taproot'));
    test('wpkh keeps its legacy behaviour', () =>
        expect(parseDescriptor('wpkh($x3)').scriptType, DescriptorScriptType.p2wpkh));
  });

  test('mismatched multipaths are refused', () => expect(
      errorOf('tr($x1/<0;1>/*,pk($x2/<2;3>/*))')!.message,
      contains('different derivation paths')));

  test('a miniscript leaf is refused by name', () => expect(
      errorOf('tr($nums,and_v(v:pk($x1/<0;1>/*),older(52560)))')!.message,
      startsWith("Taproot miniscript wallets aren't supported yet")));

  test('only the miniscript and MuSig2 refusals carry a vote link', () {
    expect(errorOf('tr($nums,and_v(v:pk($x1/<0;1>/*),older(52560)))')!.voteUrl,
        'https://bitbag.app/vote/taproot-miniscript');
    expect(errorOf('tr(musig($x1,$x2)/<0;1>/*)')!.voteUrl, 'https://bitbag.app/vote/musig2');
    expect(kTaprootMiniscriptVoteUrl, 'https://bitbag.app/vote/taproot-miniscript');
    expect(kMusigVoteUrl, 'https://bitbag.app/vote/musig2');
    for (final d in ['rawtr($x1/<0;1>/*)', 'tr($nums)', 'tr(r=@,pk($x1/<0;1>/*))', 'wsh(tr($x1/<0;1>/*))']) {
      expect(errorOf(d)!.voteUrl, isNull, reason: d);
    }
  });

  test('a private key inside tr() is caught first', () => expect(
      errorOf('tr(xprv9s21ZrQH143K3QTDL4LXw2F7HEK3wJUD2nW2nRk4stbPy6cq3jPPqjiChkVvvNKmPGJxWUtg6LnF5kejMRNNU3TGtRBeJgk33yuGBxrMPHi/<0;1>/*)')!.message,
      contains('PRIVATE key')));

  test('hardened steps after the key are refused', () => expect(
      errorOf("tr($x1/0'/*)")!.message, contains('Hardened derivation')));

  group('malformed leaves and private keys (final review)', () {
    const xprv =
        'xprv9s21ZrQH143K3QTDL4LXw2F7HEK3wJUD2nW2nRk4stbPy6cq3jPPqjiChkVvvNKmPGJxWUtg6LnF5kejMRNNU3TGtRBeJgk33yuGBxrMPHi';
    test('text after a pk leaf is malformed, with no vote link', () {
      final e = errorOf('tr($x1/<0;1>/*,pk($x2/<0;1>/*)abc)')!;
      expect(e.message, 'Malformed Taproot script tree');
      expect(e.voteUrl, isNull);
    });
    test('text after a tree is malformed, with no vote link', () {
      final e = errorOf(
          'tr($x1/<0;1>/*,{pk($x2/<0;1>/*),pk($x3/<0;1>/*)}x)')!;
      expect(e.message, 'Malformed Taproot script tree');
      expect(e.voteUrl, isNull);
    });
    test('text after a multi_a leaf is malformed', () => expect(
        errorOf('tr($x1/<0;1>/*,sortedmulti_a(1,$x2/<0;1>/*)z)')!.message,
        'Malformed Taproot script tree'));
    test('an xprv in a miniscript leaf is caught before the miniscript refusal', () {
      final e = errorOf(
          'tr($x1/<0;1>/*,and_v(v:pk($xprv/<0;1>/*),older(10)))')!;
      expect(e.message, contains('PRIVATE key'));
      expect(e.voteUrl, isNull);
    });
    test('an xprv inside musig is caught before the musig refusal', () {
      final e = errorOf('tr(musig($xprv,$x2)/<0;1>/*)')!;
      expect(e.message, contains('PRIVATE key'));
      expect(e.voteUrl, isNull);
    });
    test('an off-curve 64-hex internal key is refused', () => expect(
        errorOf('tr(0000000000000000000000000000000000000000000000000000000000000005,pk($x1/<0;1>/*))')!
            .message,
        'Descriptor contains a key that is not a valid point'));
    test('equal multipath values are refused in tr()', () => expect(
        errorOf('tr($x3/<0;0>/*)')!.message,
        'Multipath descriptors must declare two different chains, e.g. <0;1>'));
    test('<1;0> still parses', () =>
        expect(parseDescriptor('tr($x3/<1;0>/*)').summary, 'single key · taproot'));
  });

  test('nine leaves are refused', () {
    String leaf(int i) => 'pk($x1/<0;1>/*)';
    // A left-deep tree of 9 pk leaves.
    var tree = leaf(0);
    for (var i = 1; i < 9; i++) { tree = '{$tree,${leaf(i)}}'; }
    expect(errorOf('tr($x2/<0;1>/*,$tree)')!.message,
        "Taproot descriptors with more than 8 script paths aren't supported");
  });

  test('17 keys in one leaf are refused', () {
    final keys = List.filled(17, '$x1/<0;1>/*').join(',');
    expect(errorOf('tr($x2/<0;1>/*,multi_a(1,$keys))')!.message,
        'multi_a supports at most 16 keys per script path');
  });
});

  group('DescriptorAddressSource · taproot', () {
    // descriptor → addresses at 0/0, 0/1, 1/0 (BIP86, or the Python reference).
    final vectors = <String, List<String>>{
      'tr($x3/<0;1>/*)': [
        'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr',
        'bc1p4qhjn9zdvkux4e44uhx8tc55attvtyu358kutcqkudyccelu0was9fqzwh',
        'bc1p3qkhfews2uk44qtvauqyr2ttdsw7svhkl9nkm9s9c3x4ax5h60wqwruhk7',
      ],
      'tr($nums,sortedmulti_a(2,$x1/<0;1>/*,$x2/<0;1>/*))': [
        'bc1pwmx58xj22jer2cmmtjp6dwnha3f6u7z54mvwyh04waz5hy33g27qcklplw',
        'bc1pmtsss27pcecqu05w9sp7lrgqvrwen940e0wanx4nmrhfrp562m4sw7xn7c',
        'bc1p9dk2gk6zs22rh6ar6xtjmhntntyxqq6z4p78kunuupvg7l872hpseuqyr9',
      ],
      'tr($nums,multi_a(2,$x1/<0;1>/*,$x2/<0;1>/*))': [
        'bc1p72crklccuvkw0hu6e6mq3dhsz5wyq4ud88nx6alaw2c5w6fvc7hqz66yjj',
        'bc1p6krplwhyh6g84q8g96es2fnrhykxlyy3tzzen5cytgc90ler5msqdyxap7',
        'bc1p4yc20skrtqq6em6ze58998m8anygrgv8p24wrmp5ndaaj0renw0sg6tqfa',
      ],
      'tr($x1/<0;1>/*,pk($x2/<0;1>/*))': [
        'bc1p748fj9343uxnahk50mzhl2lzy5e4nsnljrfea078eqfsdkn48qcs8ggnkv',
        'bc1pne3cv37vqar0xsyz6h8wt9ahr282kr7y59ztw2ndxsk2vd8l6rfsq54pfe',
        'bc1p3429z048ce9ytdpfycdy3gjjt5f8gxcn2295fh9yghu32lg07p0qecrgd5',
      ],
      'tr($x1/<0;1>/*,{pk($x2/<0;1>/*),pk($x3/<0;1>/*)})': [
        'bc1pgae3zg0ekzrrutmk9rtse8f6wper4g0rqcdkz0smq6gaxrd6x0wqe96ydp',
        'bc1pvnwzthrpuefnrwkaxq7jjczmkdmq0mayskeyulf86qgkxftkt4pq8jhujn',
        'bc1psvp8taq6ut7jvkc54a4prwc5324lr79lh0e533frta56j2vjalesqlzka8',
      ],
      'tr($x1/<0;1>/*,{pk($x2/<0;1>/*),{pk($x3/<0;1>/*),sortedmulti_a(2,$x1/<0;1>/*,$x2/<0;1>/*,$x3/<0;1>/*)}})': [
        'bc1p9ruzyetec6n64v4hlax9nvl5mk00dwqux8z7f2x65rcguwrevd3s9494r8',
        'bc1pf74ljs0ac9mw35xfehzhdsec8wkuefld6rlv5ztn97jxzjma2jwq8eaw2z',
        'bc1ph9rhe9d09y074n2nrytdmjyc3nrk9smmesvcmprnhghazjkgyh8q8llyc3',
      ],
      'tr(r=77ec0c0fdb9733e6a3c753b1374c4a465cba80dff52fc196972640a26dd08b76,sortedmulti_a(2,$x1/<0;1>/*,$x2/<0;1>/*))': [
        'bc1pargse44a6zy250j5u7g3asltgg83nf4g3qtddfe60q7selsugxps2str5y',
        'bc1pyay9slqd49q0h4tr7gqp5zz244ksksvz9kjvegfz97fsgxa29yns83rpph',
        'bc1phtu67fmm20tpnxyldt2ffcaqhad7gut79cg6lehj9ek8v3tl854sm36a8f',
      ],
    };
    vectors.forEach((d, want) => test(d.substring(0, 24), () {
      final s = DescriptorAddressSource(parseDescriptor(d));
      expect([s.addressAt(0, 0), s.addressAt(0, 1), s.addressAt(1, 0)], want);
      expect(s.hasChain(1), isTrue);
    }));

    test('multi_a is order-dependent, sortedmulti_a is not', () {
      String at(String d) => DescriptorAddressSource(parseDescriptor(d)).addressAt(0, 0);
      expect(at('tr($nums,multi_a(2,$x2/<0;1>/*,$x1/<0;1>/*))'),
          isNot(at('tr($nums,multi_a(2,$x1/<0;1>/*,$x2/<0;1>/*))')));
      expect(at('tr($nums,sortedmulti_a(2,$x2/<0;1>/*,$x1/<0;1>/*))'),
          at('tr($nums,sortedmulti_a(2,$x1/<0;1>/*,$x2/<0;1>/*))'));
    });

    test('swapping the two branches of a tree does not change the address', () {
      String at(String d) => DescriptorAddressSource(parseDescriptor(d)).addressAt(0, 0);
      expect(at('tr($x1/<0;1>/*,{pk($x3/<0;1>/*),pk($x2/<0;1>/*)})'),
          'bc1pgae3zg0ekzrrutmk9rtse8f6wper4g0rqcdkz0smq6gaxrd6x0wqe96ydp');
    });

    test('merged receive + change halves derive the same addresses as <0;1>', () {
      final s = DescriptorAddressSource(parseDescriptor('tr($x3/0/*)\ntr($x3/1/*)'));
      expect(s.addressAt(1, 0), 'bc1p3qkhfews2uk44qtvauqyr2ttdsw7svhkl9nkm9s9c3x4ax5h60wqwruhk7');
    });

    test('a bare /* descriptor derives straight off the key', () {
      final s = DescriptorAddressSource(parseDescriptor('tr($x3/*)'));
      expect(s.addressAt(0, 0), 'bc1p34w5xzczeel9l8tle39nu763pvhjschtmv7wewxy3qv0c5rgskds7ta5fq');
      expect(s.hasChain(1), isFalse);
    });

    test('buildAddressSource handles a stored tr descriptor', () => expect(
        buildAddressSource(WalletKind.descriptor, 'tr($x3/<0;1>/*)').addressAt(0, 0),
        'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr'));
  });
}
