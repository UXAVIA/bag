/// Adding a wallet made of plain addresses: the Pro gate, the canonical stored
/// list, the scan it starts, and a refused list adding nothing.
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bag/core/constants/app_constants.dart';
import 'package:bag/models/chain_analysis.dart';
import 'package:bag/models/network_route.dart';
import 'package:bag/models/wallet_entry.dart';
import 'package:bag/providers/esplora_client_provider.dart';
import 'package:bag/providers/network_settings_provider.dart';
import 'package:bag/providers/purchase_provider.dart';
import 'package:bag/providers/shared_preferences_provider.dart';
import 'package:bag/providers/wallets_provider.dart';
import 'package:bag/services/network/route_gate.dart';
import 'package:bag/services/wallet/wallet_engine.dart';
import 'package:bag/services/wallet/biometric_storage_service.dart';
import 'package:bag/services/wallet/esplora_client.dart';

final class _CountingEsplora extends EsploraClient {
  _CountingEsplora()
    : super(
        baseUrl: AppConstants.explorerBlockstream,
        route: const DirectRoute(),
      );
  final seen = <String>[];

  @override
  Future<AddressStats> fetchAddress(String address) async {
    seen.add(address);
    return const AddressStats(hasTransactions: false, balanceSats: 0);
  }

  @override
  Future<List<RawUtxo>> fetchUtxos(String address) async {
    seen.add(address);
    return const [];
  }
}

class _Pro extends ProUnlockedNotifier {
  _Pro(this._v);
  final bool _v;
  @override
  bool build() => _v;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    RouteGate.debugProbeOverride = (_) async => RouteStatus.available;
  });
  tearDown(() {
    RouteGate.debugProbeOverride = null;
    RouteGate.invalidateCache();
  });

  Future<(ProviderContainer, _CountingEsplora)> container(bool pro) async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    final p = await SharedPreferences.getInstance();
    final esplora = _CountingEsplora();
    final c = ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(p),
      initialProxyConfigProvider.overrideWithValue(null),
      initialExplorerUrlProvider.overrideWithValue(''),
      initialWalletsProvider.overrideWithValue(const []),
      esploraClientProvider.overrideWithValue(esplora),
      proUnlockedProvider.overrideWith(() => _Pro(pro)),
    ]);
    addTearDown(c.dispose);
    return (c, esplora);
  }

  test('addAddressWallet does nothing without Pro', () async {
    final (c, esplora) = await container(false);
    await c
        .read(walletsProvider.notifier)
        .addAddressWallet('12ho33tJq5o4uQUnyEemErAgeTfS7YoXDc');
    expect(c.read(walletsProvider), isEmpty);
    expect(await const FlutterSecureStorage().readAll(), isEmpty);
    expect(esplora.seen, isEmpty);
  });

  test('addAddressWallet stores the canonical list and scans', () async {
    final (c, esplora) = await container(true);
    await c.read(walletsProvider.notifier).addAddressWallet(
          '12ho33tJq5o4uQUnyEemErAgeTfS7YoXDc\n'
          'BC1QW508D6QEJXTDG4Y5R3ZARVARY0C5XW7KV8F3T4',
          label: 'Coins',
        );
    final w = c.read(walletsProvider).single;
    expect((w.kind, w.label, w.descriptorSummary),
        (WalletKind.addresses, 'Coins', '2 addresses'));
    expect(
      await readWalletSecretForScanningById(w.id),
      '12ho33tJq5o4uQUnyEemErAgeTfS7YoXDc\n'
      'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4',
    );
    expect(esplora.seen, isNotEmpty, reason: 'a scan was started');
    expect(c.read(walletsProvider).single.lastScanAt, isNotNull);
  });

  test('a refused list adds nothing', () async {
    final (c, _) = await container(true);
    await expectLater(
      c
          .read(walletsProvider.notifier)
          .addAddressWallet('1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN3'),
      throwsA(isA<AddressException>()),
    );
    expect(c.read(walletsProvider), isEmpty);
    expect(await const FlutterSecureStorage().readAll(), isEmpty);
  });
}
