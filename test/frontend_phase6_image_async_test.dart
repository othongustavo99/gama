import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gama/core/gama_colors.dart';
import 'package:gama/widgets/message_content.dart';

import 'support/pump_until_visible.dart';

Widget _testApp(Widget child) => MaterialApp(
  theme: ThemeData(extensions: [GamaPalette.dark()]),
  home: Scaffold(body: SingleChildScrollView(child: child)),
);

void main() {
  testWidgets('imagem indisponível não bloqueia o primeiro frame', (tester) async {
    await tester.pumpWidget(_testApp(const MessageContentView(
      content: 'Resultado final',
      isUser: false,
      additionalImages: [
        GeneratedImageData(
          mime: 'image/png',
          filePath: '/arquivo-inexistente-gama-phase6/ausente.png',
        ),
      ],
    )));
    expect(find.text('Resultado final'), findsOneWidget);
    expect(find.text('Carregando imagem…'), findsOneWidget);
    // A checagem de disco é assíncrona, sem File.existsSync na montagem.
    await pumpUntilVisible(tester, find.text('[imagem indisponível]'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('trocar o caminho de arquivo reinicia a verificação', (tester) async {
    const missing = GeneratedImageData(
      mime: 'image/png',
      filePath: '/arquivo-inexistente-gama-phase6/primeiro.png',
    );
    const second = GeneratedImageData(
      mime: 'image/png',
      filePath: '/arquivo-inexistente-gama-phase6/segundo.png',
    );
    await tester.pumpWidget(_testApp(const MessageContentView(
      content: '', isUser: false, additionalImages: [missing],
    )));
    await pumpUntilVisible(tester, find.text('[imagem indisponível]'));
    await tester.pumpWidget(_testApp(const MessageContentView(
      content: '', isUser: false, additionalImages: [second],
    )));
    expect(find.text('Carregando imagem…'), findsOneWidget);
    await pumpUntilVisible(tester, find.text('[imagem indisponível]'));
    expect(tester.takeException(), isNull);
  });
}
