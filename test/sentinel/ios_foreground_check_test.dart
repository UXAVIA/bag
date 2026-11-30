/// Sentinel Lite's first check in the foreground (2.1.1, spec D12).
///
/// After Sentinel Lite is turned on, the screen read "Not checked yet" and
/// the widget showed no status until iOS first ran the background task.
/// `WidgetService.sentinelLiteCheckNow` runs the background run's Sentinel
/// part once from the app, over the route the app has up, and writes the
/// widget's status only for a check that happened: an attempt that checked
/// nothing writes nothing to the widget (never "paused"). The provider calls
/// it after the turn-on rescan and on a resume while there has been no check
/// yet.
library;

import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bag/core/constants/app_constants.dart';
import 'package:bag/models/network_route.dart';
import 'package:bag/models/wallet_entry.dart';
import 'package:bag/providers/purchase_provider.dart';
import 'package:bag/providers/sentinel_provider.dart';
import 'package:bag/providers/shared_preferences_provider.dart';
import 'package:bag/providers/wallets_provider.dart';
import 'package:bag/services/embedded_tor_service.dart';
import 'package:bag/services/network/route_gate.dart';
import 'package:bag/services/notification_service.dart';
import 'package:bag/services/sentinel_records.dart';
import 'package:bag/services/sentinel_service.dart';
import 'package:bag/services/tor_service.dart';
import 'package:bag/services/wallet/biometric_storage_service.dart' as bio;
import 'package:bag/services/wallet/esplora_client.dart';
import 'package:bag/services/widget_service.dart';

const _cold = SentinelWatchEntry(walletId: 'w1', walletLabel: 'Cold');

String _addr(int n) => 'bc1qwatched$n';

Map<String, dynamic> _stats(int chain, int mempool) => {
  'chain_stats': {'tx_count': chain, 'funded_txo_sum': 0, 'spent_txo_sum': 0},
  'mempool_stats': {
    'tx_count': mempool,
    'funded_txo_sum': 0,
    'spent_txo_sum': 0,
  },
};

/// Answers the check's Esplora requests on the client's own routed Dio
/// (`EsploraClient.debugInterceptDio`). A request's key is the address (or
/// `<address>/txs/...`); an address in [failing] fails as a refused
/// connection, one with no canned answer fails too.
class _Esplora {
  final keys = <String>[];
  final stats = <String, Map<String, dynamic>>{};
  final failing = <String>{};

  void watch(Interceptors interceptors, NetworkRoute route) {
    interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          final segments = options.uri.pathSegments;
          final i = segments.indexOf('address');
          final key = segments.sublist(i + 1).join('/');
          keys.add(key);
          await Future<void>.delayed(Duration.zero);
          final body = key.contains('/') ? const [] : stats[key];
          if (failing.contains(key) || body == null) {
            handler.reject(
              DioException(
                requestOptions: options,
                type: DioExceptionType.connectionError,
                error: 'refused',
              ),
            );
            return;
          }
          handler.resolve(
            Response(
              requestOptions: options,
              data: jsonDecode(jsonEncode(body)),
              statusCode: 200,
            ),
          );
        },
      ),
    );
  }
}

class _ProUser extends ProUnlockedNotifier {
  @override
  bool build() => true;
}

/// Wallets whose [scanAll] records itself and waits for [gate].
class _GatedWallets extends WalletsNotifier {
  _GatedWallets(this.calls, this.gate);
  final List<String> calls;
  final Completer<void> gate;

  @override
  List<WalletEntry> build() => [WalletEntry(id: 'w1', label: 'Cold')];

  @override
  Future<void> scanAll() async {
    calls.add('scanAll');
    await gate.future;
    calls.add('scanAll done');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late _Esplora esplora;
  final widgetStore = <String, Object?>{};
  final widgetLog = <String>[];
  final probes = <NetworkRoute>[];
  final shown = <String>[];

  List<String> saves() => [
    for (final e in widgetLog)
      if (e.startsWith('save:')) e.substring(5),
  ];
  int redraws() => widgetLog.where((e) => e == 'reload').length;

  setUpAll(() {
    messenger.setMockMethodCallHandler(const MethodChannel('home_widget'), (
      call,
    ) async {
      final args = call.arguments is Map ? call.arguments as Map : const {};
      switch (call.method) {
        case 'setAppGroupId':
          widgetLog.add('group:${args['groupId']}');
          return true;
        case 'saveWidgetData':
          final id = args['id'] as String;
          widgetLog.add('save:$id');
          final data = args['data'];
          if (data == null) {
            widgetStore.remove(id);
          } else {
            widgetStore[id] = data;
          }
          return true;
        case 'getWidgetData':
          widgetLog.add('get:${args['id']}');
          return widgetStore[args['id']];
        case 'updateWidget':
          widgetLog.add('reload');
          return true;
      }
      return null;
    });
  });

  tearDownAll(() {
    messenger.setMockMethodCallHandler(const MethodChannel('home_widget'), null);
  });

  setUp(() {
    esplora = _Esplora();
    widgetStore.clear();
    widgetLog.clear();
    probes.clear();
    shown.clear();
    SentinelService.debugIsAndroid = false;
    TorService.debugIsIOS = true;
    EsploraClient.debugInterceptDio = esplora.watch;
    NotificationService.debugShow = (id, title, body) async {
      shown.add(title);
    };
    // Records each probe; Direct and a proxy answer, Tor reads the embedded
    // client as the real gate does.
    RouteGate.debugProbeOverride = (route) async {
      probes.add(route);
      if (route is TorRoute) return TorService.probe();
      return RouteStatus.available;
    };
  });

  tearDown(() async {
    SentinelService.debugIsAndroid = null;
    TorService.debugIsIOS = null;
    EsploraClient.debugInterceptDio = null;
    NotificationService.debugShow = null;
    RouteGate.debugProbeOverride = null;
    RouteGate.invalidateCache();
    WidgetService.debugSentinelLiteCheckNow = null;
    await EmbeddedTorService.stop();
    EmbeddedTorService.debugReset();
  });

  /// Prefs and keychain for one check: onboarded, Direct unless [prefs] says
  /// otherwise, Sentinel Lite on and Pro unless told not to, [watch] as the
  /// watch map.
  void seed({
    Map<String, Object> prefs = const {},
    Map<String, SentinelWatchEntry> watch = const {},
    bool sentinel = true,
    bool pro = true,
  }) {
    SharedPreferences.setMockInitialValues({
      AppConstants.keyOnboardingComplete: true,
      if (sentinel) AppConstants.keySentinelEnabled: true,
      if (pro) AppConstants.keyProUnlocked: true,
      ...prefs,
    });
    FlutterSecureStorage.setMockInitialValues({
      if (watch.isNotEmpty)
        AppConstants.keySentinelWatchMap: jsonEncode(
          watch.map((k, v) => MapEntry(k, v.toJson())),
        ),
    });
  }

  Future<String?> lastScan() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return prefs.getString(AppConstants.keySentinelLastScan);
  }

  group('WidgetService.sentinelLiteCheckNow', () {
    test('Sentinel Lite on, Pro, Direct, one watched address answering: '
        'true, last check stamped, the widget status written, one redraw',
        () async {
      seed(watch: {_addr(0): _cold});
      esplora.stats[_addr(0)] = _stats(0, 0);

      final before = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      expect(await WidgetService.sentinelLiteCheckNow(), isTrue);

      expect(esplora.keys, [_addr(0)]);
      expect(await lastScan(), isNotNull);
      expect(
        await bio.readSecureValue(AppConstants.keySentinelIosActivity),
        isNotNull,
      );
      expect(widgetStore[AppConstants.keyWidgetSentinelOk], isTrue);
      expect(
        widgetStore[AppConstants.keyWidgetSentinelCheckedAt] as int,
        greaterThanOrEqualTo(before),
      );
      expect(redraws(), 1);
      expect(probes, [const DirectRoute()]);
    });

    for (final (name, sentinel, pro, prefs) in [
      ('no Pro bool', true, false, <String, Object>{}),
      ('Sentinel Lite off', false, true, <String, Object>{}),
      (
        'unreadable proxy settings (MisconfiguredProxyRoute)',
        true,
        true,
        <String, Object>{AppConstants.keyUseProxy: true},
      ),
    ]) {
      test('$name: false, no probe, no request, no widget key written',
          () async {
        seed(
          sentinel: sentinel,
          pro: pro,
          prefs: prefs,
          watch: {_addr(0): _cold},
        );
        esplora.stats[_addr(0)] = _stats(0, 0);

        expect(await WidgetService.sentinelLiteCheckNow(), isFalse);

        expect(probes, isEmpty);
        expect(esplora.keys, isEmpty);
        expect(saves(), isEmpty);
        expect(redraws(), 0);
        expect(await lastScan(), isNull);
      });
    }

    test('Android: false, no probe, no request', () async {
      SentinelService.debugIsAndroid = true;
      seed(watch: {_addr(0): _cold});
      esplora.stats[_addr(0)] = _stats(0, 0);

      expect(await WidgetService.sentinelLiteCheckNow(), isFalse);

      expect(probes, isEmpty);
      expect(esplora.keys, isEmpty);
      expect(saves(), isEmpty);
    });

    test('Tor not ready: false, no request, nothing written to the widget, '
        'a stored status left as it was', () async {
      seed(
        prefs: {AppConstants.keyUseTor: true},
        watch: {_addr(0): _cold},
      );
      esplora.stats[_addr(0)] = _stats(0, 0);
      widgetStore[AppConstants.keyWidgetSentinelOk] = true;
      expect(EmbeddedTorService.state, isNot(EmbeddedTorState.ready));

      expect(await WidgetService.sentinelLiteCheckNow(), isFalse);

      expect(probes, [const TorRoute()]);
      expect(esplora.keys, isEmpty);
      expect(saves(), isEmpty);
      expect(redraws(), 0);
      expect(widgetStore[AppConstants.keyWidgetSentinelOk], isTrue);
      expect(await lastScan(), isNull);
    });

    for (final stored in [null, true]) {
      test('the explorer fails for every address: false, the widget status '
          'not written paused (stored: $stored)', () async {
        seed(watch: {_addr(0): _cold, _addr(1): _cold});
        esplora.failing.addAll([_addr(0), _addr(1)]);
        if (stored != null) {
          widgetStore[AppConstants.keyWidgetSentinelOk] = stored;
        }

        expect(await WidgetService.sentinelLiteCheckNow(), isFalse);

        expect(esplora.keys, isNotEmpty);
        expect(saves(), isEmpty);
        expect(redraws(), 0);
        expect(widgetStore[AppConstants.keyWidgetSentinelOk], stored);
        expect(await lastScan(), isNull);
        expect(shown, isEmpty);
      });
    }

    test('two overlapping calls are one run: each address requested once',
        () async {
      seed(watch: {_addr(0): _cold, _addr(1): _cold});
      esplora.stats[_addr(0)] = _stats(0, 0);
      esplora.stats[_addr(1)] = _stats(0, 0);

      final first = WidgetService.sentinelLiteCheckNow();
      final second = WidgetService.sentinelLiteCheckNow();

      expect(await Future.wait([first, second]), [true, true]);
      expect(esplora.keys..sort(), [_addr(0), _addr(1)]);
      expect(redraws(), 1);
      expect(probes, hasLength(1));

      // Once it is done, a new call runs again.
      expect(await WidgetService.sentinelLiteCheckNow(), isTrue);
      expect(esplora.keys, hasLength(4));
    });
  });

  group('SentinelNotifier triggers', () {
    late List<String> calls;
    late Completer<void> gate;
    // What the seam answers; a true answer stamps the last check, as a real
    // check does.
    late bool answer;

    setUp(() {
      calls = [];
      gate = Completer<void>();
      answer = true;
      SentinelService.debugServiceCall = (c) => calls.add('service.$c');
      NotificationService.debugRequestPermission = () async => true;
      WidgetService.debugIosBackgroundFollows = () async {};
      WidgetService.debugSentinelLiteCheckNow = () async {
        calls.add('check');
        if (answer) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(
            AppConstants.keySentinelLastScan,
            '2026-11-30T10:00:00.000',
          );
        }
        return answer;
      };
    });

    tearDown(() {
      SentinelService.debugServiceCall = null;
      NotificationService.debugRequestPermission = null;
      WidgetService.debugIosBackgroundFollows = null;
    });

    Future<ProviderContainer> container({
      Map<String, Object> prefs = const {},
    }) async {
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({
        AppConstants.keyProUnlocked: true,
        ...prefs,
      });
      final p = await SharedPreferences.getInstance();
      final c = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(p),
          proUnlockedProvider.overrideWith(_ProUser.new),
          walletsProvider.overrideWith(() => _GatedWallets(calls, gate)),
        ],
      );
      addTearDown(c.dispose);
      return c;
    }

    test('enable() on iOS checks once, after the rescan completes, then '
        'shows the check time', () async {
      final c = await container();

      await c.read(sentinelProvider.notifier).enable();
      await pumpEventQueue();

      expect(calls, ['scanAll'], reason: 'no check before the rescan ends');
      expect((c.read(sentinelProvider) as SentinelEnabled).lastScanAt, isNull);

      gate.complete();
      await pumpEventQueue();

      expect(calls, ['scanAll', 'scanAll done', 'check']);
      final state = c.read(sentinelProvider) as SentinelEnabled;
      expect(state.lastScanAt, DateTime.parse('2026-11-30T10:00:00.000'));
    });

    test('enable() on iOS: a check that answers false leaves the state as it '
        'is and is not retried', () async {
      answer = false;
      final c = await container();

      await c.read(sentinelProvider.notifier).enable();
      gate.complete();
      await pumpEventQueue();

      expect(calls.where((x) => x == 'check'), hasLength(1));
      expect((c.read(sentinelProvider) as SentinelEnabled).lastScanAt, isNull);
    });

    test('syncFromPrefs() on iOS with no last check checks once and shows '
        'the time; it does not loop', () async {
      final c = await container(
        prefs: {AppConstants.keySentinelEnabled: true},
      );

      await c.read(sentinelProvider.notifier).syncFromPrefs();
      await pumpEventQueue();

      expect(calls, ['check']);
      final state = c.read(sentinelProvider) as SentinelEnabled;
      expect(state.lastScanAt, DateTime.parse('2026-11-30T10:00:00.000'));
    });

    test('syncFromPrefs() on iOS: a false answer does not re-trigger until '
        'the next resume', () async {
      answer = false;
      final c = await container(
        prefs: {AppConstants.keySentinelEnabled: true},
      );

      await c.read(sentinelProvider.notifier).syncFromPrefs();
      await pumpEventQueue();
      expect(calls, ['check']);

      await c.read(sentinelProvider.notifier).syncFromPrefs();
      await pumpEventQueue();
      expect(calls, ['check', 'check']);
    });

    test('syncFromPrefs() on iOS with a last check present starts nothing',
        () async {
      final c = await container(
        prefs: {
          AppConstants.keySentinelEnabled: true,
          AppConstants.keySentinelLastScan: '2026-11-29T10:00:00.000',
        },
      );

      await c.read(sentinelProvider.notifier).syncFromPrefs();
      await pumpEventQueue();

      expect(calls, isEmpty);
    });

    test('syncFromPrefs() with Sentinel Lite off starts nothing', () async {
      final c = await container();

      await c.read(sentinelProvider.notifier).syncFromPrefs();
      await pumpEventQueue();

      expect(calls, isEmpty);
    });

    test('on Android neither enable() nor syncFromPrefs() checks', () async {
      SentinelService.debugIsAndroid = true;
      final c = await container();

      await c.read(sentinelProvider.notifier).enable();
      gate.complete();
      await c.read(sentinelProvider.notifier).syncFromPrefs();
      await pumpEventQueue();

      expect(calls, ['service.start']);
    });
  });
}
