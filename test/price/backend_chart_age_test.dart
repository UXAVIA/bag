/// bitbag.app's 1D/7D/30D chart answers can be frozen while still answering
/// 200 (its upstream calls failed from 2026-12-03). A chart whose data is
/// too old for its timeframe is treated as a backend miss, so the app falls
/// through to the direct source. The backend appends its spot price as a
/// last point, so the answer's `ts` and last point prove nothing: the gap
/// between the last two points is checked too.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:bag/core/constants/app_constants.dart';
import 'package:bag/services/price_service.dart';

/// [count] points [step] apart, the last at [last], each `[ms, price]`.
List<List<num>> series(DateTime last, Duration step, int count) => [
  for (var i = count - 1; i >= 0; i--)
    [last.subtract(step * i).millisecondsSinceEpoch, 90000.0 + i],
];

List<num> point(DateTime at) => [at.millisecondsSinceEpoch, 91000.0];

void main() {
  final now = DateTime.utc(2026, 12, 9, 8, 24);
  const fiveMin = Duration(minutes: 5);

  test('the limits: three times the backend refresh budgets (30D: five, as '
      'its fallback source has 6 h candles)', () {
    expect(AppConstants.backendChartMaxAge, {
      1: const Duration(minutes: 90),
      7: const Duration(hours: 6),
      30: const Duration(hours: 30),
    });
  });

  group('the real frozen answers of 2026-12-09 are stale', () {
    test('GBP 1D: 288 points ending six days ago', () {
      final d = series(DateTime.utc(2026, 12, 3, 6, 30), fiveMin, 288);
      expect(d.length, 288);
      expect(isBackendChartStale(d, 1, now), isTrue);
    });

    test('USD 1D: a day-old series with the spot appended as a last point',
        () {
      final d = [
        ...series(DateTime.utc(2026, 12, 8, 16, 20), fiveMin, 100),
        point(DateTime.utc(2026, 12, 9, 8, 24)),
      ];
      expect(d.length, 101);
      expect(isBackendChartStale(d, 1, now), isTrue);
    });

    test('30D: last point 12-03 00:00', () {
      final d = series(DateTime.utc(2026, 12, 3), const Duration(hours: 4), 180);
      expect(isBackendChartStale(d, 30, now), isTrue);
    });
  });

  group('a healthy answer is not stale', () {
    test('1D: last candle minutes old, spot appended after it', () {
      final d = [
        ...series(DateTime.utc(2026, 12, 9, 8, 20), fiveMin, 288),
        point(DateTime.utc(2026, 12, 9, 8, 23)),
      ];
      expect(isBackendChartStale(d, 1, now), isFalse);
    });

    test('1D at the end of the refresh budget (candles 30 min old)', () {
      final d = [
        ...series(DateTime.utc(2026, 12, 9, 7, 54), fiveMin, 288),
        point(DateTime.utc(2026, 12, 9, 8, 23)),
      ];
      expect(isBackendChartStale(d, 1, now), isFalse);
    });

    test('7D: hourly candles, spot appended', () {
      final d = [
        ...series(DateTime.utc(2026, 12, 9, 7), const Duration(hours: 1), 168),
        point(DateTime.utc(2026, 12, 9, 8, 23)),
      ];
      expect(isBackendChartStale(d, 7, now), isFalse);
    });

    test('30D: a fallback series of 6 h candles, last gap near 18 h', () {
      final d = [
        ...series(DateTime.utc(2026, 12, 8, 14), const Duration(hours: 6), 120),
        point(DateTime.utc(2026, 12, 9, 8, 23)),
      ];
      expect(isBackendChartStale(d, 30, now), isFalse);
    });

    test('30D: 4 h candles refreshed 6 h ago, spot appended', () {
      final d = [
        ...series(DateTime.utc(2026, 12, 9, 0), const Duration(hours: 4), 180),
        point(DateTime.utc(2026, 12, 9, 8, 23)),
      ];
      expect(isBackendChartStale(d, 30, now), isFalse);
    });

    test('works whatever the time zone of now', () {
      final d = series(DateTime.utc(2026, 12, 9, 8, 20), fiveMin, 10);
      expect(isBackendChartStale(d, 1, now.toLocal()), isFalse);
      final old = series(DateTime.utc(2026, 12, 3, 6, 30), fiveMin, 10);
      expect(isBackendChartStale(old, 1, now.toLocal()), isTrue);
    });
  });

  group('each limit is a boundary', () {
    for (final MapEntry(key: days, value: limit)
        in AppConstants.backendChartMaxAge.entries) {
      test('${days}D: newest point exactly $limit old is fresh, a second '
          'more is stale', () {
        List<List<num>> endingAt(DateTime last) =>
            [point(last.subtract(const Duration(minutes: 1))), point(last)];
        expect(isBackendChartStale(endingAt(now.subtract(limit)), days, now),
            isFalse);
        expect(
          isBackendChartStale(
              endingAt(now.subtract(limit + const Duration(seconds: 1))),
              days,
              now),
          isTrue,
        );
      });

      test('${days}D: a gap of exactly $limit before the last point is '
          'fresh, a second more is stale', () {
        expect(
          isBackendChartStale([point(now.subtract(limit)), point(now)], days,
              now),
          isFalse,
        );
        expect(
          isBackendChartStale([
            point(now.subtract(limit + const Duration(seconds: 1))),
            point(now),
          ], days, now),
          isTrue,
        );
      });
    }
  });

  test('points in the future (a slow device clock) are not stale', () {
    final d = series(now.add(const Duration(hours: 3)), fiveMin, 20);
    expect(isBackendChartStale(d, 1, now), isFalse);
  });

  test('fewer than two points: left to the callers as today', () {
    expect(isBackendChartStale(const <Object>[], 1, now), isFalse);
    expect(
      isBackendChartStale([point(DateTime.utc(2026, 12, 3))], 1, now),
      isFalse,
    );
  });

  test('an unreadable shape keeps today\'s behaviour (not stale)', () {
    expect(isBackendChartStale(null, 1, now), isFalse);
    expect(isBackendChartStale('d', 1, now), isFalse);
    expect(isBackendChartStale(const [1, 2, 3], 1, now), isFalse);
    expect(
      isBackendChartStale(const [
        ['a', 1.0],
        ['b', 2.0],
      ], 1, now),
      isFalse,
    );
  });

  test('timeframes the backend doesn\'t serve are never judged', () {
    final old = series(DateTime.utc(2020), const Duration(days: 1), 10);
    for (final days in [0, 365, AppConstants.timeframe5YDays]) {
      expect(isBackendChartStale(old, days, now), isFalse);
    }
  });

  // Native widget paths, by source shape (neither compiles here).
  test('Android: the native chart worker fetches Kraken only, never '
      'bitbag.app, so it needs no staleness rule', () {
    final kt = File(
      'android/app/src/main/kotlin/app/bitbag/NativeChartRefreshWorker.kt',
    ).readAsStringSync();
    expect(kt, isNot(contains('bitbag.app')));
    expect(kt, contains('https://api.kraken.com/0/public/OHLC'));
  });

  final swiftFile = File('ios/BagWidget/BagWidget.swift');
  group(
    'iOS widget timeline (BagWidget.swift)',
    skip: swiftFile.existsSync()
        ? false
        : 'ios/ is not in this checkout (public snapshot)',
    () {
      String swift() => swiftFile.readAsStringSync();

      String fetchBitbagChart() {
        final src = swift();
        final start = src.indexOf('private func fetchBitbagChart(');
        final end = src.indexOf('private func fetchKrakenChart(', start);
        expect(start, isNonNegative);
        expect(end, greaterThan(start));
        return src.substring(start, end);
      }

      test('mirrors the limits of AppConstants.backendChartMaxAge', () {
        final src = swift();
        String ms(Duration d) => d.inMinutes % 60 == 0
            ? '${d.inHours} * 3_600_000'
            : '${d.inMinutes} * 60_000';
        for (final MapEntry(key: days, value: limit)
            in AppConstants.backendChartMaxAge.entries) {
          expect(src, contains('$days: ${ms(limit)}'), reason: '${days}D');
        }
        expect(src, contains('private let backendChartMaxAgeMs: [Int: Double]'));
      });

      test('the same two checks: the newest point\'s age and the last gap',
          () {
        expect(
          swift(),
          contains('return nowMs - last > limit || last - previous > limit'),
        );
      });

      test('a frozen bitbag.app chart returns nil, so the timeline falls '
          'through to Kraken', () {
        final body = fetchBitbagChart();
        final check = body.indexOf(
          'guard !isBackendChartStale(d, days: days) else { return nil }',
        );
        expect(check, isNonNegative);
        expect(check, lessThan(body.indexOf('return (prices, tfChange)')));
      });
    },
  );
}
