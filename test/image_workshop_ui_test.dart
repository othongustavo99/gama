import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gama/models/oficina_kind.dart';
import 'package:gama/services/settings_service.dart';
import 'package:gama/widgets/chat_composer.dart';
import 'package:gama/widgets/message_content.dart';

void main() {
  testWidgets(
    'Imagem oferece Auto, cinco proporções e estilos; aplica seleções',
    (tester) async {
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      var ratio = 'Auto';
      var style = 'Automático';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => ChatComposer(
                controller: controller,
                isLoading: false,
                isListening: false,
                mode: GamaMode.conversar,
                onAttach: () {},
                onToggleListen: () {},
                onSend: () {},
                onSpeakSend: () {},
                onModeChanged: (_) {},
                oficinaKind: OficinaKind.imagem,
                imageAspectRatio: ratio,
                imageStyle: style,
                onImageAspectRatioChanged: (value) =>
                    setState(() => ratio = value),
                onImageStyleChanged: (value) => setState(() => style = value),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Auto · Automático'));
      await tester.pumpAndSettle();
      for (final value in ['Auto', '1:1', '16:9', '9:16', '4:3', '3:4']) {
        expect(find.text(value), findsOneWidget);
      }
      await tester.tap(find.text('3:4'));
      await tester.ensureVisible(find.text('Aquarela'));
      await tester.tap(find.text('Aquarela'));
      await tester.ensureVisible(find.text('Aplicar ajustes'));
      await tester.tap(find.text('Aplicar ajustes'));
      await tester.pumpAndSettle();
      expect(ratio, '3:4');
      expect(style, 'Aquarela');
      expect(find.text('3:4 · Aquarela'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Thumbnail limita decode e abre Hero com zoom', (tester) async {
    // A valid 1x1 PNG; no files or external services are needed.
    const png =
        'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAO0lEQVR4nO3RQREAMAjEwKNCqqnq0FsJ4cMvK+CYCXVfZ9NZXY8HBvwBMhEyETIRMhEyETIRMhEyUcgH3uMBRD9xNUAAAAAASUVORK5CYII=';
    expect(base64Decode(png), isNotEmpty);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: MessageContentView(
            content: '[gama_image]\nmime:image/png\ndata:$png\n[/gama_image]',
            isUser: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Hero), findsOneWidget);
    final image = tester.widget<Image>(find.byType(Image).first);
    expect(image.image, isA<ResizeImage>());
    await tester.runAsync(
      () =>
          precacheImage(image.image, tester.element(find.byType(Image).first)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Abrir imagem em tela cheia'));
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsOneWidget);
    await tester.tap(find.byTooltip('Fechar'));
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
