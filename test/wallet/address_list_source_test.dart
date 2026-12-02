/// The address list as an AddressSource, and the kind that stores it.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:bag/models/wallet_entry.dart';
import 'package:bag/services/wallet/wallet_engine.dart';
import 'package:bag/services/wallet/wallet_store.dart';

const a = '12ho33tJq5o4uQUnyEemErAgeTfS7YoXDc';
const b = '3J98t1WpEZ73CNmQviecrnyiWrnqRhWNLy';
const bip84Zpub =
    'zpub6rFR7y4Q2AijBEqTUquhVz398htDFrtymD9xYYfG1m4wAcvPhXNfE3EfH1r1ADqtfSdVCToUG868RvUUkgDKf31mGDtKsAYz2oz2AGutZYs';

void main() {
  test('an address list is chain 0 only, in order, and bounded', () {
    final s = AddressListSource([a, b]);
    expect((s.hasChain(0), s.hasChain(1)), (true, false));
    expect((s.addressAt(0, 0), s.addressAt(0, 1)), (a, b));
    expect((s.addressCount(0), s.addressCount(1)), (2, 0));
    expect(() => s.addressAt(0, 2), throwsRangeError);
  });

  test('derived sources are unbounded', () {
    expect(ZpubAddressSource(parseZpub(bip84Zpub)).addressCount(0), isNull);
    expect(
      DescriptorAddressSource(
        parseDescriptor('wpkh($bip84Zpub/<0;1>/*)'),
      ).addressCount(1),
      isNull,
    );
  });

  test('buildAddressSource reads a stored address list', () {
    final s = buildAddressSource(WalletKind.addresses, '$a\n$b');
    expect(s, isA<AddressListSource>());
    expect(s.addressCount(0), 2);
  });

  test('the kind round-trips through its name', () {
    expect(WalletKind.fromName('addresses'), WalletKind.addresses);
    expect(
      WalletKind.fromName(WalletKind.addresses.name),
      WalletKind.addresses,
    );
    expect(
      const WalletEntry(
        id: 'x',
        label: 'y',
        kind: WalletKind.addresses,
      ).isWatchOnly,
      isTrue,
    );
  });
}
