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
