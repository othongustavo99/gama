import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gama/models/message.dart';
import 'package:gama/services/ollama_service.dart';
import 'package:gama/services/settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _LoopbackHttp extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'stream e cancelamento enviam os dois IDs e exigem confirmação',
    () async {
      SharedPreferences.setMockInitialValues({});
      await SettingsService.instance.init();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      await SettingsService.instance.setBaseUrl(
        'http://127.0.0.1:${server.port}',
      );
      final requests = <Map<String, dynamic>>[];
      final cancellations = <Uri>[];
      server.listen((request) async {
        if (request.uri.path == '/chat') {
          final raw = await utf8.decoder.bind(request).join();
          requests.add(jsonDecode(raw) as Map<String, dynamic>);
          request.response.writeln('{"message":{"content":"Oi"},"done":true}');
        } else {
          cancellations.add(request.uri);
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({'ok': cancellations.length == 2}));
        }
        await request.response.close();
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        final api = OllamaService();
        for (final attempt in ['first', 'first', 'second']) {
          final events = await api
              .chatStream(
                messages: [
                  Message(
                    id: 'p',
                    role: 'user',
                    content: 'Oi',
                    conversationId: 'chat',
                  ),
                ],
                featurePreferences: const {},
                assistantMessageId: 'reply',
                generationAttemptId: attempt,
              )
              .toList();
          expect(events.last.done, isTrue);
        }
        expect(
          await api.cancelChatGeneration('reply', attemptId: 'first'),
          isFalse,
        );
        expect(
          await api.cancelChatGeneration('reply', attemptId: 'second'),
          isTrue,
        );
      }, _LoopbackHttp());
      expect(
        requests.map((r) => r['assistant_message_id']),
        everyElement('reply'),
      );
      expect(requests.map((r) => r['generation_attempt_id']), [
        'first',
        'first',
        'second',
      ]);
      expect(
        cancellations.map((uri) => uri.path),
        everyElement('/chat/cancel/reply'),
      );
      expect(
        cancellations.map(
          (uri) => uri.queryParameters['generation_attempt_id'],
        ),
        ['first', 'second'],
      );
    },
  );

  test('diferencia erro terminal do provedor e queda de conexão', () async {
    Future<void> check(String line, bool finished) async {
      final bytes = Stream.value(utf8.encode(line));
      await expectLater(
        OllamaService().decodeNdjson(bytes).drain<void>(),
        throwsA(
          isA<ChatApiException>().having(
            (e) => e.attemptFinished,
            'tentativa concluída',
            finished,
          ),
        ),
      );
    }

    await check('{"error":"Modelo indisponível","done":true}', true);
    await check('{"message":{"content":"parcial"},"done":false}', false);
  });
}
