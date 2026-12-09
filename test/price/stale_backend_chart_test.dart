/// A frozen bitbag.app chart (see `isBackendChartStale`) is a backend miss
/// on the home chart's paths: `fetchChartData` and the bulk `fetchAllCharts`
/// fall through to the direct sources (Kraken, then CoinGecko) and cache what
/// they return;
/// a frozen answer is never cached, so it never replaces a newer chart; and
/// a frozen chart already in the cache is refreshed, not served as fresh.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';

import 'package:bag/core/constants/app_constants.dart';
import 'package:bag/models/network_route.dart';
import 'package:bag/services/network/route_gate.dart';
import 'package:bag/services/price_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory hiveDir;
  late List<Uri> seen;
  // Answers a request with a JSON body; null fails it as a network error.
  late Object? Function(Uri uri) respond;

  setUp(() async {
    hiveDir = await Directory.systemTemp.createTemp('stale_chart');
    Hive.init(hiveDir.path);
    await Hive.openBox<String>(AppConstants.priceBox);
    seen = [];
    respond = (_) => null;
    PriceService.debugInterceptDio = (interceptors) {
      interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
        seen.add(options.uri);
        final body = respond(options.uri);
        if (body == null) {
          handler.reject(DioException(
            requestOptions: options,
            type: DioExceptionType.connectionError,
          ));
        } else {
          handler.resolve(Response<Object?>(
            requestOptions: options,
            data: body,
            statusCode: 200,
          ));
        }
      }));
    };
  });

  tearDown(() async {
    PriceService.debugInterceptDio = null;
    await Hive.close();
    await hiveDir.delete(recursive: true);
  });

  Box<String> box() => Hive.box<String>(AppConstants.priceBox);
  String key(String currency, int days) =>
      '${AppConstants.chartKeyPrefix}${currency}_$days';

  /// Points 5 min apart ending at [last], each `[ms, price]`.
  List<List<num>> points(DateTime last, double price, [int count = 12]) => [
    for (var i = count - 1; i >= 0; i--)
      [
        last.subtract(Duration(minutes: 5 * i)).millisecondsSinceEpoch,
        price,
      ],
  ];

  final frozenAt = DateTime.now().subtract(const Duration(days: 6));
  List<List<num>> frozen() => points(frozenAt, 70000);
  List<List<num>> fresh(double price) => points(DateTime.now(), price);

  bool isBitbag(Uri uri, String path) =>
      uri.host == 'bitbag.app' && uri.path == '/api$path';
  bool isCoinGeckoChart(Uri uri) =>
      uri.host == 'api.coingecko.com' &&
      uri.path == '/api/v3/coins/bitcoin/market_chart';

  bool isKraken(Uri uri) =>
      uri.host == 'api.kraken.com' && uri.path == '/0/public/OHLC';

  /// Kraken's OHLC answer for [pair]: [count] candles [step] apart, the last
  /// the one running now (aligned to [step], as Kraken aligns every pair),
  /// each closing at [close].
  Map<String, Object> ohlc(
    String pair,
    double close, {
    Duration step = const Duration(minutes: 5),
    int count = 12,
  }) {
    final ms = DateTime.now().millisecondsSinceEpoch;
    final now = DateTime.fromMillisecondsSinceEpoch(
      ms - ms % step.inMilliseconds,
    );
    return {
      'error': <Object>[],
      'result': {
        pair: [
          for (var i = count - 1; i >= 0; i--)
            [
              now.subtract(step * i).millisecondsSinceEpoch ~/ 1000,
              '0', '0', '0', '$close', '0', '0', 1,
            ],
        ],
        'last': 0,
      },
    };
  }

  List<double> cachedPrices(String currency, int days) {
    final json = jsonDecode(box().get(key(currency, days))!) as Map;
    return [for (final p in json['d'] as List) (p[1] as num).toDouble()];
  }

  group('fetchChartData', () {
    test('a frozen backend chart with Kraken down falls through to '
        'CoinGecko, whose chart is returned and cached', () async {
      respond = (uri) {
        if (isBitbag(uri, '/chart')) return {'ts': 1, 'd': frozen()};
        if (isCoinGeckoChart(uri)) return {'prices': fresh(91000)};
        return null;
      };

      final chart = await PriceService(route: const DirectRoute())
          .fetchChartData('gbp', 1);

      expect(seen.where((u) => isBitbag(u, '/chart')), hasLength(1));
      final gecko = seen.singleWhere(isCoinGeckoChart);
      expect(gecko.queryParameters['vs_currency'], 'gbp');
      expect(gecko.queryParameters['days'], '1');
      expect(chart.map((p) => p.$2).toSet(), {91000.0});
      expect(cachedPrices('gbp', 1).toSet(), {91000.0});
    });

    test('a healthy backend chart is used as before, with no CoinGecko '
        'request', () async {
      respond = (uri) =>
          isBitbag(uri, '/chart') ? {'ts': 1, 'd': fresh(92000)} : null;

      final chart = await PriceService(route: const DirectRoute())
          .fetchChartData('usd', 7);

      expect(seen.where(isCoinGeckoChart), isEmpty);
      expect(seen.where(isKraken), isEmpty);
      expect(chart.map((p) => p.$2).toSet(), {92000.0});
      expect(cachedPrices('usd', 7).toSet(), {92000.0});
    });

    test('frozen backend and CoinGecko down, nothing cached: fails as a '
        'backend miss does, and caches nothing', () async {
      respond = (uri) =>
          isBitbag(uri, '/chart') ? {'ts': 1, 'd': frozen()} : null;

      await expectLater(
        PriceService(route: const DirectRoute()).fetchChartData('usd', 1),
        throwsA(anything),
      );
      expect(box().get(key('usd', 1)), isNull);
    });

    test('a frozen chart already cached (written moments ago) is refreshed, '
        'not served as fresh', () async {
      await box().put(
        key('gbp', 1),
        jsonEncode({'ts': DateTime.now().millisecondsSinceEpoch, 'd': frozen()}),
      );
      respond = (uri) {
        if (isBitbag(uri, '/chart')) return {'ts': 1, 'd': frozen()};
        if (isCoinGeckoChart(uri)) return {'prices': fresh(93000)};
        return null;
      };
      final refreshed = Completer<void>();

      final first = await PriceService(route: const DirectRoute())
          .fetchChartData('gbp', 1, onRefreshed: refreshed.complete);

      // The cached chart is shown at once, and refreshed behind it.
      expect(first.map((p) => p.$2).toSet(), {70000.0});
      await refreshed.future.timeout(const Duration(seconds: 5));
      expect(seen.where(isCoinGeckoChart), hasLength(1));
      expect(cachedPrices('gbp', 1).toSet(), {93000.0});
    });

    test('a background refresh that brought nothing new does not report '
        'back, so a caller re-reading on onRefreshed cannot loop', () async {
      final cached = jsonEncode({
        'ts': DateTime.now().millisecondsSinceEpoch,
        'd': frozen(),
      });
      await box().put(key('gbp', 1), cached);
      respond = (uri) =>
          isBitbag(uri, '/chart') ? {'ts': 1, 'd': frozen()} : null;
      var reported = 0;

      await PriceService(route: const DirectRoute())
          .fetchChartData('gbp', 1, onRefreshed: () => reported++);
      for (var i = 0; i < 50 && !seen.any(isCoinGeckoChart); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(seen.where(isCoinGeckoChart), hasLength(1));
      expect(reported, 0);
      expect(box().get(key('gbp', 1)), cached);
    });
  });

  group('Kraken before CoinGecko for 1D/7D/30D', () {
    for (final (days, interval) in [(1, 5), (7, 60), (30, 240)]) {
      test('${days}D, backend frozen: Kraken (interval $interval) answers, '
          'CoinGecko is never called', () async {
        respond = (uri) {
          if (isBitbag(uri, '/chart')) return {'ts': 1, 'd': frozen()};
          if (isKraken(uri)) {
            return ohlc(uri.queryParameters['pair']!, 91500,
                step: Duration(minutes: interval));
          }
          if (isCoinGeckoChart(uri)) return {'prices': fresh(1)};
          return null;
        };
        final before = DateTime.now();

        final chart = await PriceService(route: const DirectRoute())
            .fetchChartData('gbp', days);

        expect(seen.where(isCoinGeckoChart), isEmpty);
        final kraken = seen.singleWhere(isKraken);
        expect(kraken.queryParameters['pair'], 'XXBTZGBP');
        expect(kraken.queryParameters['interval'], '$interval');
        final since = int.parse(kraken.queryParameters['since']!);
        final expected =
            before.subtract(Duration(days: days)).millisecondsSinceEpoch ~/
                1000;
        expect((since - expected).abs(), lessThan(5));
        expect(chart, hasLength(12));
        expect(chart.map((p) => p.$2).toSet(), {91500.0});
        expect(cachedPrices('gbp', days).toSet(), {91500.0});
      });
    }

    test('no backend answer at all: Kraken too', () async {
      respond = (uri) =>
          isKraken(uri) ? ohlc(uri.queryParameters['pair']!, 91600) : null;

      final chart = await PriceService(route: const DirectRoute())
          .fetchChartData('usd', 1);

      expect(seen.where((u) => isBitbag(u, '/chart')), hasLength(1));
      expect(seen.where(isCoinGeckoChart), isEmpty);
      expect(chart.map((p) => p.$2).toSet(), {91600.0});
    });

    test('trimmed to the timeframe\'s window', () async {
      // 30 hourly candles: the 6 older than 24 h are dropped from a 1D chart.
      respond = (uri) => isKraken(uri)
          ? ohlc(uri.queryParameters['pair']!, 91700,
              step: const Duration(hours: 1), count: 30)
          : null;
      final cutoff = DateTime.now().subtract(const Duration(days: 1));

      final chart = await PriceService(route: const DirectRoute())
          .fetchChartData('usd', 1);

      expect(chart, hasLength(24));
      expect(chart.every((p) => !p.$1.isBefore(cutoff)), isTrue);
      expect(chart.first.$1.isBefore(chart.last.$1), isTrue);
    });

    test('gold: BTC/USD divided by PAXG/USD, candle by candle', () async {
      respond = (uri) {
        if (!isKraken(uri)) return null;
        final pair = uri.queryParameters['pair']!;
        return ohlc(pair, pair == krakenGoldPair ? 2500 : 50000);
      };

      final chart = await PriceService(route: const DirectRoute())
          .fetchChartData('xau', 7);

      expect(
        [for (final u in seen.where(isKraken)) u.queryParameters['pair']],
        ['XXBTZUSD', krakenGoldPair],
      );
      expect(seen.where(isCoinGeckoChart), isEmpty);
      expect(chart.map((p) => p.$2).toSet(), {20.0});
    });

    test('a currency without a Kraken pair goes straight to CoinGecko',
        () async {
      respond = (uri) =>
          isCoinGeckoChart(uri) ? {'prices': fresh(400000)} : null;

      final chart = await PriceService(route: const DirectRoute())
          .fetchChartData('pln', 7);

      expect(seen.where(isKraken), isEmpty);
      expect(seen.where((u) => isBitbag(u, '/chart')), isEmpty);
      expect(chart.map((p) => p.$2).toSet(), {400000.0});
    });

    test('Kraken with fewer than two candles is a miss: CoinGecko', () async {
      respond = (uri) {
        if (isKraken(uri)) {
          return ohlc(uri.queryParameters['pair']!, 1, count: 1);
        }
        if (isCoinGeckoChart(uri)) return {'prices': fresh(91800)};
        return null;
      };

      final chart = await PriceService(route: const DirectRoute())
          .fetchChartData('usd', 1);

      expect(seen.where(isCoinGeckoChart), hasLength(1));
      expect(chart.map((p) => p.$2).toSet(), {91800.0});
    });

    test('1Y is unchanged: CoinGecko, no Kraken', () async {
      respond = (uri) =>
          isCoinGeckoChart(uri) ? {'prices': fresh(91900)} : null;

      await PriceService(route: const DirectRoute()).fetchChartData('usd', 365);

      expect(seen.where(isKraken), isEmpty);
      expect(seen.where(isCoinGeckoChart), hasLength(1));
    });

    test('pull to refresh: a frozen bulk timeframe is filled from Kraken',
        () async {
      respond = (uri) {
        if (isBitbag(uri, '/charts')) {
          return {
            '1': {'ts': 1, 'd': fresh(94000)},
            '7': {'ts': 1, 'd': frozen()},
            '30': {'ts': 1, 'd': fresh(95000)},
          };
        }
        if (isBitbag(uri, '/chart')) return {'ts': 1, 'd': frozen()};
        if (isKraken(uri)) {
          return ohlc(uri.queryParameters['pair']!, 96500,
              step: const Duration(hours: 1));
        }
        return null;
      };

      await PriceService(route: const DirectRoute()).fetchAllCharts('usd');

      expect(cachedPrices('usd', 7).toSet(), {96500.0});
      expect(
        [for (final u in seen.where(isKraken)) u.queryParameters['interval']],
        ['60'],
      );
      expect(seen.where(isCoinGeckoChart), isEmpty);
    });
  });

  group('chart review follow-ups', () {
    test('a refresh that writes out-of-date data does not report back, so '
        'the caller does not refresh again', () async {
      await box().put(
        key('gbp', 1),
        jsonEncode({'ts': DateTime.now().millisecondsSinceEpoch, 'd': frozen()}),
      );
      // Backend frozen, Kraken down, CoinGecko answers with old data too.
      respond = (uri) {
        if (isBitbag(uri, '/chart')) return {'ts': 1, 'd': frozen()};
        if (isCoinGeckoChart(uri)) {
          return {'prices': points(frozenAt.add(const Duration(hours: 1)), 1)};
        }
        return null;
      };
      var reported = 0;

      await PriceService(route: const DirectRoute())
          .fetchChartData('gbp', 1, onRefreshed: () => reported++);
      for (var i = 0; i < 100 && !seen.any(isCoinGeckoChart); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(seen.where(isCoinGeckoChart), hasLength(1));
      expect(cachedPrices('gbp', 1).toSet(), {1.0}, reason: 'it was written');
      expect(reported, 0);
    });

    test('the gap-fill asks Kraken, not bitbag.app again, for a timeframe '
        'the bulk answer judged stale, and spaces its Kraken calls by '
        '1.1 s', () async {
      final krakenAt = <DateTime>[];
      respond = (uri) {
        if (isBitbag(uri, '/charts')) {
          return {
            '1': {'ts': 1, 'd': frozen()},
            '7': {'ts': 1, 'd': frozen()},
            '30': {'ts': 1, 'd': fresh(95000)},
          };
        }
        if (isBitbag(uri, '/chart')) return {'ts': 1, 'd': frozen()};
        if (isKraken(uri)) {
          krakenAt.add(DateTime.now());
          return ohlc(uri.queryParameters['pair']!, 96500,
              step: Duration(
                  minutes: int.parse(uri.queryParameters['interval']!)));
        }
        return null;
      };

      await PriceService(route: const DirectRoute()).fetchAllCharts('usd');

      expect(seen.where((u) => isBitbag(u, '/chart')), isEmpty);
      expect(seen.where((u) => isBitbag(u, '/charts')), hasLength(1));
      expect(krakenAt, hasLength(2));
      expect(
        krakenAt[1].difference(krakenAt[0]),
        greaterThanOrEqualTo(const Duration(milliseconds: 1100)),
      );
      expect(cachedPrices('usd', 1).toSet(), {96500.0});
      expect(cachedPrices('usd', 7).toSet(), {96500.0});
    });

    test('built-in Tor down: the short chart makes no request, Kraken '
        'included', () async {
      RouteGate.debugProbeOverride = (_) async => RouteStatus.unavailable;
      addTearDown(() {
        RouteGate.debugProbeOverride = null;
        RouteGate.invalidateCache();
      });
      respond = (uri) =>
          isKraken(uri) ? ohlc(uri.queryParameters['pair']!, 1) : null;

      await expectLater(
        PriceService(route: const TorRoute()).fetchChartData('usd', 1),
        throwsA(isA<RouteUnavailableException>()),
      );
      expect(seen, isEmpty);
    });
  });

  group('fetchAllCharts (pull to refresh)', () {
    test('fresh timeframes of the bulk answer are cached; a frozen one is '
        'not, and is fetched from CoinGecko instead', () async {
      respond = (uri) {
        if (isBitbag(uri, '/charts')) {
          return {
            '1': {'ts': 1, 'd': fresh(94000)},
            '7': {'ts': 1, 'd': frozen()},
            '30': {'ts': 1, 'd': fresh(95000)},
          };
        }
        if (isBitbag(uri, '/chart')) return {'ts': 1, 'd': frozen()};
        if (isCoinGeckoChart(uri)) return {'prices': fresh(96000)};
        return null;
      };

      await PriceService(route: const DirectRoute()).fetchAllCharts('usd');

      expect(cachedPrices('usd', 1).toSet(), {94000.0});
      expect(cachedPrices('usd', 30).toSet(), {95000.0});
      expect(cachedPrices('usd', 7).toSet(), {96000.0});
      final gecko = seen.where(isCoinGeckoChart).toList();
      expect(gecko.map((u) => u.queryParameters['days']), ['7']);
    });

    test('a frozen bulk timeframe never replaces a newer cached chart, even '
        'when CoinGecko is down', () async {
      final newer = jsonEncode({
        'ts': DateTime.now()
            .subtract(const Duration(hours: 3))
            .millisecondsSinceEpoch,
        'd': fresh(97000),
      });
      await box().put(key('usd', 1), newer);
      respond = (uri) {
        if (isBitbag(uri, '/charts')) {
          return {
            '1': {'ts': 1, 'd': frozen()},
            '7': {'ts': 1, 'd': fresh(98000)},
            '30': {'ts': 1, 'd': fresh(99000)},
          };
        }
        if (isBitbag(uri, '/chart')) return {'ts': 1, 'd': frozen()};
        return null;
      };

      await PriceService(route: const DirectRoute()).fetchAllCharts('usd');

      expect(box().get(key('usd', 1)), newer);
      expect(cachedPrices('usd', 7).toSet(), {98000.0});
    });
  });
}
