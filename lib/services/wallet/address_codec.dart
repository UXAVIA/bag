part of 'wallet_engine.dart';

/// Thrown for a refused address or address list. A DescriptorException, so
/// every existing catch site that shows a wallet error handles it.
final class AddressException extends DescriptorException {
  const AddressException(super.message);
}

const maxAddressesPerWallet = 50;

const _addrInvalid = 'That is not a valid Bitcoin address — check for a typo';
const _addrTestnet = 'That is a testnet address — Bag watches mainnet only';
const _addrUnsupported = "That address type isn't supported yet";

/// The canonical form of a mainnet address: Base58 as given, bech32 lower-case.
String parseBitcoinAddress(String raw) {
  final s = raw.trim();
  // Printable ASCII only, checked before any case folding: U+212A (Kelvin
  // sign) lower-cases to a plain `k`, which would let a look-alike through.
  if (s.codeUnits.any((c) => c < 0x21 || c > 0x7e)) {
    throw const AddressException(_addrInvalid);
  }
  final lower = s.toLowerCase();
  if (lower.startsWith('bc1') ||
      lower.startsWith('tb1') ||
      lower.startsWith('bcrt1')) {
    return _parseSegwitAddress(s);
  }
  return _parseBase58Address(s);
}

/// True when [token] Base58Check-decodes to a WIF private key: version 0x80,
/// a 32-byte key, with or without the 0x01 compressed-key marker.
bool isWifPrivateKey(String token) {
  try {
    final p = _base58CheckDecode(token);
    return p.isNotEmpty &&
        p[0] == 0x80 &&
        (p.length == 33 || (p.length == 34 && p[33] == 0x01));
  } on FormatException {
    return false;
  }
}

String _parseBase58Address(String s) {
  final Uint8List payload;
  try {
    payload = _base58CheckDecode(s);
  } on FormatException {
    throw const AddressException(_addrInvalid);
  }
  if (payload.length != 21) throw const AddressException(_addrInvalid);
  switch (payload[0]) {
    case 0x00:
    case 0x05:
      return s;
    case 0x6f:
    case 0xc4:
      throw const AddressException(_addrTestnet);
    default:
      throw const AddressException(_addrInvalid);
  }
}

String _parseSegwitAddress(String s) {
  if (s != s.toLowerCase() && s != s.toUpperCase()) {
    throw const AddressException(_addrInvalid);
  }
  final a = s.toLowerCase();
  final sep = a.lastIndexOf('1');
  // hrp (non-empty), then version + at least the 6 checksum characters.
  if (sep < 1 || a.length - sep - 1 < 7 || a.length > 90) {
    throw const AddressException(_addrInvalid);
  }
  final hrp = a.substring(0, sep);
  final data = <int>[];
  for (final c in a.substring(sep + 1).split('')) {
    final v = _bech32Charset.indexOf(c);
    if (v < 0) throw const AddressException(_addrInvalid);
    data.add(v);
  }
  if (hrp != 'bc' && hrp != 'tb' && hrp != 'bcrt') {
    throw const AddressException(_addrInvalid);
  }
  final pm = _bech32Polymod([..._hrpExpand(hrp), ...data]);
  if (pm != 1 && pm != _bech32mConstant) {
    throw const AddressException(_addrInvalid);
  }
  final version = data[0];
  if (version > 16 || (version == 0) != (pm == 1)) {
    throw const AddressException(_addrInvalid);
  }
  final program = _fiveToEight(data.sublist(1, data.length - 6));
  if (program == null || program.length < 2 || program.length > 40) {
    throw const AddressException(_addrInvalid);
  }
  // BIP141: a version 0 program is 20 or 32 bytes, anything else is invalid.
  if (version == 0 && program.length != 20 && program.length != 32) {
    throw const AddressException(_addrInvalid);
  }
  if (hrp != 'bc') throw const AddressException(_addrTestnet);
  if (version != 0 && !(version == 1 && program.length == 32)) {
    throw const AddressException(_addrUnsupported);
  }
  return a;
}

/// 5 -> 8 bit conversion; null for more than 4 padding bits or non-zero padding.
Uint8List? _fiveToEight(List<int> data) {
  var acc = 0, bits = 0;
  final out = <int>[];
  for (final v in data) {
    acc = (acc << 5) | v;
    bits += 5;
    while (bits >= 8) {
      bits -= 8;
      out.add((acc >> bits) & 0xff);
    }
    acc &= (1 << bits) - 1;
  }
  if (bits >= 5 || acc != 0) return null;
  return Uint8List.fromList(out);
}

/// Splits on whitespace, commas and semicolons; validates each; keeps the
/// first of any duplicate. At least 1 and at most [maxAddressesPerWallet].
List<String> parseAddressList(String raw) {
  final tokens = raw
      .split(RegExp(r'[\s,;]+'))
      .where((t) => t.isNotEmpty)
      .toList();
  if (tokens.isEmpty) throw const AddressException('Enter a Bitcoin address');
  final out = <String>[];
  final seen = <String>{};
  for (var i = 0; i < tokens.length; i++) {
    final String addr;
    try {
      addr = parseBitcoinAddress(tokens[i]);
    } on AddressException catch (e) {
      throw AddressException(
        tokens.length > 1 ? 'Address ${i + 1}: ${e.message}' : e.message,
      );
    }
    if (seen.add(addr)) out.add(addr);
  }
  if (out.length > maxAddressesPerWallet) {
    throw const AddressException(
      'An address wallet holds at most $maxAddressesPerWallet addresses — split them into several wallets',
    );
  }
  return out;
}

/// "1 address" / "N addresses".
String addressListSummary(int count) =>
    count == 1 ? '1 address' : '$count addresses';
