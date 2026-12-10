import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/constants.dart';
import 'auth_interceptor.dart';
import 'auth_service.dart';
import '../models/message.dart';
import '../models/pending_generation.dart';
import 'conversation_service.dart';
import 'identity_service.dart';
import 'settings_service.dart';
import 'local_account_scope.dart';
import '../utils/error_logger.dart';
import '../utils/conversation_sync_planner.dart';

/// Sincroniza conversas Hive ↔ Railway (`/conversations`).
/// O backend deriva a identidade do Bearer Google validado; `X-User-Id` fica
/// apenas como compatibilidade com servidores locais no modo legado.
/// Com o mesmo login Google no Android e no Windows, o histórico fica igual.
class ConversationSyncService {
  ConversationSyncService._() : _dio = Dio(_options()), _sessionCheck = null;

  @visibleForTesting
  ConversationSyncService.withClient(this._dio, this._sessionCheck);
  final Future<bool> Function()? _sessionCheck;
  static final ConversationSyncService instance = ConversationSyncService._();

  final Dio _dio;
  static BaseOptions _options() => BaseOptions(
      connectTimeout: const Duration(seconds: 12),
      receiveTimeout: const Duration(seconds: 45),
      sendTimeout: const Duration(seconds: 45),
      validateStatus: (_) => true,
  );

  LocalAccountScope? _syncing;
  LocalAccountScope? _syncingPendingGenerations;
  LocalAccountScope? _flushingDeletes;
  LocalAccountScope? _checkingDeletes;
  DateTime? _lastFullSync;
  ConversationService get _local => ConversationService.instance;

  void _checkScope(LocalAccountScope scope) {
    if (!_local.ownsScope(scope)) throw StateError('A conta de sincronização mudou.');
  }
  static const _pendingDeletesPrefix = 'gama_pending_message_deletes_';
  static const _remoteRevisionsPrefix = 'gama_sync_remote_revisions_v3_';
  static const _uploadedSnapshotsPrefix = 'gama_sync_uploaded_snapshots_v3_';
  Future<void> _pendingDeleteQueue = Future<void>.value();

  /// As checkpoints/timers lógicos não podem ser reutilizados após troca de conta.
  void resetAfterIdentityChange() {
    _lastFullSync = null;
    _liveAttempts.clear();
    generationNotices.value = {};
  }

  Future<bool> _hasGoogleSession() async {
    if (IdentityService.instance.provider != 'google') return false;
    final check = _sessionCheck;
    if (check != null) return check();
    try {
      final token = await AuthService.instance.bearerToken();
      return token != null && token.isNotEmpty;
    } catch (error, stack) {
      logSwallowed(error, stack);
      return false;
    }
  }

  Dio _client(LocalAccountScope scope) {
    _checkScope(scope);
    _dio.options.extra[GammaAuthInterceptor.accountScopeKey] = scope.key;
    if (!_dio.interceptors.any((i) => i is GammaAuthInterceptor)) {
      _dio.interceptors.add(GammaAuthInterceptor(client: _dio));
    }
    _dio.options.baseUrl = SettingsService.instance.baseUrl;
    _dio.options.headers['X-User-Id'] = IdentityService.instance.userId;
    _dio.options.headers['Accept'] = 'application/json';
    _dio.options.headers.addAll(AppConstants.authHeaders);
    return _dio;
  }

  /// Sincronização eficiente e conservadora:
  /// 1) lista metadados leves; 2) baixa somente as revisões alteradas;
  /// 3) envia conversas locais só quando o snapshot divergiu do último PUT.
  /// A versão sem syncRevision (backend antigo) sempre é baixada.
  Future<void> syncAll({bool force = false}) async {
    final scope = _local.activeScope;
    if (_syncing == scope || !_local.ownsScope(scope)) return;
    if (!force &&
        _lastFullSync != null &&
        DateTime.now().difference(_lastFullSync!) <
            const Duration(seconds: 8)) {
      return;
    }

    _syncing = scope;
    try {
      if (!await _hasGoogleSession() || !_local.ownsScope(scope)) return;
      await flushConversationDeletes();
      _checkScope(scope);
      await _flushPendingMessageDeletes(scope);
      final storedRemote = await _readSyncCache(scope, _remoteRevisionsPrefix);
      final storedUploaded = await _readSyncCache(scope, _uploadedSnapshotsPrefix);
      final local = ConversationService.instance;
      // Não confie num checkpoint se os dados locais foram apagados.
      final known = <String, String>{
        for (final entry in storedRemote.entries)
          if (!force && local.conversationById(entry.key) != null)
            entry.key: entry.value,
      };
      final delta = await _pullRemoteChanges(scope, known);
      _checkScope(scope);
      for (final id in delta.deletedIds) {
        await local.confirmDeletedConversation(id, scope);
      }
      final revisions = delta.revisions;
      final toMerge = delta.changed;
      await _mergeRemoteIntoLocal(scope, toMerge);

      // Só persistir checkpoints após todos os envios concluírem sem erro.
      final uploaded = await _pushChangedLocalToRemote(
        scope, force ? <String, String>{} : storedUploaded,
        revisions,
      );
      await _writeSyncCache(scope, _remoteRevisionsPrefix, revisions);
      await _writeSyncCache(scope, _uploadedSnapshotsPrefix, uploaded);
      _checkScope(scope);
      _lastFullSync = DateTime.now();
    } catch (e, st) {
      debugPrint('conversation sync: $e');
      debugPrintStack(stackTrace: st);
    } finally {
      if (_syncing == scope) _syncing = null;
    }
  }

  String _syncCacheKey(LocalAccountScope scope, String prefix) {
    _checkScope(scope);
    return '$prefix${IdentityService.instance.userId}';
  }

  Future<Map<String, String>> _readSyncCache(LocalAccountScope scope, String prefix) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_syncCacheKey(scope, prefix));
    if (raw == null || raw.isEmpty) return <String, String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, String>{};
      return decoded.map(
        (key, value) => MapEntry(key.toString(), value.toString()),
      );
    } catch (error, stack) {
      logSwallowed(error, stack, context: 'ler cache da sincronização');
      return <String, String>{};
    }
  }

  Future<void> _writeSyncCache(
    LocalAccountScope scope, String prefix,
    Map<String, String> entries,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final key = _syncCacheKey(scope, prefix);
    if (entries.isEmpty) {
      await prefs.remove(key);
    } else {
      await prefs.setString(key, jsonEncode(entries));
    }
  }

  final generationNotices = ValueNotifier<Map<String, PendingGeneration>>({});
  final recoveredMessage =
      ValueNotifier<({String conversation, String message, int revision})>((
        conversation: '',
        message: '',
        revision: 0,
      ));
  final _liveAttempts = <String>{};
  Future<void> _generationWrites = Future.value();

  void releaseGeneration(String? attemptId) => _liveAttempts.remove(attemptId);

  Map<String, PendingGeneration> _readGenerations(
    SharedPreferences prefs,
    LocalAccountScope scope,
  ) {
    final raw = prefs.getString(scope.pendingGenerationsPrefsKey);
    if (raw == null) return {};
    dynamic data;
    try {
      data = jsonDecode(raw);
    } on FormatException {
      return {};
    }
    if (data is! Map) return {};
    final result = <String, PendingGeneration>{};
    for (final item in data.entries) {
      final value = item.value;
      // Até a etapa 3.1 a pendência continha somente o ID da conversa.
      final cid = value is String
          ? value
          : value is Map
          ? value['conversation']
          : null;
      if (cid is! String || cid.isEmpty) {
        continue;
      }
      if (value is Map &&
          (value['attempt'] != null && value['attempt'] is! String ||
              value['status'] != null && value['status'] is! String)) {
        continue;
      }
      result[item.key.toString()] = (
        conversation: cid,
        attempt: value is Map ? value['attempt'] as String? : null,
        cancel: value is Map && value['cancel'] == true,
        status: value is Map
            ? value['status'] as String? ?? 'checking'
            : 'checking',
      );
    }
    return result;
  }

  Future<void> _editGenerations(
    LocalAccountScope scope,
    Future<void> Function(Map<String, PendingGeneration>) edit,
  ) {
    final task = _generationWrites.then((_) async {
      final prefs = await SharedPreferences.getInstance();
      if (!_local.ownsScope(scope)) {
        return;
      }
      final entries = _readGenerations(prefs, scope);
      final before = Map.of(entries);
      await edit(entries);
      if (!_local.ownsScope(scope)) {
        return;
      }
      if (!mapEquals(before, entries)) {
        if (entries.isEmpty) {
          await prefs.remove(scope.pendingGenerationsPrefsKey);
        } else {
          await prefs.setString(
            scope.pendingGenerationsPrefsKey,
            jsonEncode(
              entries.map(
                (key, e) => MapEntry(key, {
                  'conversation': e.conversation,
                  'attempt': e.attempt,
                  'cancel': e.cancel,
                  'status': e.status,
                }),
              ),
            ),
          );
        }
      }
      if (_local.ownsScope(scope) &&
          !mapEquals(generationNotices.value, entries)) {
        generationNotices.value = Map.unmodifiable(entries);
      }
    });
    _generationWrites = task.catchError(
      (Object error, StackTrace stack) => logSwallowed(error, stack),
    );
    return task;
  }

  Future<void> trackPendingGeneration({
    required String conversationId,
    required String assistantMessageId,
    String? attemptId,
  }) async {
    final scope = _local.activeScope;
    if (!_local.ownsScope(scope) ||
        IdentityService.instance.provider != 'google' ||
        conversationId.isEmpty ||
        assistantMessageId.isEmpty) {
      return;
    }
    if (attemptId != null) {
      _liveAttempts.add(attemptId);
    }
    await _editGenerations(scope, (entries) async {
      entries[assistantMessageId] = (
        conversation: conversationId,
        attempt: attemptId,
        cancel: false,
        status: 'checking',
      );
    });
  }

  Future<void> clearPendingGeneration(String id, {required String? attemptId}) {
    releaseGeneration(attemptId);
    return _editGenerations(_local.activeScope, (entries) async {
      if (entries[id]?.attempt == attemptId) {
        entries.remove(id);
      }
    });
  }

  Future<void> markCancellation(String id, String attemptId) {
    return _editGenerations(_local.activeScope, (entries) async {
      final entry = entries[id];
      if (entry != null && entry.attempt == attemptId && !entry.terminal) {
        entries[id] = entry.withStatus('checking', cancelRequested: true);
      }
    });
  }

  /// A rede fica fora da fila de gravação. Uma resposta tardia só pode alterar
  /// a mesma tentativa da mesma conta que originou a consulta.
  Future<void> syncPendingGenerations() async {
    final scope = _local.activeScope;
    if (_syncingPendingGenerations == scope || !_local.ownsScope(scope)) {
      return;
    }
    _syncingPendingGenerations = scope;
    try {
      var pending = <String, PendingGeneration>{};
      await _editGenerations(scope, (entries) async {
        pending = Map.of(entries);
      });
      if (!_local.ownsScope(scope) ||
          pending.isEmpty ||
          !await _hasGoogleSession()) {
        return;
      }
      for (final item in pending.entries) {
        _checkScope(scope);
        final entry = item.value;
        if (_local.isDeleted(entry.conversation)) {
          if (!_local.canUndoDeletion(entry.conversation)) {
            await _editGenerations(scope, (entries) async {
              if (entries[item.key] == entry) {
                entries.remove(item.key);
              }
            });
          }
          continue;
        }
        if (entry.terminal || _liveAttempts.contains(entry.attempt)) {
          continue;
        }
        String status = 'offline';
        Map? result;
        try {
          final attempt = entry.attempt;
          if (attempt == null) {
            final response = await _client(
              scope,
            ).get('/conversations/${Uri.encodeComponent(entry.conversation)}');
            final data = response.data;
            if (response.statusCode == 200 &&
                data is Map &&
                data['messages'] is List) {
              result = (data['messages'] as List)
                  .whereType<Map>()
                  .where((m) => m['id'] == item.key && m['role'] == 'assistant')
                  .firstOrNull;
              status = result == null ? 'unknown' : 'completed';
            }
          } else {
            final response = await _client(scope)
                .get('/jobs/attempts/${Uri.encodeComponent(attempt)}');
            final data = response.data;
            final job = data is Map ? data['job'] : null;
            if (response.statusCode == 404) {
              status = 'unknown';
            }
            if (response.statusCode == 200 &&
                job is Map &&
                job['attempt_id'] == attempt &&
                job['message_id'] == item.key &&
                job['conversation_id'] == entry.conversation) {
              status = job['status'].toString();
              if (status == 'interrupted' && job['status_is_estimate'] == true) {
                status = 'unconfirmed';
              } else if (status == 'completed') {
                final message = data['result'];
                if (message is Map &&
                    message['id'] == item.key &&
                    message['role'] == 'assistant' &&
                    message['conversationId'] == entry.conversation &&
                    message['generationAttemptId'] == attempt) {
                  result = message;
                } else {
                  status = 'unavailable';
                }
              } else if (status == 'running' && entry.cancel) {
                await _client(scope).post(
                  '/chat/cancel/${Uri.encodeComponent(item.key)}',
                  queryParameters: {'generation_attempt_id': attempt},
                );
              }
            }
          }
        } catch (error, stack) {
          logSwallowed(error, stack, context: 'consultar tentativa de chat');
        }
        await _editGenerations(scope, (entries) async {
          if (entries[item.key] != entry ||
              _local.isDeleted(entry.conversation) ||
              _liveAttempts.contains(entry.attempt)) {
            return;
          }
          final deleted = await _readPendingMessageDeletes(scope);
          if (!_local.ownsScope(scope) ||
              _local.isDeleted(entry.conversation)) {
            return;
          }
          if (deleted[entry.conversation]?.contains(item.key) == true) {
            entries.remove(item.key);
            return;
          }
          final message = result;
          if (status == 'completed' && message != null) {
            if ((message['content'] as String? ?? '').trim().isEmpty) {
              status = 'unavailable';
            } else {
              await _recoverMessage(item.key, entry.conversation, message);
              if (!_local.ownsScope(scope)) {
                return;
              }
              recoveredMessage.value = (
                conversation: entry.conversation,
                message: item.key,
                revision: recoveredMessage.value.revision + 1,
              );
            }
          }
          entries[item.key] = entry.withStatus(status);
        });
      }
    } catch (error, stack) {
      logSwallowed(error, stack, context: 'recuperar geração');
    } finally {
      if (_syncingPendingGenerations == scope) {
        _syncingPendingGenerations = null;
      }
    }
  }

  Future<void> _recoverMessage(String id, String conversation, Map raw) async {
    final text = raw['content'] as String;
    final existing = _local
        .getMessages(conversation)
        .where((m) => m.id == id)
        .firstOrNull;
    final m =
        existing ??
        Message(
          id: id,
          role: 'assistant',
          content: text,
          conversationId: conversation,
          timestamp: _parseDate(raw['timestamp']),
        );
    final variants = raw['variants'];
    if (variants is List && variants.isNotEmpty) {
      final previous = List.of(m.variants);
      final remote = variants.whereType<String>().toList();
      final index = raw['selectedVariantIndex'];
      if (index is int &&
          index >= 0 &&
          index < remote.length &&
          remote[index] == text) {
        final previousMetadata = m.variantMetadata;
        final extra = [
          for (var i = 0; i < previous.length; i++)
            if (previous[i].isNotEmpty && !remote.contains(previous[i]) &&
                !(i == m.selectedVariantIndex && text.startsWith(previous[i]))) i,
        ];
        final metadata = raw['variantMetadata'];
        m.variantMetadata = [
          for (final i in extra) previousMetadata[i],
          for (var i = 0; i < remote.length; i++)
            if (metadata is List && i < metadata.length) metadata[i]
            else if (i < previous.length && previous[i] == remote[i]) previousMetadata[i]
            else <String, dynamic>{},
        ];
        m.variants = [for (final i in extra) previous[i], ...remote];
        m.selectedVariantIndex = extra.length + index;
      }
    } else if (existing != null &&
        m.content.isNotEmpty &&
        m.content != text &&
        !text.startsWith(m.content)) {
      m.beginNewVariant();
    }
    m.sourcesJson = raw['sourcesJson']?.toString() ?? '';
    m.artifactsJson = raw['artifactsJson']?.toString() ?? '';
    m.isTruncated = raw['isTruncated'] == true;
    if (existing == null) {
      await _local.addMessage(m, sync: false);
    } else {
      await _local.updateMessageContent(m, text, sync: false);
    }
  }

  /// Envia uma conversa específica (após mensagem / rename / pin).
  Future<String?> pushConversation(
    String id, {
    bool reportFailure = false,
  }) async {
    final scope = _local.activeScope;
    if (!await _hasGoogleSession() || !_local.ownsScope(scope)) {
      if (reportFailure) {
        throw StateError('Sessão expirou durante a sincronização');
      }
      return null;
    }
    final local = ConversationService.instance;
    if (local.isDeleted(id) || !local.conversationHasMessages(id)) return null;

    final conv = local.conversationById(id);
    if (conv == null) return null;

    try {
      final prefs = await SharedPreferences.getInstance();
      _checkScope(scope);
      final pending = _readGenerations(prefs, scope);
      final res = await _client(scope).put(
        '/conversations/$id',
        data: {
          'id': conv.id,
          'title': conv.title,
          'isPinned': conv.isPinned,
          'mode': conv.mode,
          'createdAt': conv.createdAt.toUtc().toIso8601String(),
          'updatedAt': conv.updatedAt.toUtc().toIso8601String(),
          'messages': [
            for (final m in local.getMessages(id))
              if (pending[m.id]?.terminal != false) _messagePayload(m),
          ],
        },
      );
      final status = res.statusCode ?? 0;
      if (status == 410) {
        await local.confirmDeletedConversation(id, scope);
        return null;
      }
      if (status < 200 || status >= 300) {
        throw StateError('Falha ao enviar conversa $id: HTTP $status');
      }
      final payload = res.data;
      final revision = payload is Map && payload['conversation'] is Map
          ? (payload['conversation']['syncRevision'] ?? '').toString()
          : '';
      return revision.isEmpty ? null : revision;
    } catch (e, stack) {
      logSwallowed(e, stack, context: 'enviar conversa $id');
      if (reportFailure) rethrow;
      return null;
    }
  }

  /// Envia só a mensagem que mudou; evita reenviar o histórico em cada turno.
  Future<void> pushMessage(Message message) async {
    final scope = _local.activeScope;
    if (!await _hasGoogleSession() || !_local.ownsScope(scope) || _local.isDeleted(message.conversationId)) return;
    try {
      final conv = ConversationService.instance.conversationById(
        message.conversationId,
      );
      if (conv == null) return;
      final res = await _client(scope).put(
        '/conversations/${message.conversationId}/messages/${message.id}',
        data: _messagePayload(message),
      );
      if ((res.statusCode ?? 0) >= 400) {
        debugPrint(
          'push message ${message.id} failed: ${res.statusCode} ${res.data}',
        );
      }
    } catch (e) {
      debugPrint('push message ${message.id}: $e');
    }
  }

  Future<void> pushConversationMetadata(String id) async {
    final scope = _local.activeScope;
    if (!await _hasGoogleSession() || !_local.ownsScope(scope) || _local.isDeleted(id)) return;
    final conv = ConversationService.instance.conversationById(id);
    if (conv == null) return;
    try {
      final res = await _client(scope).patch(
        '/conversations/$id',
        data: {
          'title': conv.title,
          'isPinned': conv.isPinned,
          'updatedAt': conv.updatedAt.toUtc().toIso8601String(),
          'mode': conv.mode,
        },
      );
      if ((res.statusCode ?? 0) >= 400) {
        debugPrint(
          'push conversation metadata $id failed: ${res.statusCode} ${res.data}',
        );
      }
    } catch (e) {
      debugPrint('push conversation metadata $id: $e');
    }
  }

  /// Guarda exclusões até o servidor confirmá-las. Se estiver offline,
  /// a próxima sincronização tentará novamente sem ressuscitar as mensagens.
  Future<void> deleteMessages(String conversationId, List<String> ids) async {
    final scope = _local.activeScope;
    if (!_local.ownsScope(scope) || conversationId.isEmpty || ids.isEmpty) return;
    if (IdentityService.instance.provider != 'google') return;
    await _editGenerations(scope, (entries) async {
      entries.removeWhere((id, e) => e.conversation == conversationId && ids.contains(id));
    });
    await _withDeleteQueue(() async {
      final pending = await _readPendingMessageDeletes(scope);
      pending.putIfAbsent(conversationId, () => <String>{}).addAll(ids);
      await _writePendingMessageDeletes(scope, pending);
    });
    await _flushPendingMessageDeletes(scope);
  }


  Future<Map<String, Set<String>>> _readPendingMessageDeletes(LocalAccountScope scope) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_syncCacheKey(scope, _pendingDeletesPrefix));
    if (raw == null || raw.isEmpty) return <String, Set<String>>{};
    try {
      final json = jsonDecode(raw);
      if (json is! Map) return <String, Set<String>>{};
      return <String, Set<String>>{
        for (final entry in json.entries)
          if (entry.value is List)
            entry.key.toString(): (entry.value as List)
                .map((value) => value.toString())
                .where((value) => value.isNotEmpty)
                .toSet(),
      };
    } catch (error, stack) {
      logSwallowed(error, stack);
      return <String, Set<String>>{};
    }
  }

  Future<void> _writePendingMessageDeletes(
    LocalAccountScope scope, Map<String, Set<String>> pending,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    pending.removeWhere((_, ids) => ids.isEmpty);
    if (pending.isEmpty) {
      await prefs.remove(_syncCacheKey(scope, _pendingDeletesPrefix));
    } else {
      await prefs.setString(
        _syncCacheKey(scope, _pendingDeletesPrefix),
        jsonEncode(pending.map((key, value) => MapEntry(key, value.toList()))),
      );
    }
  }

  /// Serializa alterações dos tombstones para duas exclusões simultâneas
  /// nunca sobrescreverem uma à outra no SharedPreferences.
  Future<void> _withDeleteQueue(Future<void> Function() action) {
    final task = _pendingDeleteQueue.then((_) => action());
    _pendingDeleteQueue = task.catchError((Object error, StackTrace stack) {
      logSwallowed(error, stack);
    });
    return task;
  }

  Future<void> _flushPendingMessageDeletes(LocalAccountScope scope) async {
    if (!await _hasGoogleSession()) return;
    await _withDeleteQueue(() async {
      final pending = await _readPendingMessageDeletes(scope);
      for (final entry in pending.entries.toList()) {
        final remaining = pending[entry.key];
        if (remaining == null || remaining.isEmpty) continue;
        // A API aceita até 500 IDs por chamada.
        while (remaining.isNotEmpty) {
          final batch = remaining.take(500).toList();
          try {
            final res = await _client(scope).post(
              '/conversations/${Uri.encodeComponent(entry.key)}/messages/delete',
              data: {'ids': batch},
            );
            final status = res.statusCode ?? 0;
            if ((status < 200 || status >= 300) && status != 404 && status != 410) {
              debugPrint('pending deletes ${entry.key}: HTTP $status');
              break;
            }
            // 404: a conversa já não existe no servidor; não há mensagem
            // remota que precise ser excluída.
            remaining.removeAll(batch);
            await _writePendingMessageDeletes(scope, pending);
          } catch (error, stack) {
            logSwallowed(error, stack);
            break;
          }
        }
      }
    });
  }

  Map<String, dynamic> _messagePayload(Message m) => {
    'id': m.id,
    'role': m.role,
    'content': m.content,
    'conversationId': m.conversationId,
    'timestamp': m.timestamp.toUtc().toIso8601String(),
    'attachmentMetadataJson': m.attachmentMetadataJson,
    'variants': m.variants,
    'selectedVariantIndex': m.selectedVariantIndex,
    if (m.isAssistant) 'variantMetadata': m.variantMetadata,
    'isTruncated': m.isTruncated,
    'sourcesJson': m.sourcesJson,
    'artifactsJson': m.artifactsJson,
  };

  Future<void> flushConversationDeletes() async {
    final scope = _local.activeScope;
    if (!_local.ownsScope(scope) || _flushingDeletes == scope ||
        _local.pendingDeleteIds.isEmpty) {
      return;
    }
    _flushingDeletes = scope;
    try {
      if (!await _hasGoogleSession() || !_local.ownsScope(scope)) return;
      for (final id in _local.pendingDeleteIds) {
        final response = await _client(scope).delete('/conversations/${Uri.encodeComponent(id)}');
        final body = response.data;
        // Apenas uma API que confirmou o marcador durável pode dar baixa.
        if (response.statusCode == 200 && body is Map &&
            body['ok'] == true && body['deletedConversationId'] == id) {
          await _local.confirmDeletedConversation(id, scope, acknowledgedDelete: true);
        }
      }
    } catch (error, stack) {
      logSwallowed(error, stack, context: 'reenviar exclusões de conversas');
    } finally {
      if (_flushingDeletes == scope) _flushingDeletes = null;
    }
  }

  /// Recebe exclusões de outros aparelhos sem baixar o histórico inteiro.
  Future<void> syncDeletionIndex() async {
    final scope = _local.activeScope;
    if (!_local.ownsScope(scope) || _checkingDeletes == scope) return;
    _checkingDeletes = scope;
    try {
      if (!await _hasGoogleSession() || !_local.ownsScope(scope)) return;
      final response = await _client(scope).get('/conversations/sync/deletions');
      if (response.statusCode != 200 || response.data is! Map) return;
      final ids = response.data['deletedConversationIds'];
      if (ids is! List || ids.any((id) => id is! String)) return;
      for (final id in ids.cast<String>()) {
        if (!_local.ownsScope(scope)) return;
        await _local.confirmDeletedConversation(id, scope);
      }
    } catch (error, stack) {
      logSwallowed(error, stack, context: 'sincronizar exclusões');
    } finally {
      if (_checkingDeletes == scope) _checkingDeletes = null;
    }
  }

  /// Busca mudanças em uma única requisição. O fallback é para instalações
  /// ainda usando a API da Fase 2: elas continuam sincronizando normalmente.
  Future<_RemoteSyncDelta> _pullRemoteChanges(LocalAccountScope scope, Map<String, String> known) async {
    final response = await _client(scope).post(
      '/conversations/sync/pull',
      data: {'known': known},
    );
    final status = response.statusCode ?? 0;
    if (status == 404 || status == 405) {
      return _pullRemoteChangesLegacy(scope, known);
    }
    if (status < 200 || status >= 300 || response.data is! Map) {
      throw StateError('Falha na sincronização incremental: HTTP $status');
    }
    final body = Map<String, dynamic>.from(response.data as Map);
    final changed = parseRemoteConversations(status, body);
    final rawRevisions = body['revisions'];
    if (rawRevisions is! Map ||
        rawRevisions.values.any((value) => value is! String)) {
      throw const FormatException('Revisões ausentes na resposta da API');
    }
    return _RemoteSyncDelta(
      changed,
      rawRevisions.map(
        (key, value) => MapEntry(key.toString(), value.toString()),
      ),
      List<String>.from(body['deletedConversationIds'] as List? ?? const []),
    );
  }

  Future<_RemoteSyncDelta> _pullRemoteChangesLegacy(
    LocalAccountScope scope, Map<String, String> known,
  ) async {
    final res = await _client(scope).get(
      '/conversations',
      queryParameters: {'full': false},
    );
    final index = parseRemoteConversations(res.statusCode, res.data);
    final revisions = <String, String>{};
    final changed = <Map<String, dynamic>>[];
    for (final summary in index) {
      final id = (summary['id'] ?? '').toString();
      if (id.isEmpty) continue;
      final revision = (summary['syncRevision'] ?? '').toString();
      if (ConversationSyncPlanner.shouldDownload(
        revision: revision,
        lastSeenRevision: known[id],
        existsLocally: known.containsKey(id),
      )) {
        changed.add(await _pullSingleConversation(scope, id));
      }
      if (revision.isNotEmpty) revisions[id] = revision;
    }
    return _RemoteSyncDelta(changed, revisions);
  }

  Future<Map<String, dynamic>> _pullSingleConversation(LocalAccountScope scope, String id) async {
    final res = await _client(scope).get(
      '/conversations/${Uri.encodeComponent(id)}',
    );
    final status = res.statusCode ?? 0;
    if (status < 200 || status >= 300 || res.data is! Map) {
      throw StateError('Falha ao baixar conversa $id: HTTP $status');
    }
    final result = Map<String, dynamic>.from(res.data as Map);
    if (result['id']?.toString() != id || result['messages'] is! List) {
      throw const FormatException('Conversa remota incompleta');
    }
    return result;
  }

  /// Testável sem login: falhas de HTTP ou respostas malformadas não podem
  /// ser tratadas como lista vazia (sincronização concluída com sucesso).
  static List<Map<String, dynamic>> parseRemoteConversations(
    int? statusCode,
    dynamic payload,
  ) {
    final code = statusCode ?? 0;
    if (code < 200 || code >= 300) {
      throw StateError('Falha ao receber conversas: HTTP $code');
    }
    if (payload is! Map) {
      throw const FormatException('Resposta de sincronização inválida');
    }
    final data = Map<String, dynamic>.from(payload);
    if (data['conversations'] is! List) {
      throw const FormatException('Lista de conversas ausente na resposta');
    }
    final list = data['conversations'] as List<dynamic>;
    if (list.any((item) => item is! Map)) {
      throw const FormatException('Conversa inválida no payload remoto');
    }
    return list.map((e) => Map<String, dynamic>.from(e as Map)).toList();
  }

  Future<void> _mergeRemoteIntoLocal(LocalAccountScope scope, List<Map<String, dynamic>> remote) async {
    final local = ConversationService.instance;
    final pendingDeletes = await _readPendingMessageDeletes(scope);
    final prefs = await SharedPreferences.getInstance();
    for (final r in remote) {
      final id = (r['id'] ?? '').toString();
      _checkScope(scope);
      if (id.isEmpty || local.isDeleted(id)) continue;

      final remoteUpdated = _parseDate(r['updatedAt'] ?? r['updated_at']);
      final existing = local.conversationById(id);
      final deletedIds = <String>{
        ...(r['deletedMessageIds'] as List<dynamic>? ?? const []).map(
          (value) => value.toString(),
        ),
        ...?pendingDeletes[id],
      };

      if (existing != null) {
        final locallyDeleted = local
            .getMessages(id)
            .where((message) => deletedIds.contains(message.id))
            .toList();
        if (locallyDeleted.isNotEmpty) {
          await local.deleteMessages(locallyDeleted, sync: false);
        }
        // Mesmo se o local for mais novo, importa mensagens novas de outros
        // aparelhos; os campos conflitantes são resolvidos pelo updatedAt.
      }

      final title = (r['title'] ?? 'Nova conversa').toString();
      final isPinned = r['isPinned'] == true || r['is_pinned'] == true;
      final mode = r['mode']?.toString();
      final createdAt = _parseDate(r['createdAt'] ?? r['created_at']);
      final messagesRaw = r['messages'] as List<dynamic>? ?? [];

      _checkScope(scope);
      final pending = _readGenerations(prefs, scope);
      await local.applyRemoteConversation(
        id: id,
        title: title,
        isPinned: isPinned,
        mode: mode,
        modeProvided: r.containsKey('mode'),
        createdAt: createdAt,
        updatedAt: remoteUpdated,
        messages: [
          for (final raw in messagesRaw)
            if (raw is Map &&
                pending[raw['id']]?.terminal != false &&
                !deletedIds.contains((raw['id'] ?? '').toString()))
              Message(
                id: (raw['id'] ?? '').toString(),
                role: (raw['role'] ?? 'assistant').toString(),
                content: (raw['content'] ?? '').toString(),
                conversationId: id,
                timestamp: _parseDate(raw['timestamp']),
                attachmentMetadataJson: (raw['attachmentMetadataJson'] ?? '')
                    .toString(),
                variants: raw['variants'] is List
                    ? (raw['variants'] as List)
                          .map((v) => v.toString())
                          .toList()
                    : null,
                variantMetadata: raw['variantMetadata'] as List?,
                selectedVariantIndex:
                    int.tryParse(
                      (raw['selectedVariantIndex'] ?? 0).toString(),
                    ) ??
                    0,
                isTruncated: raw['isTruncated'] == true,
                sourcesJson: (raw['sourcesJson'] ?? '').toString(),
                artifactsJson: (raw['artifactsJson'] ?? '').toString(),
              ),
        ],
      );
    }
  }

  Future<Map<String, String>> _pushChangedLocalToRemote(
    LocalAccountScope scope, Map<String, String> previouslyUploaded,
    Map<String, String> revisions,
  ) async {
    final local = ConversationService.instance;
    _checkScope(scope);
    final all = [...local.pinnedConversations, ...local.recentConversations];
    final prefs = await SharedPreferences.getInstance();
    final uploaded = <String, String>{};
    for (final conv in all) {
      _checkScope(scope);
      // Um snapshot com texto parcial pode chegar depois de o servidor salvar a resposta.
      final pending = _readGenerations(prefs, scope);
      final messages = local.getMessages(conv.id).where((m) => pending[m.id]?.terminal != false);
      if (messages.isEmpty) continue;
      final digest = ConversationSyncPlanner.snapshotHash(
        id: conv.id,
        title: conv.title,
        isPinned: conv.isPinned,
        mode: conv.mode,
        updatedAt: conv.updatedAt.toUtc().toIso8601String(),
        messages: [for (final msg in messages) _messagePayload(msg)],
      );
      if (ConversationSyncPlanner.shouldUpload(
        snapshot: digest,
        lastUploadedSnapshot: previouslyUploaded[conv.id],
      )) {
        // Esta operação continua usando o merge por ID + tombstones
        // implementado na Fase 1; uma falha cancela o checkpoint.
        final revision = await pushConversation(conv.id, reportFailure: true);
        if (revision != null) revisions[conv.id] = revision;
      }
      uploaded[conv.id] = digest;
    }
    return uploaded;
  }

  static DateTime _parseDate(dynamic value) {
    if (value == null) {
      return DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    }
    if (value is int) {
      final v = value > 1000000000000 ? value : value * 1000;
      return DateTime.fromMillisecondsSinceEpoch(v, isUtc: true);
    }
    if (value is double) {
      final v = value > 1e12 ? value.toInt() : (value * 1000).toInt();
      return DateTime.fromMillisecondsSinceEpoch(v, isUtc: true);
    }
    final s = value.toString().trim();
    if (s.isEmpty) return DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    try {
      return DateTime.parse(s).toUtc();
    } catch (error, stack) {
      logSwallowed(error, stack);
      return DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    }
  }
}

class _RemoteSyncDelta {
  final List<Map<String, dynamic>> changed;
  final Map<String, String> revisions;
  final List<String> deletedIds;
  const _RemoteSyncDelta(this.changed, this.revisions, [this.deletedIds = const []]);
}
