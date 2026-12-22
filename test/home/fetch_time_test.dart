// The time in the home screen's "last updated" / "paused since" row. With
// the hour alone, prices nine days old read like today's (December 2026).
import 'package:bag/features/home/presentation/home_screen.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime(2026, 12, 20, 21, 30);

  test('today: the time alone', () {
    expect(homeFetchTime(DateTime(2026, 12, 20, 20, 18), now: now), '20:18');
    expect(homeFetchTime(DateTime(2026, 12, 20, 0, 0), now: now), '00:00');
  });

  test('an earlier day: the date first, then the time', () {
    expect(
      homeFetchTime(DateTime(2026, 12, 11, 20, 18), now: now),
      '11 Dec, 20:18',
    );
    expect(
      homeFetchTime(DateTime(2026, 12, 19, 23, 59), now: now),
      '19 Dec, 23:59',
    );
  });

  test('a time after today (the clock set back) gets its date too', () {
    expect(
      homeFetchTime(DateTime(2026, 12, 21, 0, 5), now: now),
      '21 Dec, 00:05',
    );
  });
}
