/// Explorers that answer `/address/:addr/txs` but not Esplora's
/// `/txs/mempool` and `/txs/chain` (a self-hosted mempool.space backend, as
/// on StartOS, answers both with an HTML 404). The client falls back to
/// `/txs`, filtered by `status.confirmed`, once a 404 says the route is
/// missing, and remembers that for the life of the client.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:bag/models/network_route.dart';
import 'package:bag/services/wallet/esplora_client.dart';

/// A loopback explorer: JSON for the paths in [answers], an HTML 404 (the
/// Express page of a backend without the route) for any other. Records every
/// path asked for.
class _Explorer {
  _Explorer._(this._server, this.answers) {
    _server.listen((request) {
      paths.add(request.uri.path);
      final answer = answers[request.uri.path];
      if (answer == null) {
        request.response
          ..statusCode = HttpStatus.notFound
          ..headers.contentType = ContentType.html
          ..write('<!DOCTYPE html><html><body>Cannot GET</body></html>');
      } else {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(answer));
      }
      request.response.close();
    });
  }

  final HttpServer _server;
  final Map<String, Object?> answers;
  final paths = <String>[];

  String get baseUrl => 'http://127.0.0.1:${_server.port}/api';

  static Future<_Explorer> start(Map<String, Object?> answers) async {
    final explorer = _Explorer._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      answers,
    );
    addTearDown(() => explorer._server.close(force: true));
    return explorer;
  }
}

Map<String, Object?> _tx(String txid, {required bool confirmed}) => {
      'txid': txid,
      'status': {'confirmed': confirmed},
      'vin': [
        {
          'prevout': {'scriptpubkey_address': 'bc1qsender', 'value': 70000},
        },
      ],
      'vout': [
        {'scriptpubkey_address': 'bc1qmine', 'value': 50000},
        {'scriptpubkey_address': 'bc1qchange', 'value': 19000},
      ],
    };

void main() {
  setUp(() => HttpOverrides.global = null);

  EsploraClient client(String baseUrl) {
    final c = EsploraClient(baseUrl: baseUrl, route: const DirectRoute());
    addTearDown(c.close);
    return c;
  }

  const txsPath = '/api/address/bc1qmine/txs';
  const mempoolPath = '/api/address/bc1qmine/txs/mempool';
  const chainPath = '/api/address/bc1qmine/txs/chain';

  final mixed = [
    _tx('pending1', confirmed: false),
    _tx('pending2', confirmed: false),
    _tx('done1', confirmed: true),
    _tx('done2', confirmed: true),
  ];

  group('mempool', () {
    test('a 404 falls back to /txs and keeps only the unconfirmed ones',
        () async {
      final explorer = await _Explorer.start({txsPath: mixed});
      final c = client(explorer.baseUrl);

      final txs = await c.fetchMempoolTxs('bc1qmine');

      expect(txs.map((t) => t.txid), ['pending1', 'pending2']);
      // The net-effect inputs are the same as the real route would give.
      expect(txs.first.inputs, [(address: 'bc1qsender', sats: 70000)]);
      expect(txs.first.outputs, [
        (address: 'bc1qmine', sats: 50000),
        (address: 'bc1qchange', sats: 19000),
      ]);
      expect(explorer.paths, [mempoolPath, txsPath]);
    });

    test('the missing route is asked once, then remembered', () async {
      final explorer = await _Explorer.start({txsPath: mixed});
      final c = client(explorer.baseUrl);

      await c.fetchMempoolTxs('bc1qmine');
      await c.fetchMempoolTxs('bc1qmine');
      await c.fetchMempoolTxs('bc1qmine');

      expect(explorer.paths, [mempoolPath, txsPath, txsPath, txsPath]);
    });

    test('an address with nothing pending is an empty list', () async {
      final explorer = await _Explorer.start({
        txsPath: [_tx('done1', confirmed: true)],
      });

      expect(await client(explorer.baseUrl).fetchMempoolTxs('bc1qmine'),
          isEmpty);
    });

    test('a server that has the route never touches /txs', () async {
      final explorer = await _Explorer.start({
        mempoolPath: [_tx('pending1', confirmed: false)],
        txsPath: mixed,
      });
      final c = client(explorer.baseUrl);

      final txs = await c.fetchMempoolTxs('bc1qmine');

      expect(txs.map((t) => t.txid), ['pending1']);
      expect(explorer.paths, [mempoolPath]);
    });

    test('when /txs fails too, the call fails and nothing is remembered',
        () async {
      final explorer = await _Explorer.start({});
      final c = client(explorer.baseUrl);

      await expectLater(
        c.fetchMempoolTxs('bc1qmine'),
        throwsA(isA<EsploraException>()),
      );
      await expectLater(
        c.fetchMempoolTxs('bc1qmine'),
        throwsA(isA<EsploraException>()),
      );

      // Each call still tried the real route first.
      expect(explorer.paths, [mempoolPath, txsPath, mempoolPath, txsPath]);
    });

    test('a malformed /txs answer is an EsploraException', () async {
      final explorer = await _Explorer.start({
        txsPath: [42],
      });

      await expectLater(
        client(explorer.baseUrl).fetchMempoolTxs('bc1qmine'),
        throwsA(isA<EsploraException>()),
      );
    });
  });

  group('recent chain txs', () {
    test('a 404 falls back to /txs and keeps only the confirmed ones',
        () async {
      final explorer = await _Explorer.start({txsPath: mixed});
      final c = client(explorer.baseUrl);

      final txs = await c.fetchRecentChainTxs('bc1qmine');

      expect(txs.map((t) => t.txid), ['done1', 'done2']);
      expect(explorer.paths, [chainPath, txsPath]);
    });

    test('the two routes are remembered separately', () async {
      final explorer = await _Explorer.start({
        txsPath: mixed,
        chainPath: [_tx('done1', confirmed: true)],
      });
      final c = client(explorer.baseUrl);

      // The chain route exists, the mempool one doesn't.
      expect((await c.fetchRecentChainTxs('bc1qmine')).map((t) => t.txid),
          ['done1']);
      expect((await c.fetchMempoolTxs('bc1qmine')).map((t) => t.txid),
          ['pending1', 'pending2']);
      expect((await c.fetchMempoolTxs('bc1qmine')).length, 2);
      expect((await c.fetchRecentChainTxs('bc1qmine')).map((t) => t.txid),
          ['done1']);

      expect(explorer.paths, [
        chainPath,
        mempoolPath,
        txsPath,
        txsPath,
        chainPath,
      ]);
    });
  });
}
