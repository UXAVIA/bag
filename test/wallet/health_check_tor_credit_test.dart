/// Issue #15: the health check credits Tor provided by another app. When
/// the route isn't Bag's built-in Tor, a run that reaches its analysis asks
/// bitbag.app once, through the user's own route, whether the request
/// arrived over Tor (`GET /api/tor` → `{"tor": true|false}`). Only a clear
/// `true` earns the 10 Tor points, marked `torExternal`; anything else is
/// "unknown" and earns nothing. Built-in Tor is credited as before, with no
/// request, and a misconfigured proxy never asks.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bag/core/constants/app_constants.dart';
import 'package:bag/models/chain_analysis.dart';
import 'package:bag/models/network_route.dart';
import 'package:bag/models/wallet_entry.dart';
import 'package:bag/providers/esplora_client_provider.dart';
import 'package:bag/providers/health_check_provider.dart';
import 'package:bag/providers/network_settings_provider.dart';
import 'package:bag/providers/purchase_provider.dart';
import 'package:bag/providers/shared_preferences_provider.dart';
import 'package:bag/providers/wallets_provider.dart';
import 'package:bag/services/network/route_gate.dart';
import 'package:bag/services/network/tor_exit_probe.dart';
import 'package:bag/services/wallet/chain_analysis_engine.dart';
import 'package:bag/services/wallet/esplora_client.dart';
import 'package:bag/widgets/privacy_score_sheet.dart';

// BIP84 test vector account key (m/84'/0'/0').
const _zpub =
    'zpub6rFR7y4Q2AijBEqTUquhVz398htDFrtymD9xYYfG1m4wAcvPhXNfE3EfH1r1ADqtfSdVCToUG868RvUUkgDKf31mGDtKsAYz2oz2AGutZYs';

/// An explorer where no address was ever used.
final class _EmptyEsplora extends EsploraClient {
  _EmptyEsplora()
    : super(
        baseUrl: AppConstants.explorerBlockstream,
        route: const DirectRoute(),
      );

  @override
  Future<AddressStats> fetchAddress(String address) async =>
      const AddressStats(hasTransactions: false, balanceSats: 0);

  @override
  Future<List<RawUtxo>> fetchUtxos(String address) async => const [];
}

class _ProUser extends ProUnlockedNotifier {
  @override
  bool build() => true;
}

const _socks = ProxyConfig(type: ProxyType.socks5, host: '10.0.0.5', port: 1080);
const _http = ProxyConfig(type: ProxyType.http, host: 'p.lan', port: 3128);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    RouteGate.debugProbeOverride = (_) async => RouteStatus.available;
  });

  tearDown(() {
    RouteGate.debugProbeOverride = null;
    RouteGate.invalidateCache();
    debugInterceptTorExitProbeDio = null;
  });

  final fresh = WalletEntry(
    id: 'w',
    label: 'Cold',
    lastSats: 1000,
    lastScanAt: DateTime.now(),
    lastExternalIndex: 1,
    lastChangeIndex: 1,
  );

  late List<NetworkRoute> asked;

  Future<ProviderContainer> container({
    Map<String, Object> prefs = const {},
    ProxyConfig? proxy,
    required Future<bool> Function(NetworkRoute route) probe,
  }) async {
    FlutterSecureStorage.setMockInitialValues({'wallet_zpub_w': _zpub});
    SharedPreferences.setMockInitialValues(prefs);
    final p = await SharedPreferences.getInstance();
    asked = [];
    final c = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(p),
        initialProxyConfigProvider.overrideWithValue(proxy),
        initialExplorerUrlProvider.overrideWithValue(''),
        initialWalletsProvider.overrideWithValue([fresh]),
        esploraClientProvider.overrideWithValue(_EmptyEsplora()),
        proUnlockedProvider.overrideWith(_ProUser.new),
        torExitProbeProvider.overrideWithValue((route) {
          asked.add(route);
          return probe(route);
        }),
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  Future<PrivacyScore> runToScore(ProviderContainer c) async {
    await c.read(portfolioHealthCheckProvider.notifier).run();
    final state = c.read(portfolioHealthCheckProvider);
    expect(state, isA<HealthCheckDone>());
    return (state as HealthCheckDone).result.score;
  }

  group('the run', () {
    test('Direct, the probe says Tor: credited, marked external', () async {
      final c = await container(probe: (_) async => true);
      final score = await runToScore(c);
      expect(asked, [const DirectRoute()]);
      expect(score.torEnabled, isTrue);
      expect(score.torExternal, isTrue);
      expect(score.infraPoints, 10);
    });

    test('Direct, the probe says no (or unknown): no credit, and the total '
        'is exactly 10 lower', () async {
      final yes = await runToScore(await container(probe: (_) async => true));
      final no = await runToScore(await container(probe: (_) async => false));
      expect(asked, [const DirectRoute()]);
      expect(no.torEnabled, isFalse);
      expect(no.torExternal, isFalse);
      expect(no.infraPoints, 0);
      expect(yes.score - no.score, 10);
    });

    test('built-in Tor: credited as before, no request, not external',
        () async {
      final c = await container(
        prefs: {AppConstants.keyUseTor: true},
        probe: (_) async => true,
      );
      final score = await runToScore(c);
      expect(asked, isEmpty);
      expect(score.torEnabled, isTrue);
      expect(score.torExternal, isFalse);
      expect(score.infraPoints, 10);
    });

    for (final (name, proxy) in [('SOCKS5', _socks), ('HTTP', _http)]) {
      test('a $name proxy: asked through that proxy\'s route, and the '
          'credit follows the answer', () async {
        for (final answer in [true, false]) {
          final c = await container(
            prefs: {AppConstants.keyUseProxy: true},
            proxy: proxy,
            probe: (_) async => answer,
          );
          final score = await runToScore(c);
          expect(asked, [ProxyRoute(proxy)]);
          expect(score.torEnabled, answer);
          expect(score.torExternal, answer);
        }
      });
    }

    test('a misconfigured proxy never asks', () async {
      final c = await container(
        prefs: {AppConstants.keyUseProxy: true},
        probe: (_) async => true,
      );
      await c.read(portfolioHealthCheckProvider.notifier).run();
      expect(asked, isEmpty);
      final state = c.read(portfolioHealthCheckProvider);
      if (state is HealthCheckDone) {
        expect(state.result.score.torEnabled, isFalse);
      }
    });

    test('a route change during the probe drops the run', () async {
      late ProviderContainer c;
      c = await container(probe: (_) async {
        await c.read(networkSettingsProvider.notifier).setUseTor(true);
        return true;
      });
      await c.read(portfolioHealthCheckProvider.notifier).run();
      expect(asked, [const DirectRoute()]);
      final state = c.read(portfolioHealthCheckProvider);
      expect(state, isA<HealthCheckError>());
      expect((state as HealthCheckError).message, routeChangedMessage);
    });
  });

  group('probeTorExit (the default probe)', () {
    late List<RequestOptions> requests;

    /// Answers every request with [answer] (a status and body), or fails it.
    void answer(Object? Function(RequestOptions o) respond) {
      requests = [];
      debugInterceptTorExitProbeDio = (interceptors, route) {
        interceptors.add(InterceptorsWrapper(onRequest: (o, h) async {
          requests.add(o);
          final r = respond(o);
          if (r is Future) {
            await r;
            return;
          }
          if (r is (int, Object?)) {
            if (r.$1 == 200) {
              h.resolve(Response(requestOptions: o, data: r.$2, statusCode: 200));
            } else {
              h.reject(DioException.badResponse(
                statusCode: r.$1,
                requestOptions: o,
                response: Response(requestOptions: o, statusCode: r.$1),
              ));
            }
          } else {
            h.reject(DioException(
              requestOptions: o,
              type: DioExceptionType.connectionError,
            ));
          }
        }));
      };
    }

    test('one GET of bitbag.app/api/tor, nothing else in it', () async {
      answer((_) => (200, {'tor': true}));
      expect(await probeTorExit(const DirectRoute()), isTrue);
      final r = requests.single;
      expect(r.method, 'GET');
      expect(r.uri.toString(), '${AppConstants.bitbagApiBase}/tor');
      expect(r.uri.query, isEmpty);
      expect(r.data, isNull);
    });

    test('a JSON body that arrived as text is read too', () async {
      answer((_) => (200, jsonEncode({'tor': true})));
      expect(await probeTorExit(const DirectRoute()), isTrue);
    });

    for (final (name, reply) in <(String, Object?)>[
      ('false', (200, {'tor': false})),
      ('a missing field', (200, <String, Object>{})),
      ('a non-bool field', (200, {'tor': 'true'})),
      ('unreadable JSON', (200, 'not json')),
      ('a non-200', (503, {'tor': true})),
      ('a network error', null),
    ]) {
      test('$name: no credit', () async {
        answer((_) => reply);
        expect(await probeTorExit(const DirectRoute()), isFalse);
      });
    }

    test('a probe that never answers: no credit after the timeout', () async {
      answer((_) => Completer<void>().future);
      final start = DateTime.now();
      expect(
        await probeTorExit(
          const DirectRoute(),
          timeout: const Duration(milliseconds: 200),
        ),
        isFalse,
      );
      expect(DateTime.now().difference(start), lessThan(const Duration(seconds: 5)));
    });

    test('the timeout is 8 s by default', () {
      expect(torExitProbeTimeout, const Duration(seconds: 8));
    });

    test('goes out on the route it is given (the routed client)', () async {
      final routes = <NetworkRoute>[];
      debugInterceptTorExitProbeDio = (interceptors, route) {
        routes.add(route);
        interceptors.add(InterceptorsWrapper(
          onRequest: (o, h) =>
              h.resolve(Response(requestOptions: o, data: {'tor': true}, statusCode: 200)),
        ));
      };
      expect(await probeTorExit(const ProxyRoute(_socks)), isTrue);
      expect(routes, [const ProxyRoute(_socks)]);
    });

    test('built-in Tor and a misconfigured proxy are never asked', () async {
      answer((_) => (200, {'tor': true}));
      expect(await probeTorExit(const TorRoute()), isFalse);
      expect(await probeTorExit(const MisconfiguredProxyRoute()), isFalse);
      expect(requests, isEmpty);
    });

    test('source: the client is buildRoutedJsonDio(route), never a plain '
        'Dio, and nothing about the answer is logged', () {
      final src = File('lib/services/network/tor_exit_probe.dart')
          .readAsStringSync();
      expect(src, contains('buildRoutedJsonDio(route)'));
      expect(RegExp(r'(?<![A-Za-z])Dio\(').hasMatch(src), isFalse);
      expect(src, isNot(contains('debugPrint')));
      expect(src, isNot(contains('print(')));
    });
  });

  group('the model', () {
    ChainAnalysisResult result({required bool tor, required bool external}) =>
        analyse(
          walletCount: 1,
          utxosByAddress: const {},
          txMap: const {},
          torEnabled: tor,
          torExternal: external,
          customExplorerEnabled: false,
        );

    test('JSON round-trip keeps torExternal', () {
      final r = result(tor: true, external: true);
      final back = ChainAnalysisResult.fromJsonString(r.toJsonString());
      expect(back.score.torExternal, isTrue);
      expect(back.score.torEnabled, isTrue);
    });

    test('a result cached before 2.2.1 (no torExternal key) loads, as '
        'not external', () {
      final json = result(tor: true, external: false).toJson();
      (json['score'] as Map<String, dynamic>).remove('torExternal');
      final back = ChainAnalysisResult.fromJson(
        jsonDecode(jsonEncode(json)) as Map<String, dynamic>,
      );
      expect(back.score.torExternal, isFalse);
      expect(back.score.torEnabled, isTrue);
    });
  });

  group('the sheet', () {
    Future<void> open(WidgetTester tester, ChainAnalysisResult r) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showPrivacyScoreSheet(context, r),
              child: const Text('open'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    ChainAnalysisResult result({
      required bool tor,
      bool external = false,
      bool node = false,
    }) =>
        analyse(
          walletCount: 1,
          utxosByAddress: const {},
          txMap: const {},
          torEnabled: tor,
          torExternal: external,
          customExplorerEnabled: node,
        );

    const hint =
        'Bag saw its traffic arrive through Tor. It isn\'t enforcing it — '
        'built-in Tor does.';

    testWidgets('built-in Tor: today\'s text, no hint', (tester) async {
      await open(tester, result(tor: true));
      expect(find.text('Tor enabled, no custom node'), findsOneWidget);
      expect(find.text(hint), findsNothing);
    });

    testWidgets('external Tor, no node', (tester) async {
      await open(tester, result(tor: true, external: true));
      expect(find.text('Tor through another app, no custom node'),
          findsOneWidget);
      expect(find.text(hint), findsOneWidget);
    });

    testWidgets('external Tor and a node', (tester) async {
      await open(tester, result(tor: true, external: true, node: true));
      expect(find.text('Tor through another app + personal node'),
          findsOneWidget);
      expect(find.text(hint), findsOneWidget);
    });
  });
}
