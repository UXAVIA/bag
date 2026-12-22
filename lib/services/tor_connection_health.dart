/// Decides, from the outcomes of real connections, that a Tor client whose
/// state reads ready carries no traffic.
///
/// The client's state is set when it bootstraps and otherwise changes only
/// when its SOCKS proxy dies. A client that can build no circuit (its relays
/// unreachable, as behind another app's Tor VPN) or whose directory has
/// expired keeps its proxy, so it read ready for days while every request
/// failed (December 2026).
///
/// One run of failures, since the last success: at least [minFailures], to
/// at least two different hosts, the first and last at least [minSpan]
/// apart. One host failing is that host (an explorer that is down, a source
/// that refuses Tor exits); a burst is one bad moment. The process's owner
/// isolate keeps the one instance (`TorHost`), fed by every isolate.
class TorConnectionHealth {
  TorConnectionHealth({
    this.minFailures = 6,
    this.minSpan = const Duration(minutes: 10),
  });

  final int minFailures;
  final Duration minSpan;

  int _failures = 0;
  DateTime? _first;
  final Set<String> _hosts = {};

  /// A connection through the client reached its target.
  void succeeded() => reset();

  /// A connection to [host] failed at the client. True when this failure
  /// completes an unhealthy run; the run then starts again.
  bool failed(String host, DateTime now) {
    _failures++;
    _first ??= now;
    _hosts.add(host);
    final unhealthy = _failures >= minFailures &&
        _hosts.length >= 2 &&
        now.difference(_first!) >= minSpan;
    if (unhealthy) reset();
    return unhealthy;
  }

  void reset() {
    _failures = 0;
    _first = null;
    _hosts.clear();
  }
}
