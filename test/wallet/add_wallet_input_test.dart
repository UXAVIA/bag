import 'package:flutter_test/flutter_test.dart';

import 'package:bag/widgets/wallet_section.dart';

void main() {
  test('a zpub stays a zpub',
      () => expect(classifyZpubTabInput('  zpub6rFR7y4Q2AijBEq…  '), ZpubTabInput.zpub));

  test('a descriptor pasted in the zpub tab is routed to the descriptor path', () {
    expect(classifyZpubTabInput('tr(xpub6Bg…/<0;1>/*)#abcdefgh'),
        ZpubTabInput.descriptor);
    expect(classifyZpubTabInput('External: wsh(sortedmulti(2,xpub…/0/*))'),
        ZpubTabInput.descriptor);
  });

  test('a bare xpub gets the wrap-it hint', () {
    for (final p in ['xpub6Bg…', 'ypub6X…', 'Ypub6j…', 'Zpub74…', ' XPUB6…']) {
      expect(classifyZpubTabInput(p), ZpubTabInput.bareXpub, reason: p);
    }
    expect(kBareXpubHint, contains('tr(xpub…/<0;1>/*)'));
  });

  test('anything else is left to the zpub parser',
      () => expect(classifyZpubTabInput('hello'), ZpubTabInput.zpub));

  test('an unfinished descriptor is still a descriptor',
      () => expect(classifyZpubTabInput('zpub6rFR7y4Q2AijBEq('), ZpubTabInput.descriptor));

  test('a bare xpub with a trailing space is still a bare xpub',
      () => expect(classifyZpubTabInput('xpub6BgBgsespWvERF3LHQu6CnqdvfEvtMcQjYrcRzx53QJjSxarj2afYWcLteoGVky7D3UKDP9QyrLprQ3VCECoY49yfdDEHGCtMMj92pReUsQ '),
          ZpubTabInput.bareXpub));

  test('a refusal from the zpub tab carries the re-paste hint',
      () => expect(descriptorErrorFromZpubTab('X'),
          'X\n\nPasted a whole export? Paste it again here — this field keeps its lines.'));
}
