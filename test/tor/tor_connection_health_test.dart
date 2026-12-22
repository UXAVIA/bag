// The rule that decides a Tor client reading "ready" carries no traffic: its
// state is set at bootstrap, and in December 2026 a client that could build
// no circuit (and later had no usable directory) read "ready" for four days.
import 'package:bag/services/tor_connection_health.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final t0 = DateTime.utc(2026, 12, 16, 18);
  DateTime at(int minutes) => t0.add(Duration(minutes: minutes));

  test('six failures to two hosts over ten minutes with no success: '
      'unhealthy, once', () {
    final health = TorConnectionHealth();
    expect(health.failed('explorer.example', at(0)), isFalse);
    expect(health.failed('explorer.example', at(2)), isFalse);
    expect(health.failed('bitbag.app', at(4)), isFalse);
    expect(health.failed('explorer.example', at(6)), isFalse);
    expect(health.failed('explorer.example', at(8)), isFalse);
    expect(health.failed('explorer.example', at(10)), isTrue);
    // The run starts again: the next failure alone says nothing.
    expect(health.failed('explorer.example', at(12)), isFalse);
  });

  test('one host failing for hours is that host, not Tor', () {
    final health = TorConnectionHealth();
    for (var m = 0; m < 600; m += 2) {
      expect(health.failed('explorer.example', at(m)), isFalse);
    }
  });

  test('a burst of failures inside ten minutes is not enough', () {
    final health = TorConnectionHealth();
    for (var i = 0; i < 20; i++) {
      expect(health.failed(i.isEven ? 'a.example' : 'b.example', at(9)),
          isFalse);
    }
  });

  test('fewer than six failures is not enough, however long', () {
    final health = TorConnectionHealth();
    expect(health.failed('a.example', at(0)), isFalse);
    expect(health.failed('b.example', at(60)), isFalse);
    expect(health.failed('a.example', at(120)), isFalse);
    expect(health.failed('b.example', at(180)), isFalse);
    expect(health.failed('a.example', at(240)), isFalse);
  });

  test('a success starts the run again', () {
    final health = TorConnectionHealth();
    for (var m = 0; m < 10; m += 2) {
      health.failed(m == 4 ? 'bitbag.app' : 'explorer.example', at(m));
    }
    health.succeeded();
    expect(health.failed('explorer.example', at(10)), isFalse);
    expect(health.failed('bitbag.app', at(11)), isFalse);
  });

  test('the clock set back does not count as time passed', () {
    final health = TorConnectionHealth();
    health.failed('a.example', at(30));
    for (var i = 0; i < 10; i++) {
      expect(health.failed('b.example', at(0)), isFalse);
    }
  });
}
