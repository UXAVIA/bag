// Whether a VPN is up on the device, from its network interface names: the
// Tor card says so while Bag's own Tor can't connect (another app's Tor VPN
// around Bag's Tor stopped every request for four days in December 2026).
import 'package:bag/services/network/vpn_status.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('tunnel interfaces count as a VPN', () {
    for (final name in ['tun0', 'tun1', 'ppp0', 'ipsec0', 'wg0', 'TUN0']) {
      expect(isVpnInterfaceName(name), isTrue, reason: name);
    }
  });

  test('ordinary interfaces do not', () {
    for (final name in [
      'wlan0',
      'rmnet_data0',
      'lo',
      'eth0',
      'dummy0',
      'p2p0',
      'swlan0',
      'tunnel',
      '',
    ]) {
      expect(isVpnInterfaceName(name), isFalse, reason: name);
    }
  });

  test('off Android the check answers false without looking', () async {
    // The host VM running this test is not Android.
    expect(await vpnInterfaceUp(), isFalse);
  });
}
