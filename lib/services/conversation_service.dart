import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:uuid/uuid.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/conversation.dart';
import '../models/message.dart';
import 'conversation_sync_service.dart';
import 'local_account_scope.dart';
import 'local_notification_service.dart';

class ConversationService extends ChangeNotifier {
  ConversationService._();
  static final ConversationService instance = ConversationService._();

  late Box<Conversation> _conversationsBox;
  late Box<Message> _messagesBox;
  // Positivo = prazo de desfazer, zero = confirmar no servidor, -1 = confirmado.
  late Box<int> _deletionsBox;

  String? _currentConversationId;
  final Map<String, String> _drafts = <String, String>{};
  final Map<String, Timer> _conversationDeleteTimers = <String, Timer>{};
  LocalAccountScope _scope = LocalAccountScope.current();
  bool _initialized = false;
  String get _draftPrefix => _scope.draftPrefix;

  String? get currentConversationId => _currentConversationId;
  LocalAccountScope get activeScope => _scope;
  bool ownsScope(LocalAccountScope scope) => _initialized &&
      identical(_scope, scope) && LocalAccountScope.current().key == scope.key;
  bool isDeleted(String id) => _deletionsBox.containsKey(id);
  bool canUndoDeletion(String id) => (_deletionsBox.get(id) ?? 0) > 0;
  List<String> get pendingDeleteIds => _deletionsBox.keys.whereType<String>()
      .where((id) => _deletionsBox.get(id) == 0).toList();

  String? draftFor(String id) => _drafts[id];

  Future<void> saveDraft(String id, String value) async {
    final scope = _scope;
    if (!ownsScope(scope) || isDeleted(id) || !_conversationsBox.containsKey(id)) return;
    final key = '$_draftPrefix$id';
    if (value.isEmpty) {
      _drafts.remove(id);
    } else {
      _drafts[id] = value;
    }
    final prefs = await SharedPreferences.getInstance();
    if (!ownsScope(scope) || isDeleted(id)) return;
    if (value.isEmpty) {
      await prefs.remove(key);
    } else {
      await prefs.setString(key, value);
    }
    notifyListeners();
  }

  Future<void> init() async {
    final next = LocalAccountScope.current();
    if (_initialized && next.key == _scope.key) return;
    if (_initialized) {
      _initialized = false;
      if (_scope.key != next.key) {
        try {
          await LocalNotificationService.instance.cancelRemindersFrom(_scope);
        } catch (error) {
          debugPrint('Não consegui cancelar lembretes da sessão anterior: $error');
        }
      }
      for (final timer in _conversationDeleteTimers.values) {
        timer.cancel();
      }
      _conversationDeleteTimers.clear();
      _drafts.clear();
      _currentConversationId = null;
      await _conversationsBox.close();
      await _messagesBox.close();
      await _deletionsBox.close();
    }
    _scope = next;
    _conversationsBox = await Hive.openBox<Conversation>(_scope.conversationsBox);
    _messagesBox = await Hive.openBox<Message>(_scope.messagesBox);
    _deletionsBox = await Hive.openBox<int>('gama_conversation_deletes_${next.key}');
    _initialized = true;

    final prefs = await SharedPreferences.getInstance();
    for (final key in prefs.getKeys()) {
      if (!key.startsWith(_draftPrefix)) continue;
      final draft = prefs.getString(key);
      if (draft != null && draft.trim().isNotEmpty) {
        _drafts[key.substring(_draftPrefix.length)] = draft;
      }
    }

    // Um encerramento durante "Desfazer" ou entre as gravações é recuperável.
    for (final id in _deletionsBox.keys.whereType<String>().toList()) {
      final state = _deletionsBox.get(id)!;
      if (state > 0) {
        _scheduleDelete(id, state, next);
      } else if (_conversationsBox.containsKey(id) || _drafts.containsKey(id)) {
        await _removeLocalConversation(id, next);
      }
    }
    // Remove TODOS os rascunhos vazios de sessões anteriores.
    await purgeEmptyConversations(exceptId: '');

    // Não seleciona conversa antiga aqui: o Home sempre abre uma nova.
    // Só cria se a box estiver totalmente vazia (primeiro uso).
    if (_conversationsBox.isEmpty) {
      await createConversation(title: 'Nova conversa');
    }
  }

  /// Troca para as caixas da sessão autenticada antes de abrir o Home.
  /// NUNCA copia caixas legadas sem prova de propriedade.
  Future<void> activateForCurrentIdentity() async {
    await init();
    ConversationSyncService.instance.resetAfterIdentityChange();
    notifyListeners();
  }

  /// Apaga dados locais sem acionar deleções remotas nem timers pendentes.
  /// Usado APENAS após DELETE /account confirmar limpeza no servidor.
  Future<void> clearLocalForAccountDeletion() async {
    for (final timer in _conversationDeleteTimers.values) {
      timer.cancel();
    }
    _conversationDeleteTimers.clear();
    await _deletionsBox.clear();
    _drafts.clear();
    await _messagesBox.clear();
    await _conversationsBox.clear();
    _currentConversationId = null;
    notifyListeners();
  }

  // ==================== CONVERSAS ====================

  /// True se a conversa já tem pelo menos uma mensagem persistida.
  bool conversationHasMessages(String id) {
    return _messagesBox.values.any((m) => m.conversationId == id);
  }

  /// Remove conversas sem mensagens.
  /// [exceptId] preservada (passe string vazia ou null para apagar todas as vazias).
  Future<void> purgeEmptyConversations({String? exceptId}) async {
    final empties = _conversationsBox.values
        .where(
          (c) =>
              c.id != exceptId &&
              !conversationHasMessages(c.id) &&
              (_drafts[c.id]?.trim().isNotEmpty ?? false) == false,
        )
        .toList();
    if (empties.isEmpty) return;
    for (final c in empties) {
      await _conversationsBox.delete(c.id);
    }
    // Se a conversa atual era vazia e foi apagada, limpa o ponteiro.
    if (_currentConversationId != null &&
        !_conversationsBox.containsKey(_currentConversationId)) {
      _currentConversationId = null;
    }
    notifyListeners();
  }

  List<Conversation> get pinnedConversations {
    return _conversationsBox.values
        .where(
          (c) =>
              !isDeleted(c.id) &&
              c.isPinned &&
              (conversationHasMessages(c.id) ||
                  (_drafts[c.id]?.isNotEmpty ?? false)),
        )
        .toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  List<Conversation> get recentConversations {
    return _conversationsBox.values
        .where(
          (c) =>
              !isDeleted(c.id) &&
              !c.isPinned &&
              (conversationHasMessages(c.id) ||
                  (_drafts[c.id]?.isNotEmpty ?? false)),
        )
        .toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  Conversation? get currentConversation {
    if (_currentConversationId == null) return null;
    return _conversationsBox.get(_currentConversationId);
  }

  Conversation? conversationById(String id) => _conversationsBox.get(id);

  /// Mescla a conversa remota por ID, sem excluir mensagens locais ausentes
  /// da resposta (por exemplo, quando um servidor antigo devolve apenas 500).
  /// Exclusões legítimas são processadas separadamente pelos tombstones.
  Future<void> applyRemoteConversation({
    required String id,
    required String title,
    required bool isPinned,
    String? mode,
    bool modeProvided = false,
    required DateTime createdAt,
    required DateTime updatedAt,
    required List<Message> messages,
  }) async {
    final scope = _scope;
    if (!ownsScope(scope) || isDeleted(id)) return;
    final existing = _conversationsBox.get(id);
    final remoteWins =
        existing == null || !existing.updatedAt.isAfter(updatedAt);
    var changed = false;
    if (existing == null) {
      final conv = Conversation(
        id: id,
        title: title,
        isPinned: isPinned,
        mode: mode,
        createdAt: createdAt,
        updatedAt: updatedAt,
      );
      await _conversationsBox.put(id, conv);
      changed = true;
    } else if (remoteWins) {
      existing.title = title;
      existing.isPinned = isPinned;
      if (modeProvided) existing.mode = mode;
      existing.updatedAt = updatedAt;
      await existing.save();
      changed = true;
    }

    if (!ownsScope(scope) || isDeleted(id)) return;
    final byId = <String, Message>{
      for (final m in _messagesBox.values.where((m) => m.conversationId == id))
        m.id: m,
    };
    for (final remote in messages) {
      if (!ownsScope(scope) || isDeleted(id)) return;
      if (remote.id.isEmpty || remote.content.trim().isEmpty) continue;
      final local = byId[remote.id];
      if (local == null) {
        await _messagesBox.add(remote);
        byId[remote.id] = remote;
        changed = true;
      } else if (remoteWins &&
          (local.content != remote.content ||
              local.attachmentMetadataJson != remote.attachmentMetadataJson ||
              !listEquals(local.variants, remote.variants) ||
              !_sameVariantMetadata(local.variantMetadata, remote.variantMetadata) ||
              local.selectedVariantIndex != remote.selectedVariantIndex ||
              local.isTruncated != remote.isTruncated ||
              local.sourcesJson != remote.sourcesJson ||
              local.artifactsJson != remote.artifactsJson)) {
        // Hive mantém a identidade da mensagem. Atualiza apenas os campos
        // mutáveis para não criar mensagens duplicadas na interface.
        local.content = remote.content;
        local.attachmentMetadataJson = remote.attachmentMetadataJson;
        local.variants = List<String>.from(remote.variants);
        local.selectedVariantIndex = remote.selectedVariantIndex;
        local.variantMetadata = remote.variantMetadata;
        local.isTruncated = remote.isTruncated;
        local.sourcesJson = remote.sourcesJson;
        local.artifactsJson = remote.artifactsJson;
        await local.save();
        changed = true;
      }
    }
    if (changed) notifyListeners();
  }

  static bool _sameVariantMetadata(
    List<Map<String, dynamic>> a, List<Map<String, dynamic>> b,
  ) => a.length == b.length &&
      Iterable<int>.generate(a.length).every((i) => mapEquals(a[i], b[i]));

  Future<Conversation> createConversation({
    String title = 'Nova conversa',
    String? mode,
  }) async {
    final id = const Uuid().v4();
    final conversation = Conversation(id: id, title: title, mode: mode);

    await _conversationsBox.put(id, conversation);
    _currentConversationId = id;
    notifyListeners();
    return conversation;
  }

  /// Cria uma conversa para uma rota independente, sem trocar a conversa que
  /// o HomeScreen está exibindo. Usado pelos modos da Oficina.
  Future<Conversation> createDetachedConversation({
    String title = 'Nova conversa',
    String? mode,
  }) async {
    final id = const Uuid().v4();
    final conversation = Conversation(id: id, title: title, mode: mode);
    await _conversationsBox.put(id, conversation);
    notifyListeners();
    return conversation;
  }

  /// Cria nova conversa apenas se a atual já tiver mensagens.
  /// Se a atual estiver vazia, reutiliza o rascunho (não gera outra vazia).
  Future<Conversation> createConversationIfNeeded({
    String title = 'Nova conversa',
    String? mode,
  }) async {
    final currentId = _currentConversationId;
    if (currentId != null &&
        !conversationHasMessages(currentId) &&
        (_drafts[currentId]?.trim().isNotEmpty ?? false) == false) {
      final existing = _conversationsBox.get(currentId);
      if (existing != null) {
        if (mode != null && existing.mode != mode) {
          existing.mode = mode;
          await existing.save();
          notifyListeners();
        }
        return existing;
      }
    }
    // Apaga outros rascunhos vazios e cria a nova
    await purgeEmptyConversations(exceptId: currentId);
    return createConversation(title: title, mode: mode);
  }

  /// Abre sempre uma conversa nova em branco (usado no boot do app).
  /// Rascunhos vazios anteriores são apagados; conversas com mensagem ficam.
  Future<Conversation> openFreshConversation() async {
    await purgeEmptyConversations(exceptId: '');
    return createConversation(title: 'Nova conversa');
  }

  Future<void> selectConversation(String id) async {
    final previousId = _currentConversationId;
    _currentConversationId = id;
    // Se saiu de um rascunho vazio, apaga para não acumular
    if (previousId != null &&
        previousId != id &&
        !conversationHasMessages(previousId) &&
        (_drafts[previousId]?.trim().isNotEmpty ?? false) == false) {
      await _conversationsBox.delete(previousId);
    }
    notifyListeners();
  }

  Future<void> renameConversation(String id, String newTitle) async {
    final conv = _conversationsBox.get(id);
    if (conv == null) return;
    conv.title = newTitle.trim().isEmpty ? 'Nova conversa' : newTitle.trim();
    conv.updatedAt = DateTime.now();
    await conv.save();
    notifyListeners();
    // ignore: unawaited_futures
    ConversationSyncService.instance.pushConversationMetadata(id);
  }

  Future<void> updateConversationMode(String id, String? mode) async {
    final conv = _conversationsBox.get(id);
    if (conv == null || conv.mode == mode) return;
    conv.mode = mode;
    conv.updatedAt = DateTime.now();
    await conv.save();
    notifyListeners();
    ConversationSyncService.instance.pushConversationMetadata(id);
  }

  Future<void> togglePin(String id) async {
    final conv = _conversationsBox.get(id);
    if (conv == null) return;
    conv.isPinned = !conv.isPinned;
    conv.updatedAt = DateTime.now();
    await conv.save();
    notifyListeners();
    // ignore: unawaited_futures
    ConversationSyncService.instance.pushConversationMetadata(id);
  }

  Future<void> deleteConversation(String id) async {
    final scope = _scope;
    if (!ownsScope(scope) || _deletionsBox.get(id) == -1) return;
    _conversationDeleteTimers.remove(id)?.cancel();
    await _deletionsBox.put(id, scope.key.startsWith('google_') ? 0 : -1);
    await _removeLocalConversation(id, scope);
    if (ownsScope(scope) && scope.key.startsWith('google_')) {
      unawaited(ConversationSyncService.instance.flushConversationDeletes());
    }
  }

  Future<void> confirmDeletedConversation(String id, LocalAccountScope scope,
      {bool acknowledgedDelete = false}) async {
    if (!ownsScope(scope)) return;
    final state = _deletionsBox.get(id);
    if (state == -1 && !_conversationsBox.containsKey(id) &&
        !_drafts.containsKey(id)) {
      return;
    }
    _conversationDeleteTimers.remove(id)?.cancel();
    // O índice já pode conter o ID enquanto o servidor ainda limpa o arquivo.
    // Só a confirmação do DELETE encerra uma exclusão iniciada neste aparelho.
    if (state != 0 || acknowledgedDelete) await _deletionsBox.put(id, -1);
    await _removeLocalConversation(id, scope);
  }

  Future<void> _removeLocalConversation(String id, LocalAccountScope scope) async {
    if (!ownsScope(scope)) return;
    final conversations = _conversationsBox;
    final messages = _messagesBox;
    final keys = messages.values.where((m) => m.conversationId == id)
        .map((m) => m.key).toList();
    await messages.deleteAll(keys);
    final prefs = await SharedPreferences.getInstance();
    if (!ownsScope(scope)) return;
    await prefs.remove('${scope.draftPrefix}$id');
    if (!ownsScope(scope)) return;
    _drafts.remove(id);
    await conversations.delete(id);
    if (!ownsScope(scope)) return;

    // Se apagou a conversa atual, seleciona outra
    if (_currentConversationId == id) {
      final remaining = conversations.values.where((c) => !isDeleted(c.id)).toList();
      if (remaining.isNotEmpty) {
        _currentConversationId = remaining.sortedByUpdated.first.id;
      } else {
        _currentConversationId = null;
        await createConversation();
      }
    }

    notifyListeners();
  }

  Future<void> stageDeleteConversation(String id) async {
    final scope = _scope;
    if (!ownsScope(scope) || _conversationsBox.get(id) == null || isDeleted(id)) return;
    final deadline = DateTime.now().millisecondsSinceEpoch + 3000;
    await _deletionsBox.put(id, deadline);
    if (!ownsScope(scope)) return;
    notifyListeners();
    _scheduleDelete(id, deadline, scope);
  }

  void _scheduleDelete(String id, int deadline, LocalAccountScope scope) {
    final delay = Duration(milliseconds: deadline - DateTime.now().millisecondsSinceEpoch);
    _conversationDeleteTimers[id] = Timer(delay, () async {
      if (!ownsScope(scope) || _deletionsBox.get(id) != deadline) return;
      _conversationDeleteTimers.remove(id);
      try {
        await deleteConversation(id);
      } catch (e) {
        debugPrint('Exclusão local pendente: $e');
      }
    });
  }

  Future<void> undoDeleteConversation(String id) async {
    if (!canUndoDeletion(id)) return;
    _conversationDeleteTimers.remove(id)?.cancel();
    await _deletionsBox.delete(id);
    notifyListeners();
  }

  Future<void> touchConversation(String id) async {
    final conv = _conversationsBox.get(id);
    if (conv == null) return;
    conv.updatedAt = DateTime.now();
    await conv.save();
    notifyListeners();
  }

  // ==================== MENSAGENS ====================

  List<Message> getMessages(String conversationId) {
    return _messagesBox.values
        .where((m) => m.conversationId == conversationId)
        .toList()
      ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
  }

  Future<void> addMessage(Message message, {bool sync = true}) async {
    if (isDeleted(message.conversationId)) return;
    message.ensureCurrentVariant();
    await _messagesBox.add(message);
    await touchConversation(message.conversationId);
    notifyListeners();
    if (sync) {
      // ignore: unawaited_futures
      ConversationSyncService.instance.pushMessage(message);
    }
  }

  /// Duplica o prefixo de uma conversa para um ramo independente. Não
  /// altera nem exclui nenhuma mensagem da conversa de origem.
  Future<void> copyMessagesToBranch({
    required List<Message> sourceMessages,
    required String targetConversationId,
  }) async {
    if (_conversationsBox.get(targetConversationId) == null) {
      throw StateError('Ramo não encontrado');
    }
    for (final source in sourceMessages) {
      final copy = Message(
        id: const Uuid().v4(),
        role: source.role,
        content: source.content,
        conversationId: targetConversationId,
        timestamp: source.timestamp,
        attachmentMetadataJson: source.attachmentMetadataJson,
        variants: List<String>.from(source.variants),
        variantMetadata: source.variantMetadata,
        selectedVariantIndex: source.selectedVariantIndex,
        isTruncated: source.isTruncated,
        sourcesJson: source.sourcesJson,
        artifactsJson: source.artifactsJson,
      );
      await addMessage(copy, sync: false);
    }
    // Faz uma única sincronização com os metadados e o histórico completo.
    // Evita publicar mensagens antes de existir a conversa remota.
    if (sourceMessages.isNotEmpty) {
      await ConversationSyncService.instance.pushConversation(targetConversationId);
    }
  }

  /// Remove um conjunto de mensagens e sincroniza a conversa uma única vez.
  /// Usado por editar/reenviar e regenerar a última resposta.
  Future<void> deleteMessages(
    List<Message> messages, {
    bool sync = true,
  }) async {
    if (messages.isEmpty) return;
    final conversationIds = <String>{};
    final deletedIdsByConversation = <String, List<String>>{};
    for (final message in messages) {
      conversationIds.add(message.conversationId);
      deletedIdsByConversation
          .putIfAbsent(message.conversationId, () => <String>[])
          .add(message.id);
      try {
        if (message.isInBox) {
          await message.delete();
        }
      } catch (e) {
        debugPrint('Não foi possível remover a mensagem ${message.id}: $e');
      }
    }
    notifyListeners();
    if (sync) {
      for (final conversationId in conversationIds) {
        await ConversationSyncService.instance.deleteMessages(
          conversationId,
          deletedIdsByConversation[conversationId] ?? const <String>[],
        );
      }
    }
  }

  Future<void> updateMessageContent(
    Message message,
    String newContent, {
    bool sync = true,
  }) async {
    if (isDeleted(message.conversationId)) return;
    message.content = newContent;
    message.ensureCurrentVariant();
    await message.save();
    notifyListeners();
    if (sync) {
      // ignore: unawaited_futures
      ConversationSyncService.instance.pushMessage(message);
    }
  }
}

// Extensão só pra ordenar
extension on List<Conversation> {
  List<Conversation> get sortedByUpdated {
    final list = List<Conversation>.from(this);
    list.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return list;
  }
}
