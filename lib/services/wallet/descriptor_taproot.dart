part of 'wallet_engine.dart';

/// `tr(...)` descriptor parsing (BIP386, BIP387, BIP389): a key-path internal
/// key and an optional tree of `pk`, `multi_a` and `sortedmulti_a` leaves.
/// Everything else Taproot can express is refused by name. Messages never echo
/// the input, and nothing here logs a key, script or descriptor.

/// Where a user can vote for a kind of wallet Bag refuses (R-T12).
const kTaprootMiniscriptVoteUrl = 'https://bitbag.app/vote/taproot-miniscript';
const kMusigVoteUrl = 'https://bitbag.app/vote/musig2';

const _maxTapLeaves = 8;
const _maxTapKeysPerLeaf = 16;
const _maxTapTreeDepth = 128;

const _tapMalformed = 'Malformed Taproot script tree';
const _tapMiniscriptMessage =
    "Taproot miniscript wallets aren't supported yet — Bag reads tr() with "
    'pk, multi_a and sortedmulti_a script paths';
const _tapSingleAddressMessage =
    'This descriptor describes a single address, not a wallet — Bag needs '
    'extended public keys (xpub…/<0;1>/*)';

/// A key inside a `tr()` descriptor.
sealed class TapKeyRef {
  const TapKeyRef();
}

/// Index into [WalletDescriptor.keys] (the extended keys, in order of appearance).
final class TapRangedKey extends TapKeyRef {
  final int index;
  const TapRangedKey(this.index);
}

/// A key that is the same at every address index (x-only, 32 bytes).
final class TapFixedKey extends TapKeyRef {
  final Uint8List xOnlyKey;
  const TapFixedKey(this.xOnlyKey);
}

sealed class TapNode {
  const TapNode();
}

final class TapBranch extends TapNode {
  final TapNode left, right;
  const TapBranch(this.left, this.right);
}

final class TapPkLeaf extends TapNode {
  final TapKeyRef key;
  const TapPkLeaf(this.key);
}

final class TapMultiALeaf extends TapNode {
  final int threshold;
  final bool sorted;
  final List<TapKeyRef> keys;
  const TapMultiALeaf(this.threshold, this.sorted, this.keys);
}

final class TaprootSpec {
  final TapKeyRef internalKey;

  /// Null for `tr(KEY)`.
  final TapNode? tree;
  const TaprootSpec(this.internalKey, this.tree);

  /// 0 when [tree] is null.
  int get leafCount => tree == null ? 0 : _tapLeafCount(tree!);
}

int _tapLeafCount(TapNode n) => switch (n) {
      TapBranch() => _tapLeafCount(n.left) + _tapLeafCount(n.right),
      _ => 1,
    };

/// The private-key message when any private extended key sits in [input], else
/// null. The prefix must start a key: after `(`, `,`, `]` or the start.
String? _tapPrivateKeyError(String input) {
  for (final m in RegExp(r'(?:^|[(,\]=])([xyzYZ]prv)').allMatches(input)) {
    final e = _privateKeyPrefixError(m.group(1)!);
    if (e != null) return e.message;
  }
  return null;
}

/// Parses a checksum-stripped `tr(...)` into a [WalletDescriptor].
WalletDescriptor _parseTr(String input) {
  final args = _funcArgs(input, 'tr');
  final parts = _splitTapTop(args);
  final ranged = <DescriptorKey>[];

  final internal = _parseTapKey(parts.first, ranged, internal: true);
  TapNode? tree;
  if (parts.length > 2) throw const DescriptorException(_tapMalformed);
  if (parts.length == 2) tree = _parseTapTree(parts[1], ranged, 0);

  if (ranged.isEmpty) throw const DescriptorException(_tapSingleAddressMessage);
  _requireConsistentChains(ranged);

  final spec = TaprootSpec(internal, tree);
  if (spec.leafCount > _maxTapLeaves) {
    throw const DescriptorException(
        "Taproot descriptors with more than $_maxTapLeaves script paths "
        "aren't supported");
  }

  final single = tree is TapMultiALeaf ? tree : null;
  return WalletDescriptor(
    scriptType: DescriptorScriptType.p2tr,
    threshold: single?.threshold ?? 1,
    sorted: false,
    isMultisig: single != null,
    keys: ranged,
    taproot: spec,
  );
}

/// Splits at commas of bracket depth 0 (`(`, `[`, `<`, `{`). Unbalanced
/// brackets are malformed.
List<String> _splitTapTop(String s) {
  final out = <String>[];
  final buf = StringBuffer();
  var depth = 0;
  for (final ch in s.split('')) {
    switch (ch) {
      case '(' || '[' || '<' || '{':
        depth++;
        buf.write(ch);
      case ')' || ']' || '>' || '}':
        depth--;
        if (depth < 0) throw const DescriptorException(_tapMalformed);
        buf.write(ch);
      case ',':
        if (depth == 0) {
          out.add(buf.toString());
          buf.clear();
        } else {
          buf.write(ch);
        }
      default:
        buf.write(ch);
    }
  }
  if (depth != 0) throw const DescriptorException(_tapMalformed);
  out.add(buf.toString());
  return out;
}

TapNode _parseTapTree(String s, List<DescriptorKey> ranged, int depth) {
  if (depth > _maxTapTreeDepth) throw const DescriptorException(_tapMalformed);
  if (s.startsWith('{') && _closesAtEnd(s)) {
    final halves = _splitTapTop(s.substring(1, s.length - 1));
    if (halves.length != 2) throw const DescriptorException(_tapMalformed);
    final left = _parseTapTree(halves[0], ranged, depth + 1);
    final right = _parseTapTree(halves[1], ranged, depth + 1);
    return TapBranch(left, right);
  }
  return _parseTapLeaf(s, ranged);
}

/// True when the `{` at the start of [s] is closed by its last character.
bool _closesAtEnd(String s) {
  var depth = 0;
  for (var i = 0; i < s.length; i++) {
    final c = s[i];
    if (c == '(' || c == '[' || c == '<' || c == '{') depth++;
    if (c == ')' || c == ']' || c == '>' || c == '}') {
      depth--;
      if (depth == 0) return i == s.length - 1;
    }
  }
  return false;
}

/// True when the first `(` of [s] is closed by its last character.
bool _callClosesAtEnd(String s) {
  var depth = 0;
  for (var i = 0; i < s.length; i++) {
    final c = s[i];
    if (c == '(') depth++;
    if (c == ')') {
      depth--;
      if (depth == 0) return i == s.length - 1;
    }
  }
  return false;
}

TapNode _parseTapLeaf(String s, List<DescriptorKey> ranged) {
  if (s.isEmpty || _splitTapTop(s).length != 1) {
    throw const DescriptorException(_tapMalformed);
  }
  // A `{…}` tree followed by text, or a known leaf that isn't exactly one
  // balanced call, is malformed — not miniscript.
  if (s.startsWith('{')) throw const DescriptorException(_tapMalformed);
  for (final name in const ['pk', 'multi_a', 'sortedmulti_a']) {
    if (s.startsWith('$name(') && !(s.endsWith(')') && _callClosesAtEnd(s))) {
      throw const DescriptorException(_tapMalformed);
    }
  }
  if (_isFunc(s, 'pk')) {
    final args = _splitTapTop(_funcArgs(s, 'pk'));
    if (args.length != 1) throw const DescriptorException(_tapMalformed);
    return TapPkLeaf(_parseTapKey(args.single, ranged, internal: false));
  }
  for (final (name, sorted) in const [
    ('multi_a', false),
    ('sortedmulti_a', true),
  ]) {
    if (!_isFunc(s, name)) continue;
    final parts = _splitTapTop(_funcArgs(s, name));
    if (parts.length < 2) {
      throw const DescriptorException('Multisig descriptor has no keys');
    }
    final threshold = int.tryParse(parts.first);
    if (threshold == null) {
      throw const DescriptorException('Multisig threshold is not a number');
    }
    final count = parts.length - 1;
    if (threshold < 1 || threshold > count) {
      throw DescriptorException('Invalid threshold $threshold for $count keys');
    }
    if (count > _maxTapKeysPerLeaf) {
      throw const DescriptorException(
          'multi_a supports at most $_maxTapKeysPerLeaf keys per script path');
    }
    return TapMultiALeaf(threshold, sorted, [
      for (final k in parts.skip(1)) _parseTapKey(k, ranged, internal: false),
    ]);
  }
  if (_isFunc(s, 'multi') || _isFunc(s, 'sortedmulti')) {
    throw const DescriptorException(
        'Inside tr(...) use multi_a or sortedmulti_a, not multi or sortedmulti');
  }
  throw const DescriptorException(_tapMiniscriptMessage,
      voteUrl: kTaprootMiniscriptVoteUrl);
}

final _hex64 = RegExp(r'^[0-9a-fA-F]{64}$');
final _hex66 = RegExp(r'^0[23][0-9a-fA-F]{64}$');
final _hex130 = RegExp(r'^04[0-9a-fA-F]{128}$');

Uint8List _tapHexBytes(String h) => Uint8List.fromList([
      for (var i = 0; i < h.length; i += 2)
        int.parse(h.substring(i, i + 2), radix: 16)
    ]);

/// Parses one key of a `tr()` descriptor: an extended key (appended to
/// [ranged]) or a fixed x-only key.
TapKeyRef _parseTapKey(String raw, List<DescriptorKey> ranged,
    {required bool internal}) {
  var expr = raw;
  if (expr.startsWith('[')) {
    final close = expr.indexOf(']');
    if (close < 0) {
      throw const DescriptorException('Malformed key origin in descriptor');
    }
    expr = expr.substring(close + 1);
  }
  if (expr.isEmpty) {
    throw const DescriptorException('Descriptor contains an empty key');
  }

  if (expr.startsWith('r=')) {
    final value = expr.substring(2);
    if (value == '@') {
      throw const DescriptorException(
          'This template leaves the internal key to the signing device '
          "(r=@). Export the wallet's full descriptor from the device or "
          'coordinator instead.');
    }
    if (!internal) {
      throw const DescriptorException(
          'r= is only valid as the internal key of tr(...)');
    }
    if (!_hex64.hasMatch(value)) {
      throw const DescriptorException('Malformed r= value in descriptor');
    }
    return TapFixedKey(taprootUnspendableKey(_tapHexBytes(value)));
  }

  if (_hex64.hasMatch(expr)) {
    final x = _tapHexBytes(expr);
    taprootOutputKey(x); // refuses an x that is not on the curve
    return TapFixedKey(x);
  }
  if (_hex66.hasMatch(expr)) {
    final bytes = _tapHexBytes(expr);
    try {
      _validateSecp256k1Point(bytes);
    } on ZpubException catch (e) {
      throw DescriptorException(e.message);
    }
    return TapFixedKey(xOnly(bytes));
  }
  if (_hex130.hasMatch(expr)) {
    throw const DescriptorException(
        'Uncompressed public keys are not valid in a Taproot descriptor');
  }

  // Without a wildcard path (none, or an empty one), Core reads an extended key as one fixed address; Bag
  // would otherwise derive a whole wallet from it.
  if (RegExp(r'^[xyzYZ]pub').hasMatch(expr) && !expr.endsWith('/*')) {
    throw const DescriptorException(
        'Descriptor must end in a wildcard path (…/*)');
  }

  ranged.add(_parseKeyExpression(raw));
  return TapRangedKey(ranged.length - 1);
}

/// Chain-independent identity of a `tr()` wallet, so a receive half and a
/// change half of one export compare equal.
String _tapStructureId(WalletDescriptor d) {
  final spec = d.taproot!;
  String key(TapKeyRef k) => switch (k) {
        TapFixedKey() => 'x:${_hex(k.xOnlyKey)}',
        TapRangedKey() => () {
            final dk = d.keys[k.index].key;
            return '${_hex(dk.publicKey)}:${_hex(dk.chainCode)}';
          }(),
      };
  String node(TapNode n) => switch (n) {
        TapBranch() => '{${node(n.left)},${node(n.right)}}',
        TapPkLeaf() => 'pk(${key(n.key)})',
        TapMultiALeaf() => () {
            final ids = n.keys.map(key).toList();
            if (n.sorted) ids.sort();
            final name = n.sorted ? 'sortedmulti_a' : 'multi_a';
            return '$name(${n.threshold},${ids.join(',')})';
          }(),
      };
  final tree = spec.tree;
  return tree == null
      ? 'tr(${key(spec.internalKey)})'
      : 'tr(${key(spec.internalKey)},${node(tree)})';
}
