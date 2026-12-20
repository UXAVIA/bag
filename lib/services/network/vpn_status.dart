import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Whether [name] is a tunnel interface, as a VPN app brings up: Android's
/// VpnService makes `tun<n>`; `ppp`, `ipsec` and `wg` are the platform's
/// and kernel WireGuard's.
bool isVpnInterfaceName(String name) =>
    RegExp(r'^(tun|ppp|ipsec|wg)\d+$', caseSensitive: false).hasMatch(name);

/// Whether a VPN is up on this device, from its interface names. Android
/// only (iOS keeps `utun` interfaces of its own, so their presence says
/// nothing); false elsewhere and when the list can't be read. It can't say
/// whether the VPN carries Bag's traffic, or whose it is: a hint for the
/// Tor card while Tor can't connect, never a gate. No request is made.
Future<bool> vpnInterfaceUp() async {
  if (!Platform.isAndroid) return false;
  try {
    final interfaces = await NetworkInterface.list(
      includeLoopback: false,
      includeLinkLocal: true,
    );
    return interfaces.any((i) => isVpnInterfaceName(i.name));
  } catch (_) {
    return false;
  }
}

/// [vpnInterfaceUp], read again each time something starts watching it.
final vpnActiveProvider = FutureProvider.autoDispose<bool>(
  (ref) => vpnInterfaceUp(),
);
