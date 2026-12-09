// Health check (issue #15): did this request reach bitbag.app through Tor?
//
// Asked once per health check run when the route isn't Bag's built-in Tor
// (Direct or a usable proxy), so Tor provided by another app (an always-on
// VPN, a SOCKS proxy that is itself Tor) earns the Tor credit. The backend
// answers `{"tor": true}` or `{"tor": false}` from Cloudflare's view of the
// connection. The request carries nothing about the user: no query, no body,
// only the route's own default headers.

import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../core/constants/app_constants.dart';
import '../../models/network_route.dart';
import 'routed_http.dart';

/// The probe's one attempt is given this long, from start to answer.
const torExitProbeTimeout = Duration(seconds: 8);

/// Test seam: handed the interceptors of the probe's routed Dio, and its
/// route, so a test can record and answer the request; it can't replace the
/// Dio or its adapter. Ignored in release builds. Reset it in tearDown.
@visibleForTesting
void Function(Interceptors interceptors, NetworkRoute route)?
    debugInterceptTorExitProbeDio;

/// Whether bitbag.app saw this request arrive through Tor, asked over
/// [route] with the client every other request on that route uses. True
/// only for a 200 whose JSON has `"tor": true`; anything else (false, a
/// non-200, unreadable JSON, a missing or non-bool field, a timeout, any
/// error) is unknown and returns false, so it earns no credit. Single
/// attempt, closed afterwards. Never asked on [TorRoute] (built-in Tor is
/// credited without it) or [MisconfiguredProxyRoute] (which refuses every
/// request): both return false with no request.
Future<bool> probeTorExit(
  NetworkRoute route, {
  Duration timeout = torExitProbeTimeout,
}) async {
  if (route is TorRoute || route is MisconfiguredProxyRoute) return false;
  final dio = buildRoutedJsonDio(route);
  dio.options
    ..connectTimeout = timeout
    ..sendTimeout = timeout
    ..receiveTimeout = timeout;
  if (!kReleaseMode) debugInterceptTorExitProbeDio?.call(dio.interceptors, route);
  try {
    final response = await dio
        .get<Object?>('${AppConstants.bitbagApiBase}/tor')
        .timeout(timeout);
    if (response.statusCode != 200) return false;
    var body = response.data;
    if (body is String) body = jsonDecode(body);
    return body is Map && body['tor'] == true;
  } catch (_) {
    return false;
  } finally {
    dio.close(force: true);
  }
}
