// Esplora API client for address balance and transaction lookups.
//
// Security design:
// - Only address hashes are sent — the zpub is NEVER transmitted.
// - No authentication headers, no cookies, no identifying info.
// - Addresses are not logged.
// - Every request leaves over the given [NetworkRoute] (the built-in Tor, a
//   user-supplied proxy, or direct). Private routes fail closed: a dead proxy
//   or a Tor client that isn't ready means a refused request, never a
//   clearnet one. Callers still probe the route first so the user gets a
//   clear error.
//
// Reliability over a private route (Tor, or a proxy that may chain to Tor):
// - Timeouts are raised to 60 s (vs 20 s clearnet) — Tor circuit
//   establishment alone can take 10–20 s.
// - Transient failures (timeout, connection reset) are retried up to 4 times
//   with exponential back-off (5 s / 10 s / 20 s / 30 s). Tor circuits rotate
//   every ~10 min; a rotation causes a connection reset and the new circuit
//   typically takes 5–30 s to warm up. A caller that can't wait that long
//   (the iOS background run) passes `singleAttempt: true`: one try per request.
// - A .onion the route refused on the device (OnionNeedsTorException) is
//   final and never retried.

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../network/route_gate.dart' show onionNeedsTorMessage;
import '../network/routed_http.dart';

import '../../models/chain_analysis.dart';
import '../../models/network_route.dart';

/// Thrown when the Esplora API returns an unexpected response or times out
/// after all retries are exhausted.
final class EsploraException implements Exception {
  final String message;

  /// Raw response body from the server, if available. Used to detect
  /// HTML routing errors (e.g. Express "Cannot GET /path") vs real 404s.
  final Object? responseBody;

  const EsploraException(this.message, {this.responseBody});

  @override
  String toString() => 'EsploraException: $message';
}

/// Summary stats for a single address.
final class AddressStats {
  /// True if this address has ever received any transactions.
  final bool hasTransactions;

  /// Confirmed + unconfirmed received minus spent, in satoshis.
  final int balanceSats;

  /// `chain_stats.tx_count`: confirmed transactions touching the address.
  /// A count that grows between two looks means something confirmed.
  final int chainTxCount;

  /// `mempool_stats.tx_count`: unconfirmed transactions touching the address.
  final int mempoolTxCount;

  const AddressStats({
    required this.hasTransactions,
    required this.balanceSats,
    this.chainTxCount = 0,
    this.mempoolTxCount = 0,
  });
}

/// An unconfirmed transaction touching a watched address in the mempool.
final class MempoolTx {
  final String txid;

  /// Inputs being spent: address + value in sats (vin[].prevout).
  /// An address from our wallet here means one of our UTXOs is being spent.
  final List<({String? address, int sats})> inputs;

  /// Outputs: address + value in sats (vout[]).
  final List<({String? address, int sats})> outputs;

  const MempoolTx({
    required this.txid,
    required this.inputs,
    required this.outputs,
  });
}

/// DioException types that are transient and safe to retry.
/// These cover timeout and connection-reset scenarios — notably Tor circuit
/// rotation, which drops the in-flight connection and requires a new circuit.
bool _isRetryable(DioException e) => switch (e.type) {
      DioExceptionType.connectionTimeout => true,
      DioExceptionType.sendTimeout => true,
      DioExceptionType.receiveTimeout => true,
      DioExceptionType.connectionError => true,
      // unknown often means a socket reset on Tor circuit rotation
      DioExceptionType.unknown => true,
      _ => false,
    };

class EsploraClient {
  final String baseUrl;
  final NetworkRoute route;
  final Dio _dio;

  /// Strips a trailing /api or /api/vN suffix so we can fall back to the
  /// root-level Esplora path when a sub-path doesn't serve all endpoints.
  String get _rootBaseUrl =>
      baseUrl.replaceAll(RegExp(r'/api(/v\d+)?$'), '');

  /// Whether requests go over Tor or a proxy. Drives retries here and scan
  /// concurrency in the callers.
  bool get isPrivateRoute => route.isPrivate;

  /// One attempt per request on every route, never the retry ladder below.
  /// For a caller with a hard deadline: the iOS background run has 25 s, and
  /// one Tor retry sequence alone waits about 65 s.
  final bool singleAttempt;

  // Over a private route, retry up to 5 attempts total (4 retries). Clearnet
  // gets 1, and so does a [singleAttempt] client.
  int get _maxAttempts => !singleAttempt && isPrivateRoute ? 5 : 1;

  // [route] is required, with no default: a caller that forgot it would
  // otherwise go out in the clear while a private route is selected. The
  // Dio sends no identifying headers, just Accept: JSON. Private routes get
  // the 60 s [privateRouteTimeout] instead of 20 s: Tor circuits take far
  // longer to establish than clearnet TCP.
  EsploraClient({
    required this.baseUrl,
    required this.route,
    this.singleAttempt = false,
  }) : _dio = _routedDio(route);

  /// Test seam: called with the interceptors of every client's Dio, so a test
  /// can add a request recorder (each attempt of a retry passes through it
  /// too). It can't replace that Dio or its adapter, so every request still
  /// goes out over the route. Ignored in release builds. Reset it in
  /// tearDown.
  @visibleForTesting
  static void Function(Interceptors interceptors, NetworkRoute route)?
      debugInterceptDio;

  static Dio _routedDio(NetworkRoute route) {
    final dio = buildRoutedJsonDio(route);
    if (!kReleaseMode) debugInterceptDio?.call(dio.interceptors, route);
    return dio;
  }

  bool _closed = false;

  /// The cancel tokens of the requests running now: each request gets its
  /// own, added before it starts and removed once it ends, so a long-lived
  /// client (Android Sentinel's cached one, the foreground provider's) keeps
  /// nothing of a finished request (R21). [close] cancels those still here,
  /// which aborts a request even while it is in the Dio's interceptors,
  /// where the forced close of the adapter doesn't reach.
  final _liveTokens = <CancelToken>{};

  /// How many requests hold a cancel token now.
  @visibleForTesting
  int get debugLiveCancelTokens => _liveTokens.length;

  /// Whether [close] has run. A closed client makes no request.
  bool get isClosed => _closed;

  /// Abandons every request in flight and refuses every later one with
  /// [RouteChangedException]. `esploraClientProvider` calls it when the
  /// route or the explorer changes, so a scan that started on the old route
  /// can't carry on over it (R-1). Nothing is retried, on either route.
  void close() {
    _closed = true;
    for (final token in _liveTokens.toList()) {
      token.cancel('the Esplora client was closed');
    }
    _dio.close(force: true);
  }

  /// A GET carrying its own cancel token, held in [_liveTokens] while it
  /// runs. After [close] it makes no request.
  Future<Response<T>> _get<T>(String url) async {
    _throwIfClosed();
    final token = CancelToken();
    _liveTokens.add(token);
    try {
      return await _dio.get<T>(url, cancelToken: token);
    } finally {
      _liveTokens.remove(token);
    }
  }

  void _throwIfClosed() {
    if (_closed) throw const RouteChangedException();
  }

  // ── Retry wrapper ─────────────────────────────────────────────────────────

  // Exponential back-off before each private-route retry, in seconds: retry
  // n waits entry n - 1. Tor circuit establishment after a rotation
  // typically takes 5–30 s; exponential gives the new circuit time to warm
  // up without hanging indefinitely on later attempts.
  static const _privateRouteBackoffSeconds = [5, 10, 20, 30];

  /// One back-off "second". Tests set it to [Duration.zero] so exhausting the
  /// private-route retries does not take 65 s of real time.
  @visibleForTesting
  static Duration debugRetryDelayUnit = const Duration(seconds: 1);

  /// Calls [fn] up to [_maxAttempts] times, retrying on transient Dio errors.
  /// Uses exponential back-off so a new Tor circuit has time to warm up.
  Future<T> _withRetry<T>(Future<T> Function() fn, String context) async {
    DioException? lastDioError;

    for (var attempt = 0; attempt < _maxAttempts; attempt++) {
      if (attempt > 0) {
        final delaySecs = _privateRouteBackoffSeconds[
            (attempt - 1).clamp(0, _privateRouteBackoffSeconds.length - 1)];
        if (kDebugMode) {
          debugPrint(
              '[Esplora] retry $attempt/${_maxAttempts - 1} ($context) — waiting ${delaySecs}s');
        }
        await Future.delayed(debugRetryDelayUnit * delaySecs);
      }
      try {
        return await fn();
      } on DioException catch (e) {
        // Closed: the request was abandoned (or, after the close, refused by
        // the closed Dio without a connection), not a network error to retry.
        _throwIfClosed();
        // A .onion explorer this route can't reach, refused on the device
        // before any lookup (routed_http): final, never retried. Retrying it
        // would only sit out the back-off, about 65 s per request (net R-1).
        if (e.error is OnionNeedsTorException) {
          throw const EsploraException(onionNeedsTorMessage);
        }
        if (!_isRetryable(e) || attempt == _maxAttempts - 1) {
          final detail = e.type == DioExceptionType.badResponse
              ? 'HTTP ${e.response?.statusCode ?? '?'}'
              : e.type.name;
          throw EsploraException(
            'Network error: $detail',
            responseBody: e.response?.data,
          );
        }
        lastDioError = e;
      }
    }

    // Unreachable, but satisfies the type system.
    throw EsploraException('Network error: ${lastDioError?.type.name ?? 'unknown'}');
  }

  // ── Public API ────────────────────────────────────────────────────────────

  /// Returns [AddressStats] for a single bech32 address.
  /// Throws [EsploraException] on network error or unexpected response.
  Future<AddressStats> fetchAddress(String address) async {
    try {
      final response = await _withRetry(
        () => _get<Map<String, dynamic>>('$baseUrl/address/$address'),
        'address',
      );

      final data = response.data!;
      final chainStats = data['chain_stats'] as Map<String, dynamic>;
      final mempoolStats = data['mempool_stats'] as Map<String, dynamic>;

      final chainTxCount = chainStats['tx_count'] as int? ?? 0;
      final mempoolTxCount = mempoolStats['tx_count'] as int? ?? 0;
      final txCount = chainTxCount + mempoolTxCount;
      final funded = (chainStats['funded_txo_sum'] as int? ?? 0) +
          (mempoolStats['funded_txo_sum'] as int? ?? 0);
      final spent = (chainStats['spent_txo_sum'] as int? ?? 0) +
          (mempoolStats['spent_txo_sum'] as int? ?? 0);

      return AddressStats(
        hasTransactions: txCount > 0,
        balanceSats: funded - spent,
        chainTxCount: chainTxCount,
        mempoolTxCount: mempoolTxCount,
      );
    } on EsploraException {
      rethrow;
    } on TypeError catch (_) {
      throw const EsploraException('Unexpected response format');
    }
  }

  /// Returns all unspent outputs for [address].
  /// Returns an empty list if the address has no UTXOs.
  /// Throws [EsploraException] on network error or unexpected response.
  Future<List<RawUtxo>> fetchUtxos(String address) async {
    try {
      final url = '$baseUrl/address/$address/utxo';
      if (kDebugMode) debugPrint('[Esplora] fetchUtxos GET (address redacted)');
      final response = await _withRetry(
        () => _get<List<dynamic>>(url),
        'utxo',
      );
      if (kDebugMode) {
        debugPrint('[Esplora] fetchUtxos ${response.statusCode} '
            'data=${response.data.runtimeType} len=${response.data?.length}');
      }
      return _parseUtxoList(response.data);
    } on EsploraException catch (e) {
      if (e.message.contains('HTTP 404')) {
        // Inspect the response body: Express/Node servers that don't have
        // the route configured return an HTML page like
        // "Cannot GET /api/v1/address/.../utxo" with a 404 status.
        // This is a misconfigured local mempool — tell the user rather than
        // silently returning an empty UTXO set.
        final body = e.responseBody?.toString() ?? '';
        if (body.contains('Cannot GET') ||
            body.trimLeft().startsWith('<!') ||
            body.trimLeft().startsWith('<html')) {
          throw const EsploraException(
            'Custom explorer doesn\'t support UTXO lookups '
            '(server returned an HTML error page). '
            'Switch to Blockstream or mempool.space for health checks.',
          );
        }

        // Plain 404 — either the address has no UTXOs, or the /api prefix
        // doesn't serve this endpoint. Try root as a one-shot fallback.
        final root = _rootBaseUrl;
        if (root != baseUrl) {
          final rootUrl = '$root/address/$address/utxo';
          if (kDebugMode) debugPrint('[Esplora] fetchUtxos 404 on primary, trying root fallback');
          try {
            final fallback = await _get<dynamic>(rootUrl);
            if (kDebugMode) {
              debugPrint('[Esplora] fetchUtxos root ${fallback.statusCode} '
                  'data=${fallback.data.runtimeType}');
            }
            if (fallback.data is List) {
              return _parseUtxoList(fallback.data);
            }
          } catch (fe) {
            if (kDebugMode) debugPrint('[Esplora] fetchUtxos root fallback failed: $fe');
          }
          _throwIfClosed();
        }
        return [];
      }
      rethrow;
    } on TypeError catch (_) {
      throw const EsploraException('Unexpected UTXO response format');
    }
  }

  List<RawUtxo> _parseUtxoList(List<dynamic>? data) {
    return (data ?? []).map((e) {
      final m = e as Map<String, dynamic>;
      final status = m['status'] as Map<String, dynamic>?;
      final confirmed = status?['confirmed'] as bool? ?? false;
      return RawUtxo(
        txid: m['txid'] as String,
        vout: m['vout'] as int,
        valueSats: m['value'] as int,
        blockHeight: confirmed ? (status?['block_height'] as int?) : null,
      );
    }).toList();
  }

  /// Returns the transaction identified by [txid], with input count and outputs.
  /// Throws [EsploraException] on network error or unexpected response.
  Future<RawTransaction> fetchTransaction(String txid) async {
    try {
      final response = await _withRetry(
        () => _get<Map<String, dynamic>>('$baseUrl/tx/$txid'),
        'tx',
      );
      final data = response.data!;
      final vin = data['vin'] as List<dynamic>;
      final vout = data['vout'] as List<dynamic>;
      final status = data['status'] as Map<String, dynamic>?;
      final confirmed = status?['confirmed'] as bool? ?? false;

      return RawTransaction(
        txid: txid,
        inputCount: vin.length,
        outputs: vout.map((e) {
          final o = e as Map<String, dynamic>;
          return RawTxOutput(
            address: o['scriptpubkey_address'] as String?,
            valueSats: o['value'] as int,
            scriptpubkeyType: o['scriptpubkey_type'] as String? ?? '',
          );
        }).toList(),
        blockHeight: confirmed ? (status?['block_height'] as int?) : null,
      );
    } on EsploraException {
      rethrow;
    } on TypeError catch (_) {
      throw const EsploraException('Unexpected transaction response format');
    }
  }

  /// Returns all unconfirmed transactions touching [address] in the mempool.
  /// Returns an empty list when no mempool transactions exist for this address.
  Future<List<MempoolTx>> fetchMempoolTxs(String address) async {
    if (_mempoolRouteMissing) {
      return _fetchTxsFiltered(address, confirmed: false);
    }
    try {
      final response = await _withRetry(
        () => _get<List<dynamic>>('$baseUrl/address/$address/txs/mempool'),
        'mempool-txs',
      );
      return _parseMempoolTxList(response.data);
    } on EsploraException catch (e) {
      if (!_isRouteMissing(e)) rethrow;
      final txs = await _fetchTxsFiltered(address, confirmed: false);
      // Remembered only once the fallback has answered, so a wrong prefix or
      // a down server doesn't switch the route off for good.
      _mempoolRouteMissing = true;
      return txs;
    } on TypeError catch (_) {
      throw const EsploraException('Unexpected mempool response format');
    }
  }

  /// Returns the newest confirmed transactions touching [address], newest
  /// first (Esplora pages 25 at a time; this is the first page). Parsed as
  /// [fetchMempoolTxs] parses its answer.
  Future<List<MempoolTx>> fetchRecentChainTxs(String address) async {
    if (_chainRouteMissing) {
      return _fetchTxsFiltered(address, confirmed: true);
    }
    try {
      final response = await _withRetry(
        () => _get<List<dynamic>>('$baseUrl/address/$address/txs/chain'),
        'chain-txs',
      );
      return _parseMempoolTxList(response.data);
    } on EsploraException catch (e) {
      if (!_isRouteMissing(e)) rethrow;
      final txs = await _fetchTxsFiltered(address, confirmed: true);
      _chainRouteMissing = true;
      return txs;
    } on TypeError catch (_) {
      throw const EsploraException('Unexpected chain response format');
    }
  }

  /// Some explorers answer `/address/:addr/txs` but not Esplora's
  /// `/txs/mempool` and `/txs/chain` routes: a self-hosted mempool.space
  /// backend (StartOS, for one) returns an HTML 404 for both. Once a 404
  /// says so, this client reads `/txs` instead (unconfirmed transactions
  /// first, then the newest confirmed ones) and keeps the ones whose
  /// `status.confirmed` is [confirmed]. Each route is remembered separately
  /// for the life of the client, so the extra request is made once.
  bool _mempoolRouteMissing = false;
  bool _chainRouteMissing = false;

  /// A 404 on `/txs/mempool` or `/txs/chain`: Esplora answers an address
  /// with no such transactions with 200 and `[]`, so a 404 means the route
  /// isn't served.
  static bool _isRouteMissing(EsploraException e) =>
      e.message.contains('HTTP 404');

  Future<List<MempoolTx>> _fetchTxsFiltered(
    String address, {
    required bool confirmed,
  }) async {
    try {
      final response = await _withRetry(
        () => _get<List<dynamic>>('$baseUrl/address/$address/txs'),
        'address-txs',
      );
      return _parseMempoolTxList(response.data, confirmed: confirmed);
    } on TypeError catch (_) {
      throw const EsploraException('Unexpected transactions response format');
    }
  }

  /// With [confirmed] set, keeps only the transactions whose
  /// `status.confirmed` equals it (a missing status counts as unconfirmed).
  List<MempoolTx> _parseMempoolTxList(List<dynamic>? data, {bool? confirmed}) {
    if (data == null) return [];
    final wanted = confirmed == null
        ? data
        : data.where((e) {
            final status = (e as Map<String, dynamic>)['status'];
            final isConfirmed =
                status is Map<String, dynamic> && status['confirmed'] == true;
            return isConfirmed == confirmed;
          });
    return wanted.map((e) {
      final tx = e as Map<String, dynamic>;
      final vin = tx['vin'] as List<dynamic>? ?? [];
      final vout = tx['vout'] as List<dynamic>? ?? [];
      return MempoolTx(
        txid: tx['txid'] as String,
        inputs: vin.map((i) {
          final prevout =
              ((i as Map<String, dynamic>)['prevout'] as Map<String, dynamic>?) ??
                  {};
          return (
            address: prevout['scriptpubkey_address'] as String?,
            sats: prevout['value'] as int? ?? 0,
          );
        }).toList(),
        outputs: vout.map((o) {
          final out = o as Map<String, dynamic>;
          return (
            address: out['scriptpubkey_address'] as String?,
            sats: out['value'] as int? ?? 0,
          );
        }).toList(),
      );
    }).toList();
  }
}
