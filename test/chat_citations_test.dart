import 'package:flutter_test/flutter_test.dart';
import 'package:gama/models/message.dart';
import 'package:gama/utils/chat_citations.dart';

void main() {
  const sources = [
    {'source_id': 1, 'url': 'https://example.test/coral'},
    {'source_id': 2, 'url': 'https://example.test/jade'},
  ];

  test('mantém os destinos depois de recuperar e trocar a versão', () {
    final message = Message(
      id: 'reply',
      role: 'assistant',
      conversationId: 'chat',
      content: 'Coral [1], Jade [2].',
    )..sources = sources;
    message.beginNewVariant(initialContent: 'Jade [1]');
    message.sources = [
      {'source_id': 1, 'url': 'https://example.test/jade'},
    ];
    final restored = Message(
      id: message.id,
      role: message.role,
      conversationId: message.conversationId,
      content: message.content,
      variants: message.variants,
      selectedVariantIndex: message.selectedVariantIndex,
      variantMetadata: message.variantMetadata,
      sourcesJson: message.sourcesJson,
    );
    expect(
      chatCitationMarkdown(restored.content, restored.sources),
      'Jade [1](https://example.test/jade)',
    );
    restored.selectVariant(0);
    expect(
      chatCitationMarkdown(
        restored.content,
        restored.sources.reversed.toList(),
      ),
      'Coral [1](https://example.test/coral), Jade [2](https://example.test/jade).',
    );
  });

  test('preserva código completo e parcial, links prontos e marcadores desconhecidos', () {
    const text =
        'Texto [1]. `a[2]` e [2](https://example.test/jade) [7]\n'
        '```dart\nfinal a = [1];\n```\nOutra [2].\n~~~\n[1]';
    final expected = text
        .replaceFirst('Texto [1]', 'Texto [1](https://example.test/coral)')
        .replaceFirst('Outra [2]', 'Outra [2](https://example.test/jade)');
    expect(chatCitationMarkdown(text, sources), expected);
    expect(chatCitationMarkdown(expected, sources), expected);
  });

  test('histórico antigo preserva os índices mesmo com uma URL inválida', () {
    expect(
      chatCitationMarkdown('[1] [2] [3]', [
        {'url': 'file:///caminho'},
        {'link': 'https://example.test/b'},
        {'url': 'https:///sem-host'},
      ]),
      '[1] [2](https://example.test/b) [3]',
    );
  });
}
