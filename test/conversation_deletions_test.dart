import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gama/models/conversation.dart';
import 'package:gama/models/message.dart';
import 'package:gama/services/conversation_service.dart';
import 'package:gama/services/conversation_sync_service.dart';
import 'package:gama/services/identity_service.dart';
import 'package:gama/services/settings_service.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final local = ConversationService.instance;
  late Directory temp;

  Future<void> login(String owner) async {
    await IdentityService.instance.setSession(
      userId: 'google_$owner',
      displayName: owner,
      provider: 'google',
    );
    await local.activateForCurrentIdentity();
  }

  Future<void> seed(String id) async {
    final now = DateTime.utc(2026);
    await local.applyRemoteConversation(
      id: id,
      title: id,
      isPinned: false,
      createdAt: now,
      updatedAt: now,
      messages: [
        Message(
          id: 'm-$id',
          role: 'user',
          content: 'Teste',
          conversationId: id,
        ),
      ],
    );
  }

  ConversationSyncService server(
    FutureOr<(int, Object)> Function(RequestOptions) handle,
  ) {
    final dio = Dio();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (request, handler) async {
          final (status, data) = await handle(request);
          handler.resolve(
            Response(requestOptions: request, statusCode: status, data: data),
          );
        },
      ),
    );
    return ConversationSyncService.withClient(dio, () async => true);
  }

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('gama-delete-test');
    Hive.init(temp.path);
    Hive.registerAdapter(MessageAdapter());
    Hive.registerAdapter(ConversationAdapter());
    await IdentityService.instance.init();
    await SettingsService.instance.init();
    await SettingsService.instance.setBaseUrl('http://127.0.0.1:1');
  });
  tearDownAll(() async {
    await Hive.close();
    await temp.delete(recursive: true);
  });

  test('Hive reabre versões iguais com metadados próprios e descarta a versão vazia', () async {
    var box = await Hive.openBox<Message>('variantes-persistidas');
    final msg = Message(
      id: 'm',
      role: 'assistant',
      conversationId: 'c',
      content: 'Resposta',
      variants: ['Texto antigo', 'Resposta'],
      selectedVariantIndex: 1,
      isTruncated: true,
    );
    msg.sources = [
      {'title': 'Original'},
    ];
    msg.beginNewVariant(initialContent: 'Resposta');
    expect(msg.sources, isEmpty);
    expect(msg.isTruncated, isFalse);
    msg.artifacts = [
      {'filename': 'nova.pdf'},
    ];
    await box.put('m', msg);
    await box.close();
    box = await Hive.openBox<Message>('variantes-persistidas');
    final saved = box.get('m')!;
    expect(saved.artifacts.single['filename'], 'nova.pdf');
    saved.beginNewVariant();
    saved.discardCurrentVariant();
    expect(saved.artifacts.single['filename'], 'nova.pdf');
    saved.selectVariant(1);
    expect(saved.sources.single['title'], 'Original');
    expect(saved.isTruncated, isTrue);
    expect(saved.artifacts, isEmpty);
    saved.selectVariant(0);
    expect(saved.sources, isEmpty);
    expect(saved.artifacts, isEmpty);
    expect(saved.isTruncated, isFalse);
    await box.close();
  });

  test(
    'reabertura consulta a tentativa e recupera a resposta uma única vez',
    () async {
      await login('retomada');
      await seed('conversa');
      var calls = 0;
      (int, Object) handle(RequestOptions req) {
        expect(req.method, 'GET');
        expect(req.path, '/jobs/attempts/tentativa');
        calls++;
        return (
          200,
          {
            'job': {
              'attempt_id': 'tentativa',
              'message_id': 'resposta',
              'conversation_id': 'conversa',
              'status': 'completed',
            },
            'result': {
              'generationAttemptId': 'tentativa',
              'id': 'resposta',
              'role': 'assistant',
              'conversationId': 'conversa',
              'content': 'Texto completo',
              'isTruncated': true,
              'sourcesJson': '[{"title":"Fonte"}]',
              'variants': ['Versão anterior', 'Texto completo'],
              'variantMetadata': [
                {'artifactsJson': '[{"filename":"anterior.pdf"}]'},
                {'sourcesJson': '[{"title":"Fonte"}]', 'isTruncated': true},
              ],
              'selectedVariantIndex': 1,
            },
          },
        );
      }

      final first = server(handle);
      await first.trackPendingGeneration(
        conversationId: 'conversa',
        assistantMessageId: 'resposta',
        attemptId: 'tentativa',
      );
      await first.syncPendingGenerations();
      expect(calls, 0);
      final reopened = server(handle);
      await reopened.syncPendingGenerations();
      await reopened.syncPendingGenerations();
      final message = local
          .getMessages('conversa')
          .singleWhere((m) => m.isAssistant);
      expect(message.content, 'Texto completo');
      expect(message.variants, ['Versão anterior', 'Texto completo']);
      expect(message.sources.single['title'], 'Fonte');
      expect(message.isTruncated, isTrue);
      message.selectVariant(0);
      expect(message.artifacts.single['filename'], 'anterior.pdf');
      expect(message.sources, isEmpty);
      expect(message.isTruncated, isFalse);
      expect(reopened.generationNotices.value['resposta']?.status, 'completed');
      expect(calls, 1);
    },
  );

  test(
    'reabertura reenvia a parada e aguarda o estado final do servidor',
    () async {
      await login('parada');
      final first = server((_) => (503, {}));
      await first.trackPendingGeneration(
        conversationId: 'chat',
        assistantMessageId: 'm',
        attemptId: 'a',
      );
      await first.markCancellation('m', 'a');
      var polls = 0;
      var cancels = 0;
      final reopened = server((req) {
        if (req.method == 'POST') {
          expect(req.path, '/chat/cancel/m');
          expect(req.queryParameters['generation_attempt_id'], 'a');
          cancels++;
          return (200, {'ok': true});
        }
        polls++;
        if (polls == 1) return (503, {});
        return (
          200,
          {
            'job': {
              'attempt_id': 'a',
              'message_id': 'm',
              'conversation_id': 'chat',
              'status': polls == 2 ? 'running' : 'cancelled',
            },
          },
        );
      });
      await reopened.syncPendingGenerations();
      expect(reopened.generationNotices.value['m']?.status, 'offline');
      await reopened.syncPendingGenerations();
      expect(reopened.generationNotices.value['m']?.status, 'running');
      expect(reopened.generationNotices.value['m']?.cancel, isTrue);
      await reopened.syncPendingGenerations();
      expect(reopened.generationNotices.value['m']?.status, 'cancelled');
      await reopened.syncPendingGenerations();
      expect((polls, cancels), (3, 1));
    },
  );

  test('resultado de outra variante nunca substitui o texto local', () async {
    await login('variantes');
    await seed('conversa');
    final sync = server(
      (_) => (
        200,
        {
          'job': {
            'attempt_id': 'nova',
            'message_id': 'm',
            'conversation_id': 'conversa',
            'status': 'completed',
          },
          'result': {
            'id': 'm',
            'role': 'assistant',
            'content': 'Texto antigo',
            'generationAttemptId': 'antiga',
            'conversationId': 'conversa',
          },
        },
      ),
    );
    await sync.trackPendingGeneration(
      conversationId: 'conversa',
      assistantMessageId: 'm',
      attemptId: 'nova',
    );
    sync.releaseGeneration('nova');
    await sync.syncPendingGenerations();
    expect(local.getMessages('conversa').where((m) => m.isAssistant), isEmpty);
    expect(sync.generationNotices.value['m']?.status, 'unavailable');
  });

  test(
    'exclusão offline sobrevive à reabertura e exige confirmação do ID',
    () async {
      await login('origem');
      await seed('offline');
      await seed('vizinha');
      await local.saveDraft('vizinha', 'rascunho');
      await local.deleteConversation('offline');
      await login('outra');
      expect(local.isDeleted('offline'), isFalse);
      await login('origem');
      expect(local.pendingDeleteIds, contains('offline'));
      expect(local.conversationById('offline'), isNull);
      expect(local.draftFor('vizinha'), 'rascunho');
      final uploads = <String>[];
      var status = 503;
      var acknowledged = false;
      final sync = server((req) {
        if (req.method == 'DELETE') {
          return (
            status,
            {'ok': true, if (acknowledged) 'deletedConversationId': 'offline'},
          );
        }
        if (req.method == 'PUT') uploads.add(req.path);
        return (
          200,
          {
            'conversations': [
              {'id': 'offline', 'messages': []},
            ],
            'revisions': {'offline': 'antiga'},
          },
        );
      });
      await sync.syncAll(force: true);
      expect(local.conversationById('offline'), isNull);
      expect(uploads, isNot(contains('/conversations/offline')));
      for (final code in [404, 200]) {
        status = code;
        await sync.flushConversationDeletes();
        expect(local.pendingDeleteIds, contains('offline'));
      }
      acknowledged = true;
      await sync.flushConversationDeletes();
      expect(local.pendingDeleteIds, isEmpty);
      await sync.syncAll(force: true);
      expect(local.conversationById('offline'), isNull);
      expect(local.getMessages('vizinha'), hasLength(1));
    },
  );

  test('consulta atrasada não encerra uma tentativa mais recente', () async {
    await login('atrasada');
    final started = Completer<void>();
    final release = Completer<void>();
    final sync = server((_) async {
      started.complete();
      await release.future;
      return (
        200,
        {
          'job': {
            'attempt_id': 'antiga',
            'message_id': 'm',
            'conversation_id': 'chat',
            'status': 'failed',
          },
        },
      );
    });
    await sync.trackPendingGeneration(
      conversationId: 'chat',
      assistantMessageId: 'm',
      attemptId: 'antiga',
    );
    sync.releaseGeneration('antiga');
    final polling = sync.syncPendingGenerations();
    await started.future;
    await sync.trackPendingGeneration(
      conversationId: 'chat',
      assistantMessageId: 'm',
      attemptId: 'nova',
    );
    release.complete();
    await polling;
    final pending = sync.generationNotices.value['m'];
    expect(pending?.attempt, 'nova');
    expect(pending?.status, 'checking');
  });

  test(
    'falta de atualização no servidor permite consultar a tentativa outra vez',
    () async {
      await login('incerta');
      var calls = 0;
      final sync = server((_) {
        calls++;
        return (
          200,
          {
            'job': {
              'attempt_id': 'a',
              'message_id': 'm',
              'conversation_id': 'chat',
              'status': 'interrupted',
              'status_is_estimate': calls == 1,
            },
          },
        );
      });
      await sync.trackPendingGeneration(
        conversationId: 'chat',
        assistantMessageId: 'm',
        attemptId: 'a',
      );
      sync.releaseGeneration('a');
      await sync.syncPendingGenerations();
      expect(sync.generationNotices.value['m']?.status, 'unconfirmed');
      await sync.syncPendingGenerations();
      expect(sync.generationNotices.value['m']?.status, 'interrupted');
      await sync.syncPendingGenerations();
      expect(calls, 2);
    },
  );

  test(
    'um marcador remoto prevalece sobre a cópia antiga no mesmo lote',
    () async {
      await login('segundo');
      await seed('alvo');
      await seed('preservar');
      final sync = server(
        (req) => (
          200,
          {
            'deletedConversationIds': ['alvo'],
            'conversations': [
              {'id': 'alvo', 'messages': []},
            ],
            'revisions': {},
          },
        ),
      );
      await sync.syncAll(force: true);
      await seed('alvo');
      expect(local.conversationById('alvo'), isNull);
      expect(local.getMessages('alvo'), isEmpty);
      expect(local.conversationById('preservar'), isNotNull);
      expect(local.pendingDeleteIds, isEmpty);
    },
  );

  test(
    'resposta atrasada de outra conta não apaga nem importa conversas',
    () async {
      await login('antiga');
      final started = Completer<void>();
      final release = Completer<void>();
      final sync = server((req) async {
        started.complete();
        await release.future;
        return (
          200,
          {
            'deletedConversationIds': ['mesmo-id'],
            'conversations': [
              {'id': 'privada', 'messages': []},
            ],
            'revisions': {},
          },
        );
      });
      final task = sync.syncAll(force: true);
      await started.future;
      await login('nova');
      await seed('mesmo-id');
      release.complete();
      await task;
      expect(local.conversationById('mesmo-id'), isNotNull);
      expect(local.conversationById('privada'), isNull);
      expect(local.isDeleted('mesmo-id'), isFalse);
    },
  );

  test('cliente aberto recebe só o índice de exclusões', () async {
    await login('aberto');
    await seed('remover');
    await seed('vizinha');
    final requests = <String>[];
    final sync = server((req) {
      requests.add(req.path);
      return (
        200,
        {
          'deletedConversationIds': ['remover'],
        },
      );
    });
    await sync.syncDeletionIndex();
    expect(requests, ['/conversations/sync/deletions']);
    expect(local.conversationById('remover'), isNull);
    expect(local.getMessages('vizinha'), hasLength(1));
  });

  test(
    'desfazer preserva a conversa e o prazo sobrevive ao fechamento da caixa',
    () async {
      await login('desfazer');
      await seed('manter');
      await local.stageDeleteConversation('manter');
      await local.undoDeleteConversation('manter');
      expect(local.isDeleted('manter'), isFalse);
      expect(local.getMessages('manter'), hasLength(1));
      await seed('agendada');
      await local.stageDeleteConversation('agendada');
      await login('intervalo');
      await Future<void>.delayed(const Duration(milliseconds: 3100));
      await login('desfazer');
      for (
        var i = 0;
        i < 100 && local.conversationById('agendada') != null;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(local.pendingDeleteIds, contains('agendada'));
      expect(local.conversationById('agendada'), isNull);
      expect(local.conversationById('manter'), isNotNull);
    },
  );
}
