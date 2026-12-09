/// Gap-limit scanner against a fake Esplora client.
///
/// Guards the change-chain behaviour that a receive-only descriptor silently
/// breaks: a wallet whose descriptor covers only `/0/*` never has its change
/// addresses queried, so after a spend the balance drops by the whole
/// consumed input. Pasting Bitkey's full export (External + Internal) must
/// scan chain 1 and count the change.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:bag/models/network_route.dart';
import 'package:bag/services/wallet/esplora_client.dart';
import 'package:bag/services/wallet/wallet_engine.dart';
import 'package:bag/services/wallet/wallet_scanner.dart';

const _xpub1 =
    'xpub661MyMwAqRbcFtXgS5sYJABqqG9YLmC4Q1Rdap9gSE8NqtwybGhePY2gZ29ESFjqJoCu1Rupje8YtGqsefD265TMg7usUDFdp6W1EGMcet8';
const _xpub2 =
    'xpub661MyMwAqRbcFW31YEwpkMuc5THy2PSt5bDMsktWQcFF8syAmRUapSCGu8ED9W6oDMSgv6Zz8idoc4a6mr8BDzTJY47LJhkJ8UB7WEGuduB';

/// Answers from a fixed address → balance map; everything else is unused.
final class _FakeEsplora extends EsploraClient {
  final Map<String, int> balances;
  final queried = <String>[];

  _FakeEsplora(this.balances)
    : super(baseUrl: 'http://unused.invalid', route: const DirectRoute());

  @override
  Future<AddressStats> fetchAddress(String address) async {
    queried.add(address);
    final sats = balances[address];
    return AddressStats(hasTransactions: sats != null, balanceSats: sats ?? 0);
  }
}

const _zpub =
    'zpub6rFR7y4Q2AijBEqTUquhVz398htDFrtymD9xYYfG1m4wAcvPhXNfE3EfH1r1ADqtfSdVCToUG868RvUUkgDKf31mGDtKsAYz2oz2AGutZYs';

void main() {
  final full = parseDescriptor(
    'External: wsh(sortedmulti(2,$_xpub1/0/*,$_xpub2/0/*))\n'
    'Internal: wsh(sortedmulti(2,$_xpub1/1/*,$_xpub2/1/*))',
  );
  final receiveOnly = parseDescriptor(
    'wsh(sortedmulti(2,$_xpub1/0/*,$_xpub2/0/*))',
  );

  // Simulate "received 100k on receive #0, spent 10k, change 89k to change #0".
  final ref = DescriptorAddressSource(full);
  final receive0 = ref.addressAt(0, 0);
  final change0 = ref.addressAt(1, 0);
  final chain = {receive0: 0, change0: 89000}; // receive #0 fully spent

  test('full export counts change on chain 1', () async {
    final client = _FakeEsplora(chain);
    final balance = await scanWallet(DescriptorAddressSource(full), client);
    expect(balance.totalSats, 89000);
    expect(balance.usedAddressCount, 2);
    expect(balance.lastChangeIndex, 0);
    // Sentinel's frontier starts at the first unused index on each chain.
    expect(balance.nextExternalIndex, 1);
    expect(balance.nextChangeIndex, 1);
    expect(balance.utxoAddresses, [change0]);
    expect(client.queried, contains(change0));
  });

  test(
    'receive-only descriptor never touches chain 1 and misses change',
    () async {
      final client = _FakeEsplora(chain);
      final balance = await scanWallet(
        DescriptorAddressSource(receiveOnly),
        client,
      );
      expect(balance.totalSats, 0);
      expect(client.queried, isNot(contains(change0)));
      expect(balance.nextChangeIndex, 0); // no change chain at all
      // Every queried address is a receive address.
      final receiveAddresses = List.generate(
        client.queried.length,
        (i) => ref.addressAt(0, i),
      );
      expect(client.queried, receiveAddresses);
    },
  );

  test('an empty wallet reports index 0 as the next unused, not 1', () async {
    final client = _FakeEsplora({});
    final balance = await scanWallet(DescriptorAddressSource(full), client);
    expect(balance.lastExternalIndex, 0); // legacy: 0 also means "none"
    expect(balance.nextExternalIndex, 0);
    expect(balance.nextChangeIndex, 0);
  });

  test('gap limit: stops 20 unused addresses past the last used one', () async {
    final client = _FakeEsplora({ref.addressAt(0, 5): 1});
    await scanWallet(DescriptorAddressSource(receiveOnly), client);
    // Batches of 4 over clearnet: indices 0..27 cover 5 + 20 gap (=26).
    expect(client.queried.length, 28);
    expect(client.queried, isNot(contains(ref.addressAt(0, 28))));
  });

  group('address list', () {
    final z = ZpubAddressSource(parseZpub(_zpub));

    test('no gap limit for an address list', () async {
      // 30 addresses; only the last one has ever been used.
      final list = [for (var i = 0; i < 30; i++) z.addressAt(0, i)];
      final client = _FakeEsplora({list.last: 5000});
      final balance = await scanWallet(AddressListSource(list), client);
      expect(balance.totalSats, 5000);
      expect(balance.usedAddressCount, 1);
      expect(balance.utxoAddresses, [list.last]);
      expect(client.queried.toSet(), list.toSet());
      expect(client.queried, hasLength(30));
    });

    test('an address list of 3 asks for exactly 3 addresses', () async {
      final list = [for (var i = 0; i < 3; i++) z.addressAt(0, i)];
      final client = _FakeEsplora({});
      await scanWallet(AddressListSource(list), client);
      expect(client.queried.toSet(), list.toSet());
      expect(client.queried, hasLength(3));
    });

    test('a zpub scan still stops 20 unused addresses past the last used '
        'one', () async {
      // An empty wallet asks for 20 addresses per chain, rounded up to the
      // batch size (4 over clearnet), not more.
      final client = _FakeEsplora({});
      await scanWallet(ZpubAddressSource(parseZpub(_zpub)), client);
      expect(client.queried, hasLength(40));
    });
  });
}
