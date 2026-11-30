/// A descriptor typed in the zpub tab moves the form to the Descriptor tab and
/// a refusal there tells the user to paste a multi-line export again.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bag/models/wallet_entry.dart';
import 'package:bag/providers/purchase_provider.dart';
import 'package:bag/providers/shared_preferences_provider.dart';
import 'package:bag/widgets/wallet_section.dart';

class _Pro extends ProUnlockedNotifier {
  @override
  bool build() => true;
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
}
