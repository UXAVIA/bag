import 'package:flutter_test/flutter_test.dart';

import 'package:bag/widgets/wallet_section.dart';

void main() {
  test('a zpub stays a zpub',
      () => expect(classifyZpubTabInput('  zpub6rFR7y4Q2AijBEq…  '), ZpubTabInput.zpub));

  test('a descriptor pasted in the zpub tab is routed to the descriptor path', () {
    expect(classifyZpubTabInput('tr(xpub6Bg…/<0;1>/*)#abcdefgh'),
        ZpubTabInput.descriptor);
    expect(classifyZpubTabInput('External: wsh(sortedmulti(2,xpub…/0/*))'),
        ZpubTabInput.descriptor);
  });

  test('a bare xpub gets the wrap-it hint', () {
    for (final p in ['xpub6Bg…', 'ypub6X…', 'Ypub6j…', 'Zpub74…', ' XPUB6…']) {
      expect(classifyZpubTabInput(p), ZpubTabInput.bareXpub, reason: p);
    }
    expect(kBareXpubHint, contains('tr(xpub…/<0;1>/*)'));
  });

  test('anything else is left to the zpub parser',
      () => expect(classifyZpubTabInput('hello'), ZpubTabInput.zpub));

  test('an unfinished descriptor is still a descriptor',
      () => expect(classifyZpubTabInput('zpub6rFR7y4Q2AijBEq('), ZpubTabInput.descriptor));

  test('a bare xpub with a trailing space is still a bare xpub',
      () => expect(classifyZpubTabInput('xpub6BgBgsespWvERF3LHQu6CnqdvfEvtMcQjYrcRzx53QJjSxarj2afYWcLteoGVky7D3UKDP9QyrLprQ3VCECoY49yfdDEHGCtMMj92pReUsQ '),
          ZpubTabInput.bareXpub));

  test('a refusal from the zpub tab carries the re-paste hint',
      () => expect(descriptorErrorFromZpubTab('X'),
          'X\n\nPasted a whole export? Paste it again here — this field keeps its lines.'));

  test('addresses typed in the first tab are classified as addresses', () {
    for (final s in [
      '12ho33tJq5o4uQUnyEemErAgeTfS7YoXDc',
      ' 3J98t1WpEZ73CNmQviecrnyiWrnqRhWNLy ',
      'BC1QW508D6QEJXTDG4Y5R3ZARVARY0C5XW7KV8F3T4',
      'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr',
      'tb1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3q0sl5k7',
      '12ho33tJq5o4uQUnyEemErAgeTfS7YoXDc\n3J98t1WpEZ73CNmQviecrnyiWrnqRhWNLy',
      '12ho33tJq5o4uQUnyEemErAgeTfS7YoXDc, bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4',
    ]) {
      expect(classifyZpubTabInput(s), ZpubTabInput.addresses, reason: s);
    }
  });

  test('the earlier classes are unchanged', () {
    expect(classifyZpubTabInput('zpub6rFR7y4Q2AijBEq…'), ZpubTabInput.zpub);
    expect(classifyZpubTabInput('hello'), ZpubTabInput.zpub);
    expect(classifyZpubTabInput('xpub6Bg…'), ZpubTabInput.bareXpub);
    expect(classifyZpubTabInput('tr(xpub6Bg…/<0;1>/*)'), ZpubTabInput.descriptor);
  });

  const zpub =
      'zpub6rFR7y4Q2AijBEqTUquhVz398htDFrtymD9xYYfG1m4wAcvPhXNfE3EfH1r1ADqtfSdVCToUG868RvUUkgDKf31mGDtKsAYz2oz2AGutZYs';
  const xpub =
      'xpub6BgBgsespWvERF3LHQu6CnqdvfEvtMcQjYrcRzx53QJjSxarj2afYWcLteoGVky7D3UKDP9QyrLprQ3VCECoY49yfdDEHGCtMMj92pReUsQ';

  test('a zpub wrapped across lines or spaces is still one zpub (F1)', () {
    final cut = zpub.length ~/ 2;
    for (final sep in ['\n', ' ', '\r\n', ' \n ']) {
      final wrapped = zpub.substring(0, cut) + sep + zpub.substring(cut);
      expect(classifyZpubTabInput(wrapped), ZpubTabInput.zpub, reason: sep);
      expect(normalizeZpubTabInput(wrapped), zpub, reason: sep);
    }
    final x = '${xpub.substring(0, 50)}\n${xpub.substring(50)}';
    expect(classifyZpubTabInput(x), ZpubTabInput.bareXpub);
    expect(normalizeZpubTabInput('  $zpub\n'), zpub);
  });

  group('private keys in the first tab (F2)', () {
    const wif = '5HueCGU8rMjxEXxiPuD5BDku4MkFqeZyd4dZ1jvhTVqvbTLvyTJ';
    const wifC = 'KwdMAjGmerYanjeui5SHS7JkmpZvVipYvB2LJGU1ZxJwYvP98617';
    const addr = '12ho33tJq5o4uQUnyEemErAgeTfS7YoXDc';
    test('an address containing xprv is not a private key', () {
      const a = 'bc1qqqqqxprvqqqqqqqqqqqqqqqqqqqqqqqqmyta7j';
      expect(classifyZpubTabInput(a), ZpubTabInput.addresses);
      expect(zpubTabHasPrivateKey(a), isFalse);
      expect(zpubTabHasPrivateKey('$addr\n$a'), isFalse);
    });
    test('a lone WIF key is caught', () {
      expect(zpubTabHasPrivateKey(wif), isTrue);
      expect(zpubTabHasPrivateKey(wifC), isTrue);
    });
    test('a WIF or xprv token in a list is caught', () {
      expect(zpubTabHasPrivateKey('$addr\n$wif'), isTrue);
      expect(zpubTabHasPrivateKey('$wifC, $addr'), isTrue);
      expect(zpubTabHasPrivateKey('$addr XPRV9s21ZrQH143K'), isTrue);
    });
    test('the zpub, xpub and descriptor paths are unchanged', () {
      expect(zpubTabHasPrivateKey(zpub), isFalse);
      expect(zpubTabHasPrivateKey(xpub), isFalse);
      expect(zpubTabHasPrivateKey('zprvAWgYBBk7JR8Gj'), isTrue);
      expect(zpubTabHasPrivateKey('wpkh(xprv9s21ZrQH143K/0/*)'), isTrue);
      expect(zpubTabHasPrivateKey('wpkh($xpub/0/*)'), isFalse);
    });
  });
}
