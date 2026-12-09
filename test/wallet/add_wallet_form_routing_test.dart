/// A descriptor typed in the zpub tab moves the form to the Descriptor tab and
/// a refusal there tells the user to paste a multi-line export again.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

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
import 'package:bag/services/wallet/biometric_storage_service.dart';
import 'package:bag/services/wallet/esplora_client.dart';
import 'package:bag/widgets/wallet_section.dart';

class _Pro extends ProUnlockedNotifier {
  @override
  bool build() => true;
}

final class _QuietEsplora extends EsploraClient {
  _QuietEsplora()
      : super(
            baseUrl: AppConstants.explorerBlockstream,
            route: const DirectRoute());

  @override
  Future<AddressStats> fetchAddress(String address) async =>
      const AddressStats(hasTransactions: false, balanceSats: 0);

  @override
  Future<List<RawUtxo>> fetchUtxos(String address) async => const [];
}

void main() {
  testWidgets('a descriptor in the zpub tab lands on the Descriptor tab with the hint',
      (tester) async {
    tester.view.physicalSize = const Size(1100, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();

    await tester.pumpWidget(ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        proUnlockedProvider.overrideWith(_Pro.new),
      ],
      child: const MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: AddWalletForm())),
      ),
    ));

    await tester.tap(find.text('Add holding'));
    await tester.pumpAndSettle();

    // Fields in order: label, then the secret.
    await tester.enterText(find.byType(TextField).at(1), 'tr(garbage');
    await tester.tap(find.text('Connect Wallet'));
    await tester.pumpAndSettle();

    final picker = tester.widget<SegmentedButton<WalletKind>>(
        find.byType(SegmentedButton<WalletKind>));
    expect(picker.selected, {WalletKind.descriptor});
    expect(find.textContaining(kRepasteExportHint), findsOneWidget);
  });

  testWidgets('a mistyped address in the first tab is refused there',
      (tester) async {
    tester.view.physicalSize = const Size(1100, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();

    await tester.pumpWidget(ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        proUnlockedProvider.overrideWith(_Pro.new),
      ],
      child: const MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: AddWalletForm())),
      ),
    ));

    await tester.tap(find.text('Add holding'));
    await tester.pumpAndSettle();

    expect(find.text('zpub or address'), findsOneWidget);
    await tester.enterText(
        find.byType(TextField).at(1), '1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN3');
    await tester.tap(find.text('Connect Wallet'));
    await tester.pumpAndSettle();

    final picker = tester.widget<SegmentedButton<WalletKind>>(
        find.byType(SegmentedButton<WalletKind>));
    expect(picker.selected, {WalletKind.zpub});
    expect(picker.segments, hasLength(3));
    expect(find.text('That is not a valid Bitcoin address — check for a typo'),
        findsOneWidget);
    expect(find.textContaining(kRepasteExportHint), findsNothing);
  });

  group('submitting from the first tab', () {
    const zpub =
        'zpub6rFR7y4Q2AijBEqTUquhVz398htDFrtymD9xYYfG1m4wAcvPhXNfE3EfH1r1ADqtfSdVCToUG868RvUUkgDKf31mGDtKsAYz2oz2AGutZYs';
    const a1 = '12ho33tJq5o4uQUnyEemErAgeTfS7YoXDc';
    const a2 = '3J98t1WpEZ73CNmQviecrnyiWrnqRhWNLy';
    const a3 = 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4';
    const xprvAddr = 'bc1qqqqqxprvqqqqqqqqqqqqqqqqqqqqqqqqmyta7j';
    const wif = '5HueCGU8rMjxEXxiPuD5BDku4MkFqeZyd4dZ1jvhTVqvbTLvyTJ';
    const wifC = 'KwdMAjGmerYanjeui5SHS7JkmpZvVipYvB2LJGU1ZxJwYvP98617';
    const invalid = 'That is not a valid Bitcoin address — check for a typo';

    setUp(() {
      RouteGate.debugProbeOverride = (_) async => RouteStatus.available;
    });
    tearDown(() {
      RouteGate.debugProbeOverride = null;
      RouteGate.invalidateCache();
    });

    Future<ProviderContainer> pump(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1100, 2600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final c = ProviderContainer(overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        initialProxyConfigProvider.overrideWithValue(null),
        initialExplorerUrlProvider.overrideWithValue(''),
        initialWalletsProvider.overrideWithValue(const []),
        esploraClientProvider.overrideWithValue(_QuietEsplora()),
        proUnlockedProvider.overrideWith(_Pro.new),
      ]);
      addTearDown(c.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(
          home: Scaffold(body: SingleChildScrollView(child: AddWalletForm())),
        ),
      ));
      await tester.tap(find.text('Add holding'));
      await tester.pumpAndSettle();
      return c;
    }

    Future<void> submit(WidgetTester tester, String text) async {
      await tester.enterText(find.byType(TextField).at(1), text);
      await tester.tap(find.text('Connect Wallet'));
      await tester.pumpAndSettle();
    }

    testWidgets('a zpub typed with a line break goes to the zpub path',
        (tester) async {
      final c = await pump(tester);
      await submit(tester, '${zpub.substring(0, 40)}\n${zpub.substring(40)}');
      expect(find.text(invalid), findsNothing);
      final w = c.read(walletsProvider).single;
      expect(w.kind, WalletKind.zpub);
      expect(await readWalletSecretForScanningById(w.id), zpub);
    });

    testWidgets('three pasted lines become three addresses', (tester) async {
      final c = await pump(tester);
      await submit(tester, '$a1\n$a2\n$a3');
      final w = c.read(walletsProvider).single;
      expect(w.kind, WalletKind.addresses);
      expect(w.descriptorSummary, '3 addresses');
      expect(await readWalletSecretForScanningById(w.id), '$a1\n$a2\n$a3');
    });

    testWidgets('an address that contains xprv is added, not refused',
        (tester) async {
      final c = await pump(tester);
      await submit(tester, xprvAddr);
      expect(find.textContaining('private key'), findsNothing);
      expect(c.read(walletsProvider).single.kind, WalletKind.addresses);
    });

    for (final (name, text) in [
      ('a lone WIF key', wif),
      ('a lone compressed WIF key', wifC),
      ('a WIF key in a list', '$a1\n$wif'),
      ('an xprv token in a list', '$a1\nxprv9s21ZrQH143K'),
    ]) {
      testWidgets('$name is warned about and nothing is stored',
          (tester) async {
        final c = await pump(tester);
        await submit(tester, text);
        expect(find.textContaining('looks like a private key'), findsOneWidget);
        expect(c.read(walletsProvider), isEmpty);
        expect(await const FlutterSecureStorage().readAll(), isEmpty);
      });
    }
  });
}
