/// Plain Bitcoin address decoding and address-list parsing.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:bag/services/wallet/wallet_engine.dart';

const zpub =
    'zpub6rFR7y4Q2AijBEqTUquhVz398htDFrtymD9xYYfG1m4wAcvPhXNfE3EfH1r1ADqtfSdVCToUG868RvUUkgDKf31mGDtKsAYz2oz2AGutZYs';

void main() {
  String? err(String s) {
    try {
      parseBitcoinAddress(s);
      return null;
    } on AddressException catch (e) {
      return e.message;
    }
  }

  String? listErr(String s) {
    try {
      parseAddressList(s);
      return null;
    } on AddressException catch (e) {
      return e.message;
    }
  }

  const invalid = 'That is not a valid Bitcoin address — check for a typo';
  const testnet = 'That is a testnet address — Bag watches mainnet only';
  const unsupported = "That address type isn't supported yet";

  group('parseBitcoinAddress', () {
    const ok = {
      '12ho33tJq5o4uQUnyEemErAgeTfS7YoXDc':
          '12ho33tJq5o4uQUnyEemErAgeTfS7YoXDc', // issue #14
      '1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2':
          '1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2',
      '3J98t1WpEZ73CNmQviecrnyiWrnqRhWNLy':
          '3J98t1WpEZ73CNmQviecrnyiWrnqRhWNLy',
      'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4':
          'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4',
      'bc1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3qccfmv3':
          'bc1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3qccfmv3',
      'bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqzk5jj0':
          'bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqzk5jj0',
      'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr':
          'bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr',
    };
    ok.forEach(
      (a, want) => test(
        'accepts ${a.substring(0, 8)}…',
        () => expect(parseBitcoinAddress(a), want),
      ),
    );

    test(
      'upper-case bech32 is canonicalised',
      () => expect(
        parseBitcoinAddress('BC1QW508D6QEJXTDG4Y5R3ZARVARY0C5XW7KV8F3T4'),
        'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4',
      ),
    );
    test(
      'surrounding whitespace is ignored',
      () => expect(
        parseBitcoinAddress('  1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2\n'),
        '1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2',
      ),
    );

    const refused = {
      '1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN3': invalid, // last character changed
      '12ho33tJq5o4uQUnyEemErAgeTfS7YoXDC':
          invalid, // case of one character changed
      'Bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4': invalid, // mixed case
      'tc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vq5zuyut':
          invalid, // unknown hrp
      'bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqh2y7hd':
          invalid, // bech32 on v1
      'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kemeawh': invalid, // bech32m on v0
      'bc1p38j9r5y49hruaue7wxjce0updqjuyyx0kh56v8s25huc6995vvpql3jow4':
          invalid, // bad character
      'BC130XLXVLHEMJA6C4DQV22UAPCTQUPFHLXM9H8Z3K2E72Q4K9HCZ7VQ7ZWS8R':
          invalid, // version 17
      'bc1pw5dgrnzv': invalid, // 1-byte program
      'BC1QR508D6QEJXTDG4Y5R3ZARVARYV98GJ9P': invalid, // v0, 16 bytes
      'bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7v07qwwzcrf':
          invalid, // padding
      'bc1gmk9yu': invalid,
      'hello': invalid,
      '': invalid,
      'zpub6rFR7y4Q2AijBEqTUquhVz398htDFrtymD9xYYfG1m4wAcvPhXNfE3EfH1r1ADqtfSdVCToUG868RvUUkgDKf31mGDtKsAYz2oz2AGutZYs':
          invalid,
      'mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn': testnet,
      '2MzQwSSnBHWHqSAqtTVQ6v47XtaisrJa1Vc': testnet,
      'tb1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3q0sl5k7': testnet,
      'tb1pqqqqp399et2xygdj5xreqhjjvcmzhxw4aywxecjdzew6hylgvsesf3hn0c': testnet,
      'bc1pw508d6qejxtdg4y5r3zarvary0c5xw7kw508d6qejxtdg4y5r3zarvary0c5xw7kt5nd6y':
          unsupported, // v1, 40 bytes
      'BC1SW50QGDZ25J': unsupported, // v16
      'bc1zw508d6qejxtdg4y5r3zarvaryvaxxpcs': unsupported, // v2
    };
    // Structure before network (F4): a broken tb1 is invalid, a well formed
    // bcrt1 is testnet. Vectors from docs/superpowers/plans/2026-12-02-address-vectors.py.
    test('a malformed testnet address is invalid, not testnet', () {
      expect(err('tb1qqqqqqqqqqqqqqqqqqqqqqqqqqq9qvjjc'), invalid);
    });
    test('a well formed regtest address is testnet', () {
      expect(err('bcrt1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqdku202'), testnet);
    });

    // F3: no case folding may turn a non-ASCII character into an ASCII one.
    test('refuses a Kelvin sign in an upper-case bech32 address', () {
      expect(
        err('BC1QW508D6QEJXTDG4Y5R3ZARVARY0C5XW7\u212A' 'V8F3T4'),
        invalid,
      );
    });
    test('refuses a Cyrillic look-alike in a Base58 address', () {
      expect(err('1BvBMSEYstWetqTFn5Au4m4GFg7xJaNV\u041d2'), invalid);
      expect(err('12ho33tJq5o4uQUnyEemErAgeTfS7YoXD\u0441'), invalid);
    });

    // F2: the letters "xprv" can occur inside a valid address.
    test('accepts a valid address that contains xprv', () {
      const a = 'bc1qqqqqxprvqqqqqqqqqqqqqqqqqqqqqqqqmyta7j';
      expect(parseBitcoinAddress(a), a);
    });

    test('isWifPrivateKey decodes WIF keys only', () {
      expect(isWifPrivateKey('5HueCGU8rMjxEXxiPuD5BDku4MkFqeZyd4dZ1jvhTVqvbTLvyTJ'), isTrue);
      expect(isWifPrivateKey('KwdMAjGmerYanjeui5SHS7JkmpZvVipYvB2LJGU1ZxJwYvP98617'), isTrue);
      expect(isWifPrivateKey('12ho33tJq5o4uQUnyEemErAgeTfS7YoXDc'), isFalse);
      expect(isWifPrivateKey('5HueCGU8rMjxEXxiPuD5BDku4MkFqeZyd4dZ1jvhTVqvbTLvyTK'), isFalse);
      expect(isWifPrivateKey('hello'), isFalse);
    });

    var n = 0;
    refused.forEach(
      (a, want) => test('refuses #${n++}', () => expect(err(a), want)),
    );

    test('matches the encoders the wallet already uses', () {
      final s = ZpubAddressSource(parseZpub(zpub));
      for (var i = 0; i < 5; i++) {
        final a = s.addressAt(0, i);
        expect(parseBitcoinAddress(a), a);
      }
    });
  });

  group('parseAddressList', () {
    const a = '12ho33tJq5o4uQUnyEemErAgeTfS7YoXDc';
    const b = '3J98t1WpEZ73CNmQviecrnyiWrnqRhWNLy';
    const c = 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4';
    test('one address', () => expect(parseAddressList(' $a '), [a]));
    test(
      'separators and blank lines',
      () => expect(parseAddressList('$a\n\n$b,  $c ;\n'), [a, b, c]),
    );
    test(
      'duplicates are kept once',
      () =>
          expect(parseAddressList('$a $b $a ${c.toUpperCase()} $c'), [a, b, c]),
    );
    test('one bad address refuses the whole list, by position', () {
      expect(
        listErr('$a\n1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN3\n$c'),
        'Address 2: $invalid',
      );
      expect(
        listErr(
          '$a tb1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3q0sl5k7',
        ),
        'Address 2: $testnet',
      );
    });
    test(
      'a single bad address has no position prefix',
      () => expect(listErr('1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN3'), invalid),
    );
    test('empty', () {
      expect(listErr(''), 'Enter a Bitcoin address');
      expect(listErr(' \n , ;'), 'Enter a Bitcoin address');
    });
    test('the limit is 50 distinct addresses', () {
      final src = ZpubAddressSource(parseZpub(zpub));
      final many = [for (var i = 0; i < 51; i++) src.addressAt(0, i)];
      expect(parseAddressList(many.take(50).join('\n')), hasLength(50));
      expect(
        listErr(many.join('\n')),
        'An address wallet holds at most 50 addresses — split them into several wallets',
      );
    });
    test('summary', () {
      expect(addressListSummary(1), '1 address');
      expect(addressListSummary(3), '3 addresses');
    });
    test(
      'an AddressException is a DescriptorException',
      () => expect(
        () => parseAddressList(''),
        throwsA(isA<DescriptorException>()),
      ),
    );
  });
}
