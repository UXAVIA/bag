import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';

import 'network/route_gate.dart';
import 'network/routed_http.dart';

import '../core/constants/app_constants.dart';
import '../models/network_route.dart';
import '../models/price_data.dart';
import '../providers/network_settings_provider.dart';
import 'price_history_store.dart';

// Rebuilds whenever the user changes the network route (Tor, proxy, direct)
// so all subsequent fetches use the correct path — no clearnet leak when a
// private route is selected.
//
// The old service is closed then (R-1): a fetch still running on it stops
// instead of finishing over the route the user just left.
final priceServiceProvider = Provider<PriceService>((ref) {
  final route = ref.watch(networkSettingsProvider.select((s) => s.route));
  final service = PriceService(route: route);
  ref.onDispose(service.close);
  return service;
});

// Kraken supports weekly BTC OHLC back to 2013 for free, no API key needed.
// Used for 5Y and ALL-time charts; CoinGecko free tier is capped at 365 days.
// Pair names are Kraken's canonical identifiers (verified against live API).
// The widget's background fetch (widget_service.dart) reads it too.
const krakenPairs = {
  'usd': 'XXBTZUSD',
  'eur': 'XXBTZEUR',
  'gbp': 'XXBTZGBP',
  'cad': 'XXBTZCAD',
  'jpy': 'XXBTZJPY',
  'chf': 'XBTCHF',
  'aud': 'XBTAUD',
};

/// BTC priced in gold is derived, not quoted: BTC/USD ÷ PAXG/USD, both from
/// Kraken. PAXG is a 1:1 gold-backed token that tracks spot within ~0.3%, and
/// Kraken has candles for it back to October 2019 — so the ALL chart in gold
/// starts there rather than 2013.
const krakenGoldCurrency = 'xau';
const krakenGoldPair = 'PAXGUSD';

/// Point-wise quotient of two `[timestamp, close]` series joined on timestamp.
/// Candles that exist in only one series are dropped, which is what trims
/// the BTC/USD history to PAXG's shorter one.
List<(DateTime, double)> divideSeries(
  List<(DateTime, double)> numerator,
  List<(DateTime, double)> denominator,
) {
  final divisors = {for (final (t, v) in denominator) t: v};
  return [
    for (final (t, v) in numerator)
      if ((divisors[t] ?? 0) > 0) (t, v / divisors[t]!),
  ];
}

/// Thrown when a private route (Tor or a proxy) is selected but not actually
/// carrying traffic. Callers treat it like any other fetch failure — the app
/// falls back to cached prices rather than reaching the network over clearnet.
final class RouteUnavailableException implements Exception {
  const RouteUnavailableException();
  @override
  String toString() =>
      'RouteUnavailableException: the private route is not carrying traffic';
}

/// One source's answer: spot prices and, where the source has them, 24 h
/// changes, both keyed by lower-case currency code.
typedef SpotQuotes = ({Map<String, double> prices, Map<String, double> changes});

/// Fills every currency [fresh] lacks from [cached], flagging each carried
/// value in [PriceData.staleCurrencies]. Carries the price only — a day-old
/// "24 h change" refers to a window that has since moved, so it is dropped
/// rather than shown as current.
///
/// Currencies present in the cache but not requested this time ride along
/// too (as stale), so re-adding a currency shows its last figure instantly.
PriceData mergeWithCache({required PriceData fresh, PriceData? cached}) {
  if (cached == null) return fresh;
  final prices = Map<String, double>.from(fresh.prices);
  final stale = <String>{};
  for (final entry in cached.prices.entries) {
    if (prices.containsKey(entry.key)) continue;
    prices[entry.key] = entry.value;
    stale.add(entry.key);
  }
  return PriceData(
    prices: prices,
    changes24h: fresh.changes24h,
    fetchedAt: fresh.fetchedAt,
    staleCurrencies: stale,
  );
}

/// Whether bitbag.app's spot answer is too old to show: its `fetchedAt`
/// (the cron's fetch time, ISO 8601 UTC) is more than
/// [AppConstants.backendSpotMaxAge] before [now]. A missing or unreadable
/// time, or one in the future (a slow device clock), is not stale, so an
/// older backend or a wrong clock never loses the price. The widget
/// background jobs apply it too (`_widgetSpot`).
bool isBackendSpotStale(Object? fetchedAt, DateTime now) {
  if (fetchedAt is! String) return false;
  final at = DateTime.tryParse(fetchedAt);
  if (at == null) return false;
  return now.toUtc().difference(at.toUtc()) > AppConstants.backendSpotMaxAge;
}

/// Whether bitbag.app's chart [points] (`[[ms, price], …]`, oldest first)
/// for [days] are too old to be that timeframe's current chart, so the
/// answer is treated as a backend miss: the newest point is more than
/// [AppConstants.backendChartMaxAge] before [now], or the last two points
/// are further apart than that. The backend appends its spot price as a
/// last point, so neither its `ts` nor the last point alone says the series
/// is current (from 2026-12-03 it served frozen charts with today's spot
/// tacked on). Only 1D/7D/30D are judged. Fewer than two points, an
/// unreadable shape, or points in the future (a slow device clock) are not
/// stale, so those cases keep their behaviour. The widget background jobs
/// apply it too (`_widgetCloses`).
bool isBackendChartStale(Object? points, int days, DateTime now) {
  final limit = AppConstants.backendChartMaxAge[days]?.inMilliseconds;
  if (limit == null || points is! List || points.length < 2) return false;
  int? at(Object? point) => point is List && point.isNotEmpty && point[0] is num
      ? (point[0] as num).toInt()
      : null;
  final last = at(points[points.length - 1]);
  final previous = at(points[points.length - 2]);
  if (last == null || previous == null) return false;
  return now.millisecondsSinceEpoch - last > limit || last - previous > limit;
}

class PriceService {
  final NetworkRoute route;
  final Dio _dio;
  final Dio _krakenDio;
  final Dio _mempoolDio;
  final Dio _bitfinexDio;
  final Dio _bitbagDio;
  final Dio _coinbaseDio;

  // Private routes get the 60 s [privateRouteTimeout] — Tor circuit
  // establishment alone can take 10–20 s. Clearnet uses 15 s which is ample.
  //
  // [route] is required, with no default: a caller that forgot it would
  // otherwise go out in the clear while a private route is selected.
  PriceService({required this.route})
      : _dio = _buildDio(route, AppConstants.coinGeckoBase),
        _krakenDio = _buildDio(route, 'https://api.kraken.com/0/public'),
        _mempoolDio = _buildDio(route, AppConstants.mempoolBase),
        _bitfinexDio = _buildDio(route, AppConstants.bitfinexBase),
        _bitbagDio = _buildDio(route, AppConstants.bitbagApiBase),
        _coinbaseDio = _buildDio(route, 'https://api.coinbase.com/v2');

  static Dio _buildDio(NetworkRoute route, String baseUrl) {
    final dio = buildRoutedDio(
      route: route,
      clearnetTimeout: const Duration(seconds: 15),
      baseUrl: baseUrl,
      headers: {'Accept': 'application/json'},
    );
    if (!kReleaseMode) debugInterceptDio?.call(dio.interceptors);
    return dio;
  }

  /// Test seam: handed the interceptors of every routed Dio this service
  /// builds, so a test can record and answer requests; it can't replace the
  /// Dio or its adapter. Ignored in release builds. Reset it in tearDown.
  @visibleForTesting
  static void Function(Interceptors interceptors)? debugInterceptDio;

  bool _closed = false;

  /// Whether [close] has run. A closed service makes no request.
  bool get isClosed => _closed;

  /// Abandons every request in flight and refuses every later call with
  /// [RouteChangedException]. `priceServiceProvider` calls it when the route
  /// changes (R-1). Cached data is still served where a call reads the cache
  /// before the network.
  void close() {
    _closed = true;
    for (final dio in [
      _dio,
      _krakenDio,
      _mempoolDio,
      _bitfinexDio,
      _bitbagDio,
      _coinbaseDio,
    ]) {
      dio.close(force: true);
    }
  }

  void _throwIfClosed() {
    if (_closed) throw const RouteChangedException();
  }

  // ── Route gate ─────────────────────────────────────────────────────────────

  /// Verifies the selected private route is actually carrying traffic before
  /// any price/chart request.
  ///
  /// The routed adapter already fails closed — an embedded Tor client that
  /// hasn't bootstrapped (or has died), or a dead proxy means a refused
  /// connection, never a clearnet request. This gate runs for every private
  /// route anyway, so the guarantee is enforced in one auditable place rather
  /// than depending on adapter details, and so a blocked request is recorded
  /// in [lastRequestBlockedByRoute] for the UI.
  Future<void> _requireRoute() async {
    _throwIfClosed();
    final blocked = route.isPrivate &&
        await RouteGate.probeCached(route) != RouteStatus.available;
    _lastRequestBlockedByRoute = blocked;
    if (blocked) throw const RouteUnavailableException();
  }

  bool _lastRequestBlockedByRoute = false;

  /// Whether the most recent gated request was short-circuited by
  /// [_requireRoute].
  ///
  /// The cascade deliberately falls back to cached data when the route is
  /// down, so a frozen price looks identical to a current one — the failure
  /// is invisible by design. The UI reads this to say *why* the figures
  /// stopped moving instead of showing a stale timestamp with no explanation.
  bool get lastRequestBlockedByRoute => _lastRequestBlockedByRoute;

  // ── Current price ──────────────────────────────────────────────────────────

  /// Fetches the current BTC price for [currencies].
  ///
  /// Sources are tried in order and each one is asked only for the currencies
  /// still missing, so a partial answer from the primary (bitbag.app lacks
  /// gold, the app lists ILS/RUB the backend doesn't) is topped up rather
  /// than returned as-is:
  ///   0. bitbag.app — own cache (multi-source averaged, never rate-limited)
  ///   1. CoinGecko  — full coverage incl. XAU, 24 h change included
  ///   2. Coinbase   — every fiat in one keyless call, no 24 h change
  ///   3. mempool.space — USD/EUR/GBP/CAD/JPY/CHF/AUD, no 24 h change
  ///   4. Bitfinex   — USD/EUR/GBP/JPY, 24 h change included
  ///
  /// Whatever is still missing after that is carried over from the Hive cache
  /// and flagged in [PriceData.staleCurrencies]. Previously a currency no
  /// source quoted simply vanished from the home screen — the backend served
  /// 7 of 28 currencies for months in 2026 and users saw "CHF disappears when
  /// combined with USD" (GitHub issue #2).
  Future<PriceData> fetchCurrentPrice(List<String> currencies) async {
    // Route gate first: if the private route isn't carrying traffic we serve
    // the stale cache rather than reaching any of the upstreams over clearnet.
    try {
      await _requireRoute();
    } on RouteUnavailableException {
      final cached = _cachedPrice();
      if (cached != null) {
        if (kDebugMode) {
          debugPrint('[PriceService] route unavailable — serving cached price');
        }
        return cached;
      }
      rethrow;
    }

    final wanted = {for (final c in currencies) c.toLowerCase()};
    final prices = <String, double>{};
    final changes = <String, double>{};

    final sources = <(String, Future<SpotQuotes?> Function(Set<String>))>[
      ('bitbag.app', _fetchFromBitbagApi),
      ('CoinGecko', _fetchFromCoinGecko),
      ('Coinbase', _fetchFromCoinbase),
      ('mempool.space', _fetchFromMempool),
      ('Bitfinex', _fetchFromBitfinex),
    ];

    for (final (name, fetch) in sources) {
      final missing = wanted.difference(prices.keys.toSet());
      if (missing.isEmpty) break;
      try {
        final quotes = await fetch(missing);
        if (quotes == null) continue;
        for (final c in missing) {
          final price = quotes.prices[c];
          if (price == null) continue;
          prices[c] = price;
          final change = quotes.changes[c];
          if (change != null) changes[c] = change;
        }
      } catch (e) {
        if (kDebugMode) debugPrint('[PriceService] $name failed: $e');
      }
    }

    final cached = _cachedPrice();
    if (prices.isEmpty) {
      // Nothing fresh at all — the stale cache beats an error screen.
      if (cached != null) {
        if (kDebugMode) debugPrint('[PriceService] all sources failed, serving stale cache');
        return cached;
      }
      throw Exception('All price sources unavailable');
    }

    final merged = mergeWithCache(
      fresh: PriceData(
        prices: prices,
        changes24h: changes,
        fetchedAt: DateTime.now(),
      ),
      cached: cached,
    );
    if (kDebugMode && merged.staleCurrencies.isNotEmpty) {
      debugPrint('[PriceService] carried over from cache: ${merged.staleCurrencies}');
    }
    _cachePriceData(merged);
    return merged;
  }

  Future<SpotQuotes?> _fetchFromCoinGecko(Set<String> currencies) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/simple/price',
      queryParameters: {
        'ids': 'bitcoin',
        'vs_currencies': currencies.join(','),
        'include_24hr_change': 'true',
      },
    );
    if (kDebugMode) debugPrint('[PriceService] CoinGecko price: ${response.statusCode}');

    final btcData = response.data!['bitcoin'] as Map<String, dynamic>;
    final prices = <String, double>{};
    final changes = <String, double>{};

    for (final currency in currencies) {
      final price = btcData[currency] as num?;
      if (price == null) continue;
      prices[currency] = price.toDouble();
      final change = btcData['${currency}_24h_change'] as num?;
      if (change != null) changes[currency] = change.toDouble();
    }
    return (prices: prices, changes: changes);
  }

  Future<SpotQuotes?> _fetchFromBitbagApi(Set<String> currencies) async {
    final response = await _bitbagDio.get<Map<String, dynamic>>('/price');
    if (kDebugMode) debugPrint('[PriceService] bitbag.app price: ${response.statusCode}');

    final data = response.data!;
    if (isBackendSpotStale(data['fetchedAt'], DateTime.now())) {
      if (kDebugMode) debugPrint('[PriceService] bitbag.app price is stale, skipping');
      return null;
    }
    final rawPrices = data['prices'] as Map<String, dynamic>;
    final rawChanges = data['changes24h'] as Map<String, dynamic>? ?? {};

    final prices = <String, double>{};
    final changes = <String, double>{};

    for (final currency in currencies) {
      final price = rawPrices[currency] as num?;
      if (price == null) continue;
      prices[currency] = price.toDouble();
      final change = rawChanges[currency] as num?;
      if (change != null) changes[currency] = change.toDouble();
    }
    return (prices: prices, changes: changes);
  }

  /// Coinbase's keyless `exchange-rates` endpoint quotes BTC in every fiat
  /// the app lists in a single call (10 000 req/h, no geo-blocking), which
  /// makes it the broadest fallback when both caches above are unreachable.
  /// It carries no 24 h change and no XAU.
  Future<SpotQuotes?> _fetchFromCoinbase(Set<String> currencies) async {
    final response = await _coinbaseDio.get<Map<String, dynamic>>(
      '/exchange-rates',
      queryParameters: {'currency': 'BTC'},
    );
    if (kDebugMode) debugPrint('[PriceService] Coinbase rates: ${response.statusCode}');

    final rates = response.data!['data']['rates'] as Map<String, dynamic>;
    final prices = <String, double>{};
    for (final currency in currencies) {
      final raw = rates[currency.toUpperCase()];
      final price = raw is num ? raw.toDouble() : double.tryParse('$raw');
      if (price != null && price > 0) prices[currency] = price;
    }
    if (prices.isEmpty) return null;
    return (prices: prices, changes: const <String, double>{});
  }

  // mempool.space /api/v1/prices supports exactly these currencies.
  static const _mempoolSupportedCurrencies = {
    'usd', 'eur', 'gbp', 'cad', 'jpy', 'chf', 'aud',
  };

  Future<SpotQuotes?> _fetchFromMempool(Set<String> currencies) async {
    if (!currencies.any(_mempoolSupportedCurrencies.contains)) return null;
    final response = await _mempoolDio.get<Map<String, dynamic>>('/api/v1/prices');
    if (kDebugMode) debugPrint('[PriceService] mempool.space price: ${response.statusCode}');

    final data = response.data!;
    final prices = <String, double>{};

    for (final currency in currencies) {
      if (!_mempoolSupportedCurrencies.contains(currency)) continue;
      final price = data[currency.toUpperCase()] as num?;
      if (price != null) prices[currency] = price.toDouble();
    }

    if (prices.isEmpty) return null;
    // mempool.space does not return 24 h change — omit rather than fabricate.
    return (prices: prices, changes: const <String, double>{});
  }

  // Bitfinex v2 /tickers supports these currencies as tBTCXXX pairs.
  static const _bitfinexSupportedCurrencies = {'usd', 'eur', 'gbp', 'jpy'};

  Future<SpotQuotes?> _fetchFromBitfinex(Set<String> currencies) async {
    final supported =
        currencies.where(_bitfinexSupportedCurrencies.contains).toList();
    if (supported.isEmpty) return null;

    final symbols = supported.map((c) => 'tBTC${c.toUpperCase()}').join(',');
    final response = await _bitfinexDio.get<List<dynamic>>(
      '/tickers',
      queryParameters: {'symbols': symbols},
    );
    if (kDebugMode) debugPrint('[PriceService] Bitfinex tickers: ${response.statusCode}');

    final prices = <String, double>{};
    final changes = <String, double>{};

    for (final ticker in response.data!) {
      final arr = ticker as List<dynamic>;
      final symbol = arr[0] as String; // e.g. 'tBTCUSD'
      final currency = symbol.substring(4).toLowerCase(); // 'usd'
      prices[currency] = (arr[7] as num).toDouble(); // last price
      // arr[6] = daily_change_relative (fraction) → multiply by 100 for %
      changes[currency] = (arr[6] as num).toDouble() * 100;
    }

    if (prices.isEmpty) return null;
    return (prices: prices, changes: changes);
  }

  void _cachePriceData(PriceData priceData) {
    Hive.box<String>(AppConstants.priceBox).put(
      AppConstants.priceKey,
      priceData.toJsonString(),
    );
  }

  PriceData? _cachedPrice() {
    final raw =
        Hive.box<String>(AppConstants.priceBox).get(AppConstants.priceKey);
    if (raw == null) return null;
    return PriceData.fromJsonString(raw);
  }

  PriceData? getCachedPrice() => _cachedPrice();

  // ── Seed from bundled assets ────────────────────────────────────────────────

  /// Populates Hive chart cache from bundled asset files for any key that
  /// doesn't already have data. Call once from main() after Hive is open.
  ///
  /// Assets are written by `dart run tool/fetch_seed_data.dart` at release time.
  /// Covers ALL-time, 5Y, and 1Y for USD/EUR/GBP/CAD/JPY/CHF/AUD.
  /// Missing assets (e.g. first run before script has executed) are skipped
  /// silently — the normal network fetch handles them.
  static Future<void> seedFromAssets() async {
    final box = Hive.box<String>(AppConstants.priceBox);
    const currencies = ['usd', 'eur', 'gbp', 'cad', 'jpy', 'chf', 'aud'];
    const timeframes = [0, 1825, 365]; // ALL, 5Y, 1Y

    for (final currency in currencies) {
      for (final days in timeframes) {
        final cacheKey = '${AppConstants.chartKeyPrefix}${currency}_$days';
        if (box.containsKey(cacheKey)) continue; // never overwrite live data

        try {
          final raw = await rootBundle.loadString(
            'assets/seed/btc_${currency}_$days.json',
          );
          await box.put(cacheKey, raw);
          if (kDebugMode) debugPrint('[PriceService] seeded $cacheKey from asset');
        } catch (_) {
          // Asset not present — skip silently, network fetch will handle it.
        }
      }
    }
  }

  // ── Historical price (single date) ─────────────────────────────────────────

  /// Returns the BTC closing price in [currency] on [date].
  ///
  /// Strategy:
  ///   1. Today → live cached price (CoinGecko /history gives incomplete
  ///      intraday data and Kraken's latest candle may not be closed yet).
  ///   2. Kraken-supported currencies → Kraken daily OHLC. Free, no API key,
  ///      no meaningful rate limit, data back to ~2013. Cached permanently.
  ///   3. Other currencies → CoinGecko /history fallback. Cached permanently.
  Future<double?> fetchHistoricalPrice(String currency, DateTime date) async {
    final lower = currency.toLowerCase();
    final now = DateTime.now();
    final isToday = date.year == now.year &&
        date.month == now.month &&
        date.day == now.day;

    if (isToday) return _cachedPrice()?.priceFor(lower);

    await _requireRoute();

    // Permanent cache — historical prices never change. Encrypted: the
    // dates are the user's DCA purchase dates (PriceHistoryStore).
    final cached = PriceHistoryStore.read(lower, date);
    if (cached != null) return cached;

    if (lower == krakenGoldCurrency || krakenPairs.containsKey(lower)) {
      final price = await _historicalFromKraken(lower, date);
      if (price != null) return price;
      // Kraken has no data this far back for this pair — fall through to CoinGecko.
    }
    return _historicalFromCoinGecko(lower, date);
  }

  /// Fetches the daily closing price from Kraken for the given date, caching
  /// it permanently. Gold is BTC/USD ÷ PAXG/USD on that day.
  Future<double?> _historicalFromKraken(String currency, DateTime date) async {
    try {
      final double? price;
      if (currency == krakenGoldCurrency) {
        final btcUsd = await _krakenDailyClose(krakenPairs['usd']!, date);
        await Future.delayed(_krakenCourtesyDelay);
        final paxgUsd = await _krakenDailyClose(krakenGoldPair, date);
        price = btcUsd != null && paxgUsd != null && paxgUsd > 0
            ? btcUsd / paxgUsd
            : null;
      } else {
        price = await _krakenDailyClose(krakenPairs[currency]!, date);
      }
      if (price == null) return null;
      await PriceHistoryStore.write(currency, date, price);
      if (kDebugMode) debugPrint('[PriceService] Kraken historical $currency ${date.toIso8601String().substring(0, 10)}: $price');
      return price;
    } catch (e) {
      if (kDebugMode) debugPrint('[PriceService] Kraken historical error ($currency ${date.toIso8601String().substring(0, 10)}): $e');
      return null;
    }
  }

  /// Kraken's public endpoints tolerate roughly one request per second.
  static const _krakenCourtesyDelay = Duration(milliseconds: 1100);

  /// Requests daily candles (interval=1440) anchored just before [date] so the
  /// target candle is always included, and picks the one whose open time is
  /// closest to the start of [date] in UTC. Returns null when the closest
  /// candle is more than two days off — the pair simply has no data that far
  /// back, and a wildly wrong price is worse than a fallback.
  Future<double?> _krakenDailyClose(String pair, DateTime date) async {
    final dayStartSec =
        DateTime.utc(date.year, date.month, date.day).millisecondsSinceEpoch ~/
            1000;

    final ohlc = await _krakenOhlc(pair, {
      'pair': pair,
      'interval': 1440,
      'since': dayStartSec - 86400, // one day buffer so the candle is included
    });

    List<dynamic>? best;
    int bestDiff = 0x7fffffffffffffff;
    for (final row in ohlc) {
      final r = row as List<dynamic>;
      final t = r[0] as int;
      final diff = (t - dayStartSec).abs();
      if (diff < bestDiff) {
        bestDiff = diff;
        best = r;
      }
      if (t > dayStartSec + 86400) break;
    }

    if (best == null || bestDiff > 2 * 86400) return null;
    return double.parse(best[4] as String); // index 4 = close
  }

  /// One Kraken OHLC call, unwrapped to the candle list. Kraken returns the
  /// canonical pair name as the result key, which does not always equal the
  /// requested name, so fall back to the first non-`last` key.
  Future<List<dynamic>> _krakenOhlc(
    String pair,
    Map<String, dynamic> queryParams,
  ) async {
    final response = await _krakenDio.get<Map<String, dynamic>>(
      '/OHLC',
      queryParameters: queryParams,
    );
    final data = response.data!;
    final errors = data['error'] as List<dynamic>;
    if (errors.isNotEmpty) throw Exception('Kraken error: $errors');
    final resultMap = data['result'] as Map<String, dynamic>;
    return (resultMap[pair] ??
        resultMap[resultMap.keys.firstWhere(
          (k) => k != 'last',
          orElse: () => pair,
        )]) as List<dynamic>;
  }

  /// CoinGecko /history fallback for currencies Kraken does not carry.
  Future<double?> _historicalFromCoinGecko(
    String currency,
    DateTime date,
  ) async {
    final day = date.day.toString().padLeft(2, '0');
    final month = date.month.toString().padLeft(2, '0');
    final dateStr = '$day-$month-${date.year}';
    try {
      final response = await _dio.get<Map<String, dynamic>>(
        '/coins/bitcoin/history',
        queryParameters: {'date': dateStr, 'localization': 'false'},
      );
      if (kDebugMode) debugPrint('[PriceService] CoinGecko historical $currency $dateStr: ${response.statusCode}');
      final priceMap = response.data!['market_data']?['current_price']
          as Map<String, dynamic>?;
      final price = (priceMap?[currency] as num?)?.toDouble();
      if (price != null) await PriceHistoryStore.write(currency, date, price);
      return price;
    } catch (e) {
      if (kDebugMode) debugPrint('[PriceService] CoinGecko historical error ($dateStr $currency): $e');
      return null;
    }
  }

  // ── Chart data ──────────────────────────────────────────────────────────────

  /// Fetches chart data for [currency] over [days].
  /// - days 1/7/30 → bitbag.app cache, then Kraken, then CoinGecko
  /// - days 365 → CoinGecko
  /// - days == 1825 (5Y sentinel) → Kraken weekly, filtered to last 5 years
  /// - days == 0 (ALL sentinel) → Kraken weekly, all history since 2013
  ///
  /// Uses a tiered stale cache: short timeframes refresh more often.
  ///
  /// [onRefreshed] fires after a *background* refresh has cached a new chart
  /// that is itself fresh,
  /// so a caller holding the stale value it was handed can go re-read the cache.
  ///
  /// A 1D/7D/30D chart from bitbag.app whose data is out of date
  /// ([isBackendChartStale]) counts as a backend miss, and a cache entry
  /// holding such data counts as stale.
  Future<List<(DateTime, double)>> fetchChartData(
    String currency,
    int days, {
    void Function()? onRefreshed,
  }) async {
    final cacheKey = '${AppConstants.chartKeyPrefix}${currency}_$days';
    final box = Hive.box<String>(AppConstants.priceBox);
    final cached = box.get(cacheKey);

    if (cached != null && !_isCacheStale(cached, days)) {
      // Fresh cache — serve immediately, no background refresh needed.
      return _readCacheData(cached)!;
    }

    if (cached != null) {
      // Stale cache — serve stale data instantly, refresh in background.
      //
      // The refresh MUST report back via [onRefreshed]. Previously this was a
      // bare `.ignore()`, so nothing ever told the UI that newer data had
      // landed and the stale series stayed on screen for the whole session.
      // It reports back only when the refresh cached a new entry that is
      // itself fresh: one that fell back on this same entry (every source
      // failed) or wrote out-of-date data would otherwise have the caller
      // re-read, find it stale again and refresh again, in a loop.
      _doFetch(currency, days, cacheKey, box).then((_) {
        final now = box.get(cacheKey);
        if (now != null && now != cached && !_isCacheStale(now, days)) {
          onRefreshed?.call();
        }
      }).ignore();
      return _readCacheData(cached)!;
    }

    // No cache at all — blocking fetch.
    return _doFetch(currency, days, cacheKey, box);
  }

  /// Fetches 1D/7D/30D for [currency] in a single request and writes all three
  /// Hive cache entries.
  ///
  /// Backs pull-to-refresh: one round trip brings every short timeframe up to
  /// date, so switching 1D → 1W → 1M afterwards needs no further network call.
  /// Any timeframe the bulk endpoint doesn't return is filled in individually.
  Future<void> fetchAllCharts(String currency) async {
    await _requireRoute();
    final lower = currency.toLowerCase();
    final box = Hive.box<String>(AppConstants.priceBox);
    final remaining = _shortTimeframes.toSet();
    // Timeframes the bulk answer judged frozen: the gap-fill doesn't ask
    // bitbag.app for them again.
    final staleInBulk = <int>{};

    if (bitbagChartCurrencies.contains(lower)) {
      try {
        final response = await _bitbagDio.get<Map<String, dynamic>>(
          '/charts',
          queryParameters: {'currency': lower},
        );
        if (kDebugMode) debugPrint('[PriceService] bitbag.app bulk charts: ${response.statusCode}');

        for (final days in _shortTimeframes) {
          final entry = response.data!['$days'] as Map<String, dynamic>?;
          final points = entry?['d'] as List<dynamic>?;
          if (points == null || points.isEmpty) continue;
          // A frozen timeframe is a miss: left for the gap-fill below, never
          // cached over a newer chart.
          if (isBackendChartStale(points, days, DateTime.now())) {
            if (kDebugMode) debugPrint('[PriceService] bitbag.app bulk ${days}d is stale, skipping');
            staleInBulk.add(days);
            continue;
          }
          _writeCache(
            box,
            '${AppConstants.chartKeyPrefix}${lower}_$days',
            points,
          );
          remaining.remove(days);
        }
      } catch (e) {
        if (kDebugMode) debugPrint('[PriceService] bitbag.app bulk charts failed: $e');
      }
    }

    if (remaining.isEmpty) return;

    // Gap-fill whatever the bulk call didn't cover, spaced by Kraken's
    // courtesy delay (its fallback) so neither it nor CoinGecko after it
    // trips a rate limit.
    var first = true;
    for (final days in remaining) {
      if (!first) await Future.delayed(_krakenCourtesyDelay);
      first = false;
      final cacheKey = '${AppConstants.chartKeyPrefix}${lower}_$days';
      try {
        await _doFetch(lower, days, cacheKey, box,
            skipBackend: staleInBulk.contains(days));
      } catch (e) {
        if (kDebugMode) debugPrint('[PriceService] gap-fill ${days}d failed: $e');
        // Leave any existing entry alone — a stale chart beats an empty one.
      }
    }
  }

  /// Pre-warms chart data for all timeframes of [currency] in background.
  /// Short timeframes arrive in one bulk request; the long ones are staggered
  /// to avoid hitting rate limits.
  /// Safe to call on every app open — stale check prevents redundant requests.
  Future<void> prewarmCharts(String currency) async {
    final box = Hive.box<String>(AppConstants.priceBox);
    final shortStale = _shortTimeframes.any((days) {
      final cached = box.get('${AppConstants.chartKeyPrefix}${currency}_$days');
      return cached == null || _isCacheStale(cached, days);
    });
    if (shortStale) fetchAllCharts(currency).ignore();

    const longTimeframes = [
      365,
      AppConstants.timeframe5YDays,
      AppConstants.timeframeAllDays,
    ];
    for (final days in longTimeframes) {
      await Future.delayed(const Duration(milliseconds: 400));
      fetchChartData(currency, days).ignore();
    }
    if (kDebugMode) debugPrint('[PriceService] chart pre-warm queued for $currency');
  }

  // ── Internal helpers ───────────────────────────────────────────────────────

  // Currencies served by bitbag.app chart API. The widget's background fetch
  // (widget_service.dart) reads it too.
  static const bitbagChartCurrencies = {
    'usd', 'eur', 'gbp', 'cad', 'jpy', 'chf', 'aud', 'xau',
  };

  // Timeframes bitbag.app caches, and the ones pull-to-refresh updates together.
  static const _shortTimeframes = [1, 7, 30];

  Future<List<(DateTime, double)>> _doFetch(
    String currency,
    int days,
    String cacheKey,
    Box<String> box, {
    bool skipBackend = false,
  }) async {
    // Single choke point for every chart request — fetchChartData,
    // prewarmCharts and the fetchAllCharts gap-fill all land here.
    await _requireRoute();
    try {
      final List<(DateTime, double)> result;

      if (days == AppConstants.timeframeAllDays ||
          days == AppConstants.timeframe5YDays) {
        result = await _fetchKraken(currency, days);
      } else {
        // Try bitbag.app first for short timeframes on supported currencies.
        if (!skipBackend &&
            bitbagChartCurrencies.contains(currency.toLowerCase()) &&
            _shortTimeframes.contains(days)) {
          try {
            final response = await _bitbagDio.get<Map<String, dynamic>>(
              '/chart',
              queryParameters: {'currency': currency, 'days': days},
            );
            if (kDebugMode) debugPrint('[PriceService] bitbag.app chart ${days}d: ${response.statusCode}');
            final chartData = response.data!['d'] as List<dynamic>;
            // A frozen chart is a miss: fall through, and never cache it.
            if (!isBackendChartStale(chartData, days, DateTime.now())) {
              _writeCache(box, cacheKey, chartData);
              return _parseChartPrices(chartData);
            }
            if (kDebugMode) debugPrint('[PriceService] bitbag.app chart ${days}d is stale, trying Kraken');
          } catch (e) {
            if (kDebugMode) debugPrint('[PriceService] bitbag.app chart failed, trying Kraken: $e');
          }
        }

        // Then Kraken (no meaningful rate limit), before CoinGecko's ~5/min.
        if (_shortTimeframes.contains(days)) {
          try {
            final kraken = await _fetchKrakenShort(currency, days);
            if (kraken != null && kraken.length >= 2) {
              if (kDebugMode) debugPrint('[PriceService] Kraken chart ${days}d: ${kraken.length} candles');
              _writeCache(
                box,
                cacheKey,
                kraken.map((e) => [e.$1.millisecondsSinceEpoch, e.$2]).toList(),
              );
              return kraken;
            }
          } catch (e) {
            if (kDebugMode) debugPrint('[PriceService] Kraken chart failed, trying CoinGecko: $e');
          }
        }

        final response = await _dio.get<Map<String, dynamic>>(
          '/coins/bitcoin/market_chart',
          queryParameters: {
            'vs_currency': currency,
            'days': days,
            'precision': '2',
          },
        );
        if (kDebugMode) debugPrint('[PriceService] CoinGecko chart ${days}d: ${response.statusCode}');
        final rawPrices = response.data!['prices'] as List<dynamic>;
        _writeCache(box, cacheKey, rawPrices);
        return _parseChartPrices(rawPrices);
      }

      _writeCache(
        box,
        cacheKey,
        result.map((e) => [e.$1.millisecondsSinceEpoch, e.$2]).toList(),
      );
      return result;
    } catch (e, st) {
      if (kDebugMode) debugPrint('[PriceService] fetchChartData error (${days}d): $e\n$st');
      final cached = box.get(cacheKey);
      if (cached != null) {
        return _readCacheData(cached) ?? (throw e);
      }
      rethrow;
    }
  }

  /// Fetches weekly BTC OHLC from Kraken.
  /// [days] == 0 → all history; [days] == 1825 → last 5 years.
  /// Gold is derived from the BTC/USD and PAXG/USD series.
  /// Falls back to CoinGecko 365-day data for currencies Kraken doesn't carry.
  Future<List<(DateTime, double)>> _fetchKraken(
    String currency,
    int days,
  ) async {
    final lower = currency.toLowerCase();
    if (lower == krakenGoldCurrency) {
      final btcUsd = await _krakenWeeklyCloses(krakenPairs['usd']!, days);
      await Future.delayed(_krakenCourtesyDelay);
      final paxgUsd = await _krakenWeeklyCloses(krakenGoldPair, days);
      return divideSeries(btcUsd, paxgUsd);
    }

    final pair = krakenPairs[lower];
    if (pair == null) {
      if (kDebugMode) debugPrint('[PriceService] Kraken: $currency not supported, using CoinGecko 365d');
      final response = await _dio.get<Map<String, dynamic>>(
        '/coins/bitcoin/market_chart',
        queryParameters: {
          'vs_currency': currency,
          'days': 365,
          'precision': '2',
        },
      );
      return _parseChartPrices(response.data!['prices'] as List<dynamic>);
    }
    return _krakenWeeklyCloses(pair, days);
  }

  Future<List<(DateTime, double)>> _krakenWeeklyCloses(
    String pair,
    int days,
  ) async {
    // For 5Y, pass a `since` timestamp so Kraken returns data from 5yr ago.
    // For ALL, omit `since` to get all history.
    final queryParams = <String, dynamic>{'pair': pair, 'interval': 10080};
    if (days == AppConstants.timeframe5YDays) {
      final since = DateTime.now()
          .subtract(const Duration(days: AppConstants.timeframe5YDays))
          .millisecondsSinceEpoch ~/
          1000;
      queryParams['since'] = since;
    }

    final closes = await _krakenCloses(pair, queryParams);
    if (kDebugMode) debugPrint('[PriceService] Kraken ${days == 0 ? 'ALL' : '5Y'}: ${closes.length} weekly candles for $pair');
    return closes;
  }

  /// One Kraken OHLC call as `(candle time, close)` pairs, oldest first.
  Future<List<(DateTime, double)>> _krakenCloses(
    String pair,
    Map<String, dynamic> queryParams,
  ) async {
    final ohlc = await _krakenOhlc(pair, queryParams);
    return ohlc.map((row) {
      final r = row as List<dynamic>;
      return (
        DateTime.fromMillisecondsSinceEpoch((r[0] as int) * 1000),
        double.parse(r[4] as String), // close price
      );
    }).toList();
  }

  // Candle interval (minutes) for the short charts, as bitbag.app's cron
  // uses: 288 / 168 / 180 candles, well inside Kraken's 720.
  static const _krakenShortInterval = {1: 5, 7: 60, 30: 240};

  /// The 1D/7D/30D chart straight from Kraken, trimmed to the last [days]
  /// days: the fallback between bitbag.app and CoinGecko. Gold is BTC/USD ÷
  /// PAXG/USD. Null for a currency Kraken doesn't carry.
  Future<List<(DateTime, double)>?> _fetchKrakenShort(
    String currency,
    int days,
  ) async {
    final lower = currency.toLowerCase();
    final isGold = lower == krakenGoldCurrency;
    final pair = isGold ? krakenPairs['usd'] : krakenPairs[lower];
    if (pair == null) return null;
    final cutoff = DateTime.now().subtract(Duration(days: days));
    Map<String, dynamic> params(String pair) => {
      'pair': pair,
      'interval': _krakenShortInterval[days],
      'since': cutoff.millisecondsSinceEpoch ~/ 1000,
    };
    var series = await _krakenCloses(pair, params(pair));
    if (isGold) {
      await Future.delayed(_krakenCourtesyDelay);
      series = divideSeries(
        series,
        await _krakenCloses(krakenGoldPair, params(krakenGoldPair)),
      );
    }
    return [
      for (final p in series)
        if (!p.$1.isBefore(cutoff)) p,
    ];
  }

  // ── Cache helpers ──────────────────────────────────────────────────────────

  /// Cache entry format: {"ts": epochMs, "d": [[ms, price], ...]}
  /// Older entries may be raw lists — treated as stale for a clean migration.
  void _writeCache(Box<String> box, String key, List<dynamic> prices) {
    box.put(
      key,
      jsonEncode({
        'ts': DateTime.now().millisecondsSinceEpoch,
        'd': prices,
      }),
    );
  }

  List<(DateTime, double)>? _readCacheData(String raw) {
    try {
      final json = jsonDecode(raw);
      if (json is Map && json.containsKey('d')) {
        return _parseChartPrices(json['d'] as List<dynamic>);
      }
      // Old format (raw list) — still parseable.
      if (json is List) return _parseChartPrices(json);
      return null;
    } catch (_) {
      return null;
    }
  }

  bool _isCacheStale(String raw, int days) {
    try {
      final json = jsonDecode(raw);
      if (json is! Map || !json.containsKey('ts')) return true; // old format
      final ts = json['ts'] as int;
      final age = DateTime.now().millisecondsSinceEpoch - ts;
      if (age > _staleMs(days)) return true;
      // Data that is itself too old (a frozen bitbag.app chart cached before
      // 2.2.1) is stale however recently it was written, so it is refreshed.
      return isBackendChartStale(json['d'], days, DateTime.now());
    } catch (_) {
      return true;
    }
  }

  int _staleMs(int days) {
    if (days <= 1) return AppConstants.chartStale1D.inMilliseconds;
    if (days <= 7) return AppConstants.chartStale1W.inMilliseconds;
    if (days <= 30) return AppConstants.chartStale1M.inMilliseconds;
    if (days <= 365) return AppConstants.chartStale1Y.inMilliseconds;
    return AppConstants.chartStale5YAll.inMilliseconds; // 5Y and ALL
  }

  List<(DateTime, double)> _parseChartPrices(List<dynamic> raw) {
    return raw.map((entry) {
      final pair = entry as List<dynamic>;
      return (
        DateTime.fromMillisecondsSinceEpoch(pair[0] as int),
        (pair[1] as num).toDouble(),
      );
    }).toList();
  }
}
