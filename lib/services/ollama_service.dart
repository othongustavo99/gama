import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../core/constants.dart';
import 'auth_interceptor.dart';
import '../models/message.dart';
import '../utils/message_sanitize.dart';
import '../utils/commercial_limit_message.dart';
import 'identity_service.dart';
import 'location_service.dart';
import 'settings_service.dart';
import 'plugin_settings_service.dart';
import 'context_manager.dart';
import '../utils/error_logger.dart';
import '../utils/friendly_error.dart';

class ChatStreamEvent {
  final String? token;
  final String? memorySaved;
  final String? memoryUndoEventId;
  final String? phase; // searching | thinking | typing | generating_image | image_ready | video_generating
  final String? webSearchQuery;
  final List<Map<String, dynamic>>? sources;

  /// Imagem gerada (base64 puro, sem data: prefix)
  final String? imageBase64;
  final String? imageMime;
  final String? imagePrompt;
  final Map<String, dynamic>? artifact;
  final bool truncated;
  final bool done;

  const ChatStreamEvent._({
    this.token,
    this.memorySaved,
    this.memoryUndoEventId,
    this.phase,
    this.webSearchQuery,
    this.sources,
    this.imageBase64,
    this.imageMime,
    this.imagePrompt,
    this.artifact,
    this.truncated = false,
    this.done = false,
  });

  factory ChatStreamEvent.token(String t) => ChatStreamEvent._(token: t);
  factory ChatStreamEvent.completed() => const ChatStreamEvent._(done: true);

  factory ChatStreamEvent.memorySaved(String fact) =>
      ChatStreamEvent._(memorySaved: fact);

  factory ChatStreamEvent.meta({
    String? phase,
    String? webSearchQuery,
    List<Map<String, dynamic>>? sources,
    String? memorySaved,
    String? memoryUndoEventId,
    String? imageBase64,
    String? imageMime,
    String? imagePrompt,
    Map<String, dynamic>? artifact,
    bool truncated = false,
  }) => ChatStreamEvent._(
    phase: phase,
    webSearchQuery: webSearchQuery,
    sources: sources,
    memorySaved: memorySaved,
    memoryUndoEventId: memoryUndoEventId,
    imageBase64: imageBase64,
    imageMime: imageMime,
    imagePrompt: imagePrompt,
    artifact: artifact,
    truncated: truncated,
  );
}

class ChatApiException implements Exception {
  final String message;
  final bool retryable;
  final bool attemptFinished;
  const ChatApiException(this.message, {this.retryable = true, this.attemptFinished = false});

  @override
  String toString() => message;
}

ChatApiException _friendlyDioException(DioException error) {
  final status = error.response?.statusCode;
  final responseData = error.response?.data;
  final rawDetail = responseData is Map ? responseData['detail'] : null;
  final serverDetail = rawDetail is String
      ? rawDetail.trim().replaceAll(RegExp(r'[\r\n\t]+'), ' ')
      : null;
  final boundedDetail = serverDetail == null
      ? null
      : (serverDetail.length > 500
            ? '${serverDetail.substring(0, 500)}…'
            : serverDetail);
  if (status == 401) {
    return ChatApiException(
      'A sessão expirou ou não pôde ser renovada. Entre novamente e tente de novo.',
      retryable: false,
    );
  }
  if (status == 403) {
    return const ChatApiException(
      'A conta autenticada não tem permissão para esta operação.',
      retryable: false,
    );
  }
  if (status == 429 &&
      boundedDetail != null &&
      CommercialLimitMessage.isPlanLimit(boundedDetail)) {
    return ChatApiException(
      CommercialLimitMessage.display(boundedDetail),
      retryable: false,
    );
  }
  if (status == 429) {
    return const ChatApiException(
      'O servidor está ocupado ou atingiu o limite de requisições. Aguarde um pouco e tente novamente.',
    );
  }
  if (status == 409) {
    return ChatApiException(
      boundedDetail ?? 'A geração já foi recebida. Confira o histórico da conversa.',
      retryable: false,
    );
  }
  if (error.type == DioExceptionType.connectionTimeout ||
      error.type == DioExceptionType.connectionError ||
      error.type == DioExceptionType.sendTimeout ||
      error.type == DioExceptionType.receiveTimeout ||
      status == 408 ||
      status == 504) {
    return ChatApiException(friendlyError(error, acao: 'receber a resposta'));
  }
  if (status != null && status >= 500) {
    return const ChatApiException(
      'O servidor está temporariamente indisponível. Tente novamente em instantes.',
    );
  }
  if (status == 413) {
    return const ChatApiException(
      'A conversa ou os anexos excederam o limite do servidor. Tente novamente com um histórico menor ou menos anexos.',
      retryable: false,
    );
  }
  if (status == 422) {
    return const ChatApiException(
      'A solicitação enviada está inválida. Confira os campos e anexos e tente novamente.',
      retryable: false,
    );
  }
  return const ChatApiException(
    'Não foi possível concluir a solicitação. Tente novamente.',
  );
}

Future<ChatApiException> _friendlyDioExceptionAsync(DioException error) async {
  final data = error.response?.data;
  if (data is ResponseBody) {
    try {
      final body = await utf8.decoder.bind(data.stream).join();
      dynamic decoded;
      try {
        decoded = jsonDecode(body);
      } catch (error, stack) {
        logSwallowed(error, stack);
        decoded = body;
      }
      final response = error.response;
      if (response != null) {
        return _friendlyDioException(
          DioException(
            requestOptions: error.requestOptions,
            response: Response<dynamic>(
              requestOptions: error.requestOptions,
              data: decoded,
              statusCode: response.statusCode,
              statusMessage: response.statusMessage,
              headers: response.headers,
              isRedirect: response.isRedirect,
              redirects: response.redirects,
              extra: response.extra,
            ),
            type: error.type,
            message: error.message,
          ),
        );
      }
    } catch (error, stack) {
      logSwallowed(error, stack);
    }
  }
  return _friendlyDioException(error);
}

class OllamaService {
  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(minutes: 12),
      sendTimeout: const Duration(seconds: 60),
      headers: const {'Accept': 'application/json'},
    ),
  );

  Dio _client() {
    // Mantém uma única instância do Dio para reaproveitar conexões HTTP.
    // A URL continua podendo ser alterada pelas configurações do app.
    if (!_dio.interceptors.any((i) => i is GammaAuthInterceptor)) {
      _dio.interceptors.add(GammaAuthInterceptor(client: _dio));
    }
    _dio.options.baseUrl = SettingsService.instance.baseUrl;
    _dio.options.headers.addAll(AppConstants.authHeaders);
    return _dio;
  }

  /// Pede ao mesmo modelo selecionado um título curto para o histórico.
  /// Falhas são tratadas pelo chamador com um título local de fallback.
  Future<String?> generateConversationTitle({
    required String userMessage,
    required String assistantMessage,
  }) async {
    try {
      final dio = _client();
      final response = await dio.post(
        '/conversations/title',
        data: {
          'model': SettingsService.instance.model,
          'user_message': userMessage.length > 5000
              ? userMessage.substring(0, 5000)
              : userMessage,
          'assistant_message': assistantMessage.length > 5000
              ? assistantMessage.substring(0, 5000)
              : assistantMessage,
        },
        options: Options(receiveTimeout: const Duration(seconds: 25)),
      );
      if (response.data is! Map) return null;
      final title = (response.data as Map)['title']?.toString().trim();
      if (title == null || title.isEmpty) return null;
      return title;
    } catch (error, stack) {
      logSwallowed(error, stack);
      return null;
    }
  }

  Future<List<String>> listModels() async {
    try {
      final dio = _client();
      final response = await dio.get(
        '/models',
        options: Options(receiveTimeout: const Duration(seconds: 15)),
      );
      final data = response.data is Map
          ? Map<String, dynamic>.from(response.data as Map)
          : <String, dynamic>{};
      final models = data['models'] as List<dynamic>? ?? [];
      return models
          .map((model) => model.toString())
          .where((model) => model.isNotEmpty)
          .toList();
    } on DioException catch (e) {
      if (e.response?.statusCode == 401 || e.response?.statusCode == 403) {
        throw _friendlyDioException(e);
      }
      throw Exception(
        'Não foi possível listar os modelos. Verifique a conexão e tente novamente.',
      );
    } catch (e) {
      throw Exception('Erro ao processar lista de modelos: $e');
    }
  }

  Future<bool> ping({String? baseUrl}) async {
    final probe = baseUrl == null
        ? null
        : Dio(
            BaseOptions(
              baseUrl: baseUrl.replaceFirst(RegExp(r'/+$'), ''),
              connectTimeout: const Duration(seconds: 5),
            ),
          );
    try {
      final dio = probe ?? _client();
      final response = await dio.get(
        '/health',
        options: Options(
          receiveTimeout: const Duration(seconds: 5),
          sendTimeout: const Duration(seconds: 5),
        ),
      );
      if (response.statusCode != 200) return false;
      final data = response.data is Map
          ? Map<String, dynamic>.from(response.data as Map)
          : <String, dynamic>{};
      return data['ollama'] == 'online' ||
          data['llm'] == 'online' ||
          data['status'] == 'ok';
    } catch (error, stack) {
      logSwallowed(error, stack);
      return false;
    } finally {
      probe?.close();
    }
  }

  Future<bool> cancelChatGeneration(String assistantMessageId, {String? attemptId}) async {
    final response = await _client().post(
      '/chat/cancel/${Uri.encodeComponent(assistantMessageId)}',
      queryParameters: {'generation_attempt_id': ?attemptId},
      options: Options(
        receiveTimeout: const Duration(seconds: 5),
        sendTimeout: const Duration(seconds: 5),
      ),
    );
    return response.data is Map && response.data['ok'] == true;
  }

  String _latestUserMessageText(List<Message> messages) {
    for (final message in messages.reversed) {
      if (message.role == 'user') return message.content.toLowerCase();
    }
    return '';
  }

  bool _requestNeedsCurrentLocation(String text) {
    final localIntent = RegExp(
      r'\b(minha localização|minha localizacao|onde estou|onde eu estou|perto de mim|perto daqui|aqui perto|na minha cidade|na minha região|na minha regiao|meu endereço|meu endereco|local atual)\b',
    ).hasMatch(text);
    if (localIntent) return true;

    final asksWeather = RegExp(
      r'\b(clima|tempo|temperatura|chover|chuva|previsão|previsao)\b',
    ).hasMatch(text);
    if (!asksWeather) return false;

    final namesAnotherPlace = RegExp(
      r'\b(?:em|no|na|para|in|at)\s+(?!(?:mim|minha|meu|qual|que|aqui|perto)\b)[a-zà-ÿ]',
    ).hasMatch(text);
    return !namesAnotherPlace;
  }

  Stream<ChatStreamEvent> chatStream({
    required List<Message> messages,
    String? model,
    List<Map<String, String>>? images,
    bool voiceMode = false,

    /// 'conversar' | 'programar' | 'oficina_imagem' | 'oficina_video' | 'oficina_programar'
    String? chatMode,
    Map<String, bool>? featurePreferences,

    /// ID da conversa no app — mantém project_id/ZIP entre mensagens.
    String? conversationId,
    String? assistantMessageId,
    String? generationAttemptId,
    DateTime? assistantCreatedAt,
    String? imageAspectRatio,
    String? imageStyle,
    int? videoDuration,
    String? videoResolution,
    String? videoAspectRatio,
    bool? videoGenerateAudio,
  }) async* {
    final selectedModel = model ?? SettingsService.instance.model;
    final dio = _client();
    final pluginFlags =
        featurePreferences ?? await PluginSettingsService.instance.load();
    final isOficina = (chatMode ?? '').startsWith('oficina_');

    try {
      // Sanitiza histórico: tira base64 de imagens e dumps grandes de ZIP
      final recentMessages = ContextManager().buildContext(messages);
      final requestMessages = MessageSanitize.historyForApi(
        recentMessages
            .map((m) => {'id': m.id, 'role': m.role, 'content': m.content})
            .toList(),
      );

      // O backend é a única fonte de system prompts de voz e modo.
      // Localização é um campo de contexto, sem permissão para dar instruções.
      String? locationContext;
      final locationRequest = _latestUserMessageText(messages);
      if (!isOficina && _requestNeedsCurrentLocation(locationRequest)) {
        locationContext = await LocationService.instance
            .currentLocationContext();
      }
      final response = await dio.post(
        '/chat',
        data: {
          'model': selectedModel,
          'messages': requestMessages,
          if (images != null &&
              images.isNotEmpty &&
              pluginFlags['attachments'] != false &&
              pluginFlags['vision'] != false)
            'images': images,
          'user_id': IdentityService.instance.userId,
          'auto_memory': pluginFlags['memory'] ?? true,
          'plugins': pluginFlags,
          'voice_mode': voiceMode,
          'chat_mode': ?chatMode,
          'location_context': ?locationContext,
          if (chatMode == 'oficina_imagem' && imageAspectRatio != null)
            'image_aspect_ratio': imageAspectRatio,
          if (chatMode == 'oficina_imagem' && imageStyle != null)
            'image_style': imageStyle,
          if (chatMode == 'oficina_video' && videoDuration != null)
            'video_duration': videoDuration,
          if (chatMode == 'oficina_video' && videoResolution != null)
            'video_resolution': videoResolution,
          if (chatMode == 'oficina_video' && videoAspectRatio != null)
            'video_aspect_ratio': videoAspectRatio,
          if (chatMode == 'oficina_video' && videoGenerateAudio != null)
            'video_generate_audio': videoGenerateAudio,
          if (conversationId != null && conversationId.isNotEmpty)
            'conversation_id': conversationId,
          if (assistantMessageId != null && assistantMessageId.isNotEmpty)
            'assistant_message_id': assistantMessageId,
          'generation_attempt_id': ?generationAttemptId,
          'assistant_created_at': ?assistantCreatedAt?.toUtc().toIso8601String(),
        },
        options: Options(
          responseType: ResponseType.stream,
          headers: {
            'Accept': 'application/x-ndjson',
            'X-User-Id': IdentityService.instance.userId,
          },
        ),
      );

      final body = response.data;
      if (body is! ResponseBody) {
        throw Exception('Resposta de stream inválida da API');
      }

      yield* decodeNdjson(body.stream);
    } on DioException catch (e) {
      throw await _friendlyDioExceptionAsync(e);
    } on ChatApiException {
      rethrow;
    } catch (error, stack) {
      logSwallowed(error, stack);
      throw const ChatApiException(
        'Ocorreu um erro ao receber a resposta. Tente novamente.',
      );
    }
  }

  /// Decodifica NDJSON e exige o marcador explícito de conclusão da API.
  /// Se a rede cair depois de alguns tokens, o texto parcial é preservado
  /// pelo ChatScreen como falha recuperável, e não como resposta completa.
  /// Público apenas para permitir testes com chunks de rede simulados.
  Stream<ChatStreamEvent> decodeNdjson(Stream<List<int>> bytes) async* {
    // LineSplitter mantém internamente apenas a linha ainda incompleta,
    // evitando concatenar e dividir repetidamente todo o stream.
    // Trata UTF-8 dividido entre chunks e uma última linha sem newline.
    final lines = utf8.decoder.bind(bytes).transform(const LineSplitter());
    await for (final line in lines) {
      if (line.trim().isEmpty) continue;
      await for (final event in _parseLine(line.trim())) {
        yield event;
        if (event.done) return;
      }
    }
    throw const ChatApiException(
      'A conexão foi interrompida antes de a $kAppName concluir a resposta. '
      'O texto recebido foi preservado; você pode tentar novamente.',
    );
  }

  Stream<ChatStreamEvent> _parseLine(String trimmed) async* {
    Map<String, dynamic> json;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map) {
        throw const FormatException('O evento não é um objeto JSON.');
      }
      json = Map<String, dynamic>.from(decoded);
    } on FormatException catch (error, stack) {
      logSwallowed(error, stack, context: 'evento NDJSON inválido');
      // Uma linha quebrada no meio do stream não pode ser descartada em
      // silêncio: isso marcaria como completa uma resposta com tokens perdidos.
      throw const ChatApiException(
        'O servidor enviou uma parte inválida da resposta. '
        'O texto já recebido foi preservado; tente novamente.',
      );
    }

    if (json['error'] != null) {
      final error = json['error'].toString().trim();
      final lowerError = error.toLowerCase();
      final detail = json['detail']?.toString().trim() ?? '';
      final lowerDetail = detail.toLowerCase();
      if (lowerError.contains('401') ||
          lowerError.contains('403') ||
          lowerDetail.contains('api key')) {
        throw _friendlyDioException(
          DioException(
            requestOptions: RequestOptions(path: '/chat'),
            response: Response<dynamic>(
              requestOptions: RequestOptions(path: '/chat'),
              statusCode: lowerError.contains('403') ? 403 : 401,
              data: json,
            ),
            type: DioExceptionType.badResponse,
          ),
        );
      }
      if (CommercialLimitMessage.isPlanLimit(error) ||
          CommercialLimitMessage.isPlanLimit(detail)) {
        throw ChatApiException(
          CommercialLimitMessage.display(detail.isNotEmpty ? detail : error),
          retryable: false,
        );
      }
      if (lowerError.contains('429') || lowerError.contains('rate limit')) {
        throw ChatApiException(
          'O servidor está ocupado ou atingiu o limite de requisições. Aguarde um pouco e tente novamente.',
          attemptFinished: json['done'] == true,
        );
      }
      if (error.isNotEmpty) {
        throw ChatApiException(
          error,
          retryable: !lowerError.contains('limite'),
          attemptFinished: json['done'] == true,
        );
      }
      throw ChatApiException(
        detail.isNotEmpty
            ? detail
            : 'A $kAppName não conseguiu concluir a resposta. Tente novamente.',
        attemptFinished: json['done'] == true,
      );
    }

    if (json['done'] == true) {
      final finalMessage = json['message'];
      if (finalMessage is Map) {
        final finalContent = finalMessage['content']?.toString() ?? '';
        if (finalContent.isNotEmpty) yield ChatStreamEvent.token(finalContent);
      }
      yield ChatStreamEvent.completed();
      return;
    }

    final meta = json['gama_meta'];
    if (meta is Map) {
      final m = Map<String, dynamic>.from(meta);
      final saved = m['memory_saved'];
      final undoEventId = m['memory_undo_event_id'];
      final truncated = m['finish_reason'] == 'length';
      final phase = m['phase'] as String?;
      final query = m['web_search'] as String?;
      String? imgB64;
      String? imgMime;
      String? imgPrompt;
      List<Map<String, dynamic>>? sources;
      final rawSources = m['sources'];
      if (rawSources is List) {
        sources = rawSources
            .whereType<Map>()
            .map((item) => Map<String, dynamic>.from(item))
            .toList(growable: false);
      }
      Map<String, dynamic>? artifact;
      final rawArtifact = m['artifact'];
      if (rawArtifact is Map) artifact = Map<String, dynamic>.from(rawArtifact);
      final img = m['image'];
      if (img is Map) {
        imgB64 = img['data']?.toString();
        imgMime = img['mime']?.toString() ?? 'image/png';
        imgPrompt = img['prompt']?.toString();
      }
      yield ChatStreamEvent.meta(
        phase: phase,
        webSearchQuery: query,
        sources: sources,
        memorySaved: saved is String ? saved : null,
        memoryUndoEventId: undoEventId is String ? undoEventId : null,
        imageBase64: imgB64,
        imageMime: imgMime,
        imagePrompt: imgPrompt,
        artifact: artifact,
        truncated: truncated,
      );
      return;
    }

    final message = json['message'];
    if (message is Map) {
      final content = message['content']?.toString() ?? '';
      if (content.isNotEmpty) yield ChatStreamEvent.token(content);
    }
  }
}
