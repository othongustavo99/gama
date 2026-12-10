import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:file_picker/file_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import 'package:image_picker/image_picker.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../widgets/gama_floating_page.dart';
import '../widgets/gama_cyberpunk_overlay.dart';

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:pasteboard/pasteboard.dart';

import '../core/gama_page_route.dart';
import '../core/gama_colors.dart';
import 'voice_mode_screen.dart';
import '../core/design_tokens.dart';
import '../core/constants.dart';
import '../core/image_reference_intent.dart';
import '../models/message.dart';
import '../models/pending_generation.dart';
import '../models/code_artifact.dart';
import '../models/oficina_kind.dart';
import '../services/attachment_service.dart';
import '../services/conversation_service.dart';
import '../services/conversation_sync_service.dart';
import '../services/memory_service.dart';
import '../services/local_account_scope.dart';
import '../services/identity_service.dart';
import '../services/ollama_service.dart';
import 'library_screen.dart';
import 'settings_screen.dart';
import 'commercial_screen.dart';
import 'code_diff_screen.dart';
import '../widgets/message_content.dart';
import '../widgets/chat_status_indicator.dart';
import '../widgets/chat_composer.dart';
import '../widgets/artifact_status_list.dart';
import '../widgets/code_artifact_panel.dart';
import '../widgets/windows_conversation_shortcuts.dart';
import '../widgets/empty_state.dart';
import '../widgets/loading_skeleton.dart';
import '../services/settings_service.dart';
import '../services/download_service.dart';
import '../utils/message_sanitize.dart';
import '../utils/commercial_limit_message.dart';
import '../services/tts_service.dart';
import '../services/plugin_settings_service.dart';
import 'oficina_screen.dart';
import '../utils/error_logger.dart';
import '../utils/friendly_error.dart';
import '../utils/speech_recovery_policy.dart';
import '../utils/generation_session.dart';
import '../utils/chat_history_window.dart';
import '../utils/chat_message_presentation.dart';
import '../utils/local_calendar.dart';
import '../utils/chat_scroll_policy.dart';
import '../utils/chat_generation_clock.dart';
import '../utils/stream_display_filter.dart';
import '../utils/speech_reveal_buffer.dart';

import 'package:flutter/rendering.dart';

class ChatScreen extends StatefulWidget {
  final String conversationId;
  final bool persistentSidebar;

  /// Quando definido, a conversa opera em modo Oficina (criação focada).
  final OficinaKind? oficinaKind;
  final String? initialPrompt;

  /// Optional, read-only reference for the Oficina's code review.
  final String? codeComparisonBase;
  final String? codeComparisonLanguage;

  const ChatScreen({
    super.key,
    required this.conversationId,
    this.persistentSidebar = false,
    this.oficinaKind,
    this.initialPrompt,
    this.codeComparisonBase,
    this.codeComparisonLanguage,
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final TextEditingController _controller = TextEditingController();
  final FocusNode _composerFocusNode = FocusNode();
  final ScrollController _scrollController = ScrollController();
  final OllamaService _ollama = OllamaService();
  final ConversationService _service = ConversationService.instance;
  final MemoryService _memory = MemoryService();

  List<Message> _messages = [];
  String? _selectedMessageId;
  Widget? _windowsCodePanel;
  bool _artifactRouteOpen = false;
  bool _stoppingGeneration = false;
  ConversationStopController? _windowsStopController;
  final _codeFilesCache = <String, (String, List<CodeArtifactFile>)>{};
  bool get _isWindows =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
  // Paginação de apresentação: mantém todas as mensagens no Hive e na API.
  final ChatHistoryWindow _historyWindow = ChatHistoryWindow();
  String? _newMessageAnimationId;
  Timer? _clearMessagesTimer;
  final ChatGenerationClock _generationClock = ChatGenerationClock();
  Duration get _generationElapsed => _generationClock.value;
  String _imageAspectRatio = 'Auto';
  String _imageStyle = 'Automático';
  String _generationImageAspectRatio = '1:1';
  int _videoDuration = 5;
  String _videoResolution = '480p';
  String _videoAspectRatio = '16:9';
  bool _videoGenerateAudio = true;
  final Map<String, String> _beforeByMessageId = {};
  String? _pendingBeforePath;
  Future<void>? _imageSettingsReady;

  Future<void> _loadImageSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      setState(() {
        _imageAspectRatio = prefs.getString('oficina_image_ratio') ?? 'Auto';
        _imageStyle = prefs.getString('oficina_image_style') ?? 'Automático';
      });
    } catch (error, stack) {
      logSwallowed(error, stack, context: 'carregar ajustes de imagem');
    }
  }

  Future<String> _resolveImageRatio(
    String text,
    List<ProcessedAttachment> pending,
  ) async {
    if (_imageAspectRatio != 'Auto') {
      return _imageAspectRatio;
    }
    final ratio = RegExp(r'(?<!\d)(1:1|16:9|9:16|4:3|3:4|3:2|2:3)(?!\d)')
        .firstMatch(text);
    if (ratio != null) return ratio.group(1)!;
    if (RegExp(
      r'\b(vertical|stories?|reels?|tiktok|shorts?)\b',
      caseSensitive: false,
    ).hasMatch(text)) {
      return '9:16';
    }
    if (RegExp(
      r'\b(horizontal|paisagem|widescreen|panor[aâ]mic[oa])\b',
      caseSensitive: false,
    ).hasMatch(text)) {
      return '16:9';
    }
    if (RegExp(
      r'\b(quadrad[oa]|square)\b',
      caseSensitive: false,
    ).hasMatch(text)) {
      return '1:1';
    }
    final path = pending
        .where((a) => a.isNativeImage)
        .map((a) => a.sourcePath)
        .whereType<String>()
        .firstOrNull;
    if (path != null) {
      try {
        final codec = await instantiateImageCodec(
          await File(path).readAsBytes(),
          targetWidth: 256,
        );
        try {
          final frame = await codec.getNextFrame();
          final ratio = frame.image.width / frame.image.height;
          frame.image.dispose();
          final options = ['1:1', '16:9', '9:16', '4:3', '3:4', '3:2', '2:3'];
          double distance(String value) {
            final parts = value.split(':');
            return (int.parse(parts[0]) / int.parse(parts[1]) - ratio).abs();
          }

          options.sort((a, b) => distance(a).compareTo(distance(b)));
          return options.first;
        } finally {
          codec.dispose();
        }
      } catch (error, stack) {
        logSwallowed(error, stack);
      }
    }
    return '1:1';
  }

  Future<void> _saveImageSetting(String key, String value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, value);
    } catch (error, stack) {
      logSwallowed(error, stack, context: 'salvar ajustes de imagem');
    }
  }

  bool _isLoading = false;
  // Protege o intervalo assíncrono entre o clique/Enter e o início do stream.
  bool _submittingMessage = false;
  String _streamPhase = '';
  final Map<String, List<Map<String, dynamic>>> _artifactsByMessageId = {};
  final Map<String, String> _videoPathsByArtifactId = {};
  DateTime? _lastAutoScrollAt;
  bool _scrollCallbackScheduled = false;
  bool _pendingForceScroll = false;
  bool _showScrollToBottom = false;
  final GlobalKey _composerLayoutKey = GlobalKey();
  double _composerHeight = 0;
  bool _composerMeasurementPending = false;
  static const _headerControlHeight = 46.0;
  static const _headerVerticalPadding = 6.0;
  static const _messageInset = 12.0;
  final ValueNotifier<String> _streamingText = ValueNotifier<String>('');
  final ValueNotifier<String> _voiceReplyDisplayedText = ValueNotifier<String>(
    '',
  );
  String? _voiceReplyDisplayMessageId;
  int? _streamRevealFrame;
  final Queue<int> _streamRevealQueue = Queue<int>();
  StringBuffer _streamDisplayedBuffer = StringBuffer();
  final SpeechRevealBuffer _speechReveal = SpeechRevealBuffer();
  final Map<String, GlobalKey> _messageKeys = <String, GlobalKey>{};
  bool _messageKeyPruneScheduled = false;
  StringBuffer _streamRawText = StringBuffer();
  final GamaStreamDisplayFilter _streamDisplayFilter =
      GamaStreamDisplayFilter();
  String _streamSearchQuery = '';
  bool _followStream = true;
  Timer? _voiceAutoSendTimer;
  Timer? _draftSaveTimer;
  bool _restoringDraft = false;
  bool _draggingFiles = false;
  bool _voiceConversationMode = false;
  double _voiceSoundLevel = 0;
  bool _voiceMutedByUser = false;

  /// Mantém a tela de voz acoplada ao STT/TTS existente, sem duplicar sessão.
  Future<void> _openVoiceMode() async {
    if (widget.oficinaKind != null) return;
    if (!_voiceConversationMode) await _toggleVoiceConversation();
    if (!mounted || !_voiceConversationMode) return;
    try {
      await Navigator.of(context).push<void>(
        GamaPageRoute<void>(
          builder: (_) => VoiceModeScreen(
            isListening: () => _micArmed && _isListening,
            isReconnecting: () => _micArmed && !_isListening,
            isSpeaking: () => _isSpeaking,
            isPreparingSpeech: () =>
                !_isSpeaking && !_isLoading && TtsService.instance.isBusy,
            isProcessing: () => _isLoading,
            soundLevel: () => _voiceSoundLevel,
            transcript: () =>
                (_isSpeaking || _isLoading) &&
                    _voiceReplyDisplayedText.value.isNotEmpty
                ? _voiceReplyDisplayedText.value
                : _controller.text,
            onToggleMic: _toggleVoiceMicrophone,
            onInterrupt: _toggleVoiceConversation,
          ),
        ),
      );
    } finally {
      if (mounted && _voiceConversationMode) {
        await _toggleVoiceConversation();
      }
    }
  }

  bool _titleGenerationInProgress = false;
  final Map<String, List<Map<String, dynamic>>> _sourcesByMessageId = {};
  final Map<String, List<String>> _activityByMessageId = {};
  final Set<String> _truncatedMessageIds = <String>{};
  StreamSubscription<ChatStreamEvent>? _streamSubscription;
  Future<void>? _assistantPersistence;
  // Cada geração recebe um token de sessão: callbacks de streams cancelados
  // nunca devem finalizar ou sobrescrever uma geração mais recente.
  final GenerationSession _generation = GenerationSession();

  /// Arquivos anexados (ainda não enviados)
  final List<ProcessedAttachment> _attachments = [];

  /// True enquanto um anexo (esp. ZIP) está sendo processado/indexado.
  bool _processingAttachment = false;
  bool _showSlashSuggestions = false;
  bool _attachmentProcessingFailed = false;
  int _attachmentsInProgress = 0;
  Completer<void>? _attachmentsReady;
  bool _waitingForAttachment = false;
  String? _processingLabel;
  final _attachmentService = AttachmentService();
  final SpeechToText _speech = SpeechToText();
  bool _speechReady = false;
  bool _isListening = false;
  bool _micArmed = false;

  // Buffer permanente do STT. Enquanto o botão estiver ativado, este texto
  // nunca é apagado por silêncio nem pela troca automática de sessão do Android.
  String _speechConfirmed = '';
  String _speechPartial = '';
  String _speechLastFinalText = '';
  int _speechSessionId = 0;
  bool _speechRestartScheduled = false;
  Timer? _speechRestartTimer;
  final SpeechRecoveryPolicy _speechRecovery = SpeechRecoveryPolicy();

  GamaMode _mode = GamaMode.programar;
  bool _speakNextReply = false;
  StreamingSpeechSession? _liveSpeech;
  final List<Future<void>> _pendingGeneratedImages = <Future<void>>[];
  bool _isSpeaking = false;
  int _manualSpeechEpoch = 0;
  String? _failedAssistantMessageId;
  String? _chatErrorMessage;
  bool _failedRequestRetryable = true;
  bool _firstTokenReceived = false;
  Message? _regeneratingAssistantMessage;
  String? _lastAttemptId;
  Message? _regeneratingUserMessage;
  String? _retryRawText;
  List<ProcessedAttachment> _retryAttachments = <ProcessedAttachment>[];

  // Quando a resposta foi solicitada por voz, o texto recebido fica
  // retido até o áudio realmente começar. Depois, ele é revelado em blocos
  // conforme cada trecho de áudio começa a tocar.
  bool _voiceResponsePending = false;
  String _voiceResponseBuffer = '';

  @override
  void initState() {
    super.initState();
    _mode = SettingsService.instance.mode;
    SettingsService.instance.addListener(_onModeSettingsChanged);
    if (widget.initialPrompt != null) _controller.text = widget.initialPrompt!;
    _imageSettingsReady = _loadImageSettings();
    _loadMessages();
    ConversationSyncService.instance.recoveredMessage.addListener(_onRecoveredConversation);
    unawaited(ConversationSyncService.instance.syncPendingGenerations());
    _controller.addListener(_queueDraftSave);
    _controller.addListener(_updateSlashSuggestions);
    unawaited(_restoreDraft());
    _initSpeech();
    _scrollController.addListener(_handleScrollChange);
  }

  void _onModeSettingsChanged() {
    if (!mounted || widget.oficinaKind != null) return;
    final selected = SettingsService.instance.mode;
    if (_mode != selected) setState(() => _mode = selected);
  }

  void _updateSlashSuggestions() {
    final show = _controller.text.startsWith('/') && !_isLoading;
    if (show != _showSlashSuggestions && mounted) {
      setState(() => _showSlashSuggestions = show);
    }
  }

  void _selectSlashCommand(String command) {
    _controller.value = TextEditingValue(
      text: command,
      selection: TextSelection.collapsed(offset: command.length),
    );
    _composerFocusNode.requestFocus();
  }

  Future<void> _restoreDraft() async {
    final draft = _service.draftFor(widget.conversationId);
    if (!mounted ||
        _controller.text.isNotEmpty ||
        draft == null ||
        draft.isEmpty) {
      return;
    }
    _restoringDraft = true;
    _controller.value = TextEditingValue(
      text: draft,
      selection: TextSelection.collapsed(offset: draft.length),
    );
    _restoringDraft = false;
  }

  void _queueDraftSave() {
    if (_restoringDraft) return;
    _draftSaveTimer?.cancel();
    _draftSaveTimer = Timer(const Duration(milliseconds: 180), () {
      unawaited(_persistDraft());
    });
  }

  Future<void> _persistDraft([String? draftValue]) async {
    try {
      final text = draftValue ?? _controller.text;
      await _service.saveDraft(widget.conversationId, text);
    } catch (error, stack) {
      logSwallowed(error, stack);
    }
  }

  Future<void> _pasteClipboardContent() async {
    // Ctrl+V sempre deve permitir texto no rascunho, mesmo durante a resposta.
    // Apenas novos anexos ficam bloqueados durante geração/preparação.
    final allowMedia = !_isLoading && !_waitingForAttachment;
    try {
      final files = allowMedia ? await Pasteboard.files() : <String>[];
      if (files.isNotEmpty) {
        for (final path in files) {
          await _addPath(path);
        }
        return;
      }
      final image = allowMedia ? await Pasteboard.image : null;
      if (image != null && image.isNotEmpty) {
        final path =
            '${Directory.systemTemp.path}${Platform.pathSeparator}'
            'gama-clipboard-${DateTime.now().microsecondsSinceEpoch}.png';
        await File(path).writeAsBytes(image, flush: true);
        await _addPath(path);
        return;
      }
    } catch (error, stack) {
      logSwallowed(error, stack);
      // Clipboard text fallback remains available if the image format is absent.
    }

    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.isEmpty) return;
    final value = _controller.value;
    final selection = value.selection;
    final start = selection.isValid ? selection.start : value.text.length;
    final end = selection.isValid ? selection.end : value.text.length;
    final nextText = value.text.replaceRange(start, end, text);
    _controller.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: start + text.length),
    );
  }

  Future<void> _handleDroppedFiles(DropDoneDetails detail) async {
    if (_isLoading || _waitingForAttachment) return;
    setState(() => _draggingFiles = false);
    for (final file in detail.files) {
      if (file.path.isNotEmpty) await _addPath(file.path);
    }
  }

  void _handleScrollChange() {
    if (!_scrollController.hasClients) return;
    final position = _scrollController.position;
    final nearBottom = ChatScrollPolicy.nearEnd(
      position.pixels,
      position.maxScrollExtent,
    );
    _nearBottomCache = nearBottom;
    if (nearBottom && (_isLoading || _isSpeaking)) _followStream = true;
    final show = !nearBottom;
    if (show == _showScrollToBottom) return;
    _showScrollToBottom = show;
    if (mounted) setState(() {});
  }

  bool _nearBottomCache = true;

  bool _handleListScrollNotification(ScrollNotification notification) {
    // Touch drag, mouse wheel e trackpad devem interromper o auto-follow.
    // Scroll programático para o fim não é uma interação do usuário.
    final userDragging =
        notification is ScrollStartNotification &&
        notification.dragDetails != null;
    final userMovingUp =
        notification is UserScrollNotification &&
        notification.direction == ScrollDirection.forward;
    if ((_isLoading || _isSpeaking) && (userDragging || userMovingUp)) {
      _followStream = false;
    }
    return false;
  }

  void _loadEarlierMessages() {
    final total = _messages.length;
    if (!_historyWindow.hasOlder(total)) return;
    final position = _scrollController.hasClients
        ? _scrollController.position
        : null;
    final previousOffset = position?.pixels ?? 0.0;
    final previousMax = position?.maxScrollExtent ?? 0.0;
    _followStream = false;
    setState(() => _historyWindow.loadEarlier(total));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final updated = _scrollController.position;
      _scrollController.jumpTo(
        ChatScrollPolicy.restoredOffset(
          oldOffset: previousOffset,
          oldMaxExtent: previousMax,
          newMaxExtent: updated.maxScrollExtent,
          minExtent: updated.minScrollExtent,
        ),
      );
    });
  }

  void _queueStreamText(String text) {
    _streamRawText.write(text);
    final visible = _streamDisplayFilter.append(text);
    if (visible.isEmpty) return;
    _streamRevealQueue.addAll(visible.runes);
    _scheduleStreamReveal();
  }

  void _scheduleStreamReveal() {
    _streamRevealFrame ??= SchedulerBinding.instance.scheduleFrameCallback(
      _revealStreamFrame,
    );
  }

  void _revealStreamFrame(Duration _) {
    _streamRevealFrame = null;
    if (!mounted) return;

    // Tokens normais aparecem no próximo frame. Um bloco grande é drenado
    // proporcionalmente ao que chegou, em vez de seguir uma taxa fixa.
    final pending = _streamRevealQueue.length;
    final reduceMotion =
        MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    final count = pending <= 256 || reduceMotion
        ? pending
        : (pending / 2).ceil();
    for (var i = 0; i < count; i++) {
      _streamDisplayedBuffer.writeCharCode(_streamRevealQueue.removeFirst());
    }
    _streamingText.value = _streamDisplayedBuffer.toString();
    if (_streamRevealQueue.isNotEmpty) _scheduleStreamReveal();
    if (_followStream) _scrollToBottom(followStream: true);
  }

  void _resetStreamReveal() {
    final frame = _streamRevealFrame;
    if (frame != null) {
      SchedulerBinding.instance.cancelFrameCallbackWithId(frame);
    }
    _streamRevealFrame = null;
    _streamRevealQueue.clear();
    _streamDisplayedBuffer = StringBuffer();
  }

  // Conserva chaves visíveis e das mensagens mais recentes. Mensagens antigas
  // recebem uma chave novamente quando o ListView precisa montá-las.
  GlobalKey _messageKeyFor(String messageId) {
    final key = _messageKeys.putIfAbsent(messageId, () => GlobalKey());
    if (_messageKeys.length > 140 && !_messageKeyPruneScheduled) {
      _messageKeyPruneScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _messageKeyPruneScheduled = false;
        if (mounted) _pruneMessageKeys();
      });
    }
    return key;
  }

  void _pruneMessageKeys() {
    if (_messageKeys.length <= 120) return;
    final recentStart = _messages.length > 80 ? _messages.length - 80 : 0;
    final recent = _messages.skip(recentStart).map((m) => m.id).toSet();
    _messageKeys.removeWhere(
      (id, key) => !recent.contains(id) && key.currentContext == null,
    );
  }

  void _scrollToMessageTop(String messageId) {
    final key = _messageKeyFor(messageId);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = key.currentContext;
      if (!mounted || target == null) return;
      Scrollable.ensureVisible(
        target,
        alignment: 0.02,
        duration: (MediaQuery.maybeOf(context)?.disableAnimations ?? false)
            ? Duration.zero
            : const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    });
  }

  String _fallbackConversationTitle(String prompt) {
    final cleaned = prompt
        .replaceAll(RegExp(r'https?://\S+'), '')
        .replaceAll(RegExp(r'[`*_#>\[\]()]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final words = cleaned
        .split(' ')
        .where((word) => word.isNotEmpty)
        .take(5)
        .toList();
    if (words.isEmpty) return 'Nova conversa';
    if (words.length < 3) return words.join(' ');
    return words.join(' ');
  }

  Future<void> _ensureConversationTitle({
    required String userMessage,
    required String assistantMessage,
  }) async {
    if (_titleGenerationInProgress) return;
    final conversation = _service.conversationById(widget.conversationId);
    final isUntitled =
        conversation != null &&
        (conversation.title == 'Nova conversa' ||
            (widget.oficinaKind != null &&
                conversation.title == widget.oficinaKind!.conversationTitle));
    if (conversation == null || !isUntitled) return;
    _titleGenerationInProgress = true;
    try {
      final generated = await _ollama.generateConversationTitle(
        userMessage: userMessage,
        assistantMessage: assistantMessage,
      );
      final title = (generated == null || generated.trim().isEmpty)
          ? _fallbackConversationTitle(userMessage)
          : generated
                .trim()
                .replaceAll(RegExp(r'[\r\n"`]'), '')
                .split(RegExp(r'\s+'))
                .take(7)
                .join(' ');
      if (title.isNotEmpty && mounted) {
        final latest = _service.conversationById(widget.conversationId);
        if (latest != null &&
            (latest.title == 'Nova conversa' ||
                (widget.oficinaKind != null &&
                    latest.title == widget.oficinaKind!.conversationTitle))) {
          await _service.renameConversation(widget.conversationId, title);
        }
      }
    } finally {
      _titleGenerationInProgress = false;
    }
  }

  Future<void> _continueResponse() async {
    if (_isLoading) return;
    _controller.text = 'Continue a resposta anterior de onde parou, sem repetir o que já foi explicado.';
    await _sendMessage();
  }

  Future<void> _sendImageFollowup(String prompt) async {
    if (prompt.trim().isEmpty || _isLoading) return;
    _controller.text = prompt;
    await _sendMessage();
  }

  Future<void> _editGeneratedImage(String? path) async {
    if (_isLoading || _submittingMessage) return;
    if (path == null || !await File(path).exists()) {
      _snack('Não encontrei a imagem.');
      return;
    }
    try {
      final attachment = await _attachmentService.processFile(path);
      if (!mounted || _isLoading || !attachment.isNativeImage) return;
      setState(() {
        _attachments
          ..removeWhere((a) => a.isNativeImage)
          ..add(attachment);
      });
      _controller.clear();
      _composerFocusNode.requestFocus();
    } catch (error, stack) {
      logSwallowed(error, stack);
      _snack('Não consegui anexar a imagem para edição.');
    }
  }

  Future<void> _varyGeneratedImage(String? path, String prompt) async {
    if (_isLoading || _submittingMessage) return;
    if (path == null || !await File(path).exists()) {
      _snack('Não encontrei a imagem anterior para criar uma variação.');
      return;
    }
    try {
      final attachment = await _attachmentService.processFile(path);
      if (!mounted || _isLoading || _submittingMessage) return;
      if (!attachment.isNativeImage) {
        _snack('Não consegui preparar a imagem anterior para variação.');
        return;
      }
      setState(() {
        _attachments
          ..removeWhere((a) => a.isNativeImage)
          ..add(attachment);
      });
      await _sendImageFollowup(prompt);
    } catch (error, stack) {
      logSwallowed(error, stack);
      _snack('Não consegui usar a imagem anterior como referência.');
    }
  }

  void _draftCodeFollowUp(String prompt) {
    if (!mounted || _isLoading) return;
    final current = _controller.text;
    final text = current.trim().isEmpty ? prompt : '$current\n\n$prompt';
    _controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _composerFocusNode.requestFocus();
  }

  Future<void> _chooseCodeLanguage() async {
    final language = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final name in const [
                'Dart',
                'Python',
                'JavaScript',
                'TypeScript',
                'Java',
                'C#',
                'Go',
                'Rust',
              ])
                ActionChip(
                  label: Text(name),
                  onPressed: () => Navigator.pop(context, name),
                ),
            ],
          ),
        ),
      ),
    );
    if (language != null) {
      _draftCodeFollowUp(
        'Converta o código da resposta anterior para $language, preservando o comportamento.',
      );
    }
  }

  void _startGenerationClock() => _generationClock.start();

  void _stopGenerationClock() => _generationClock.stop();

  /// Um tick do contador reconstrói somente este pequeno indicador.
  Widget _timedStreamStatus() => ValueListenableBuilder<Duration>(
    valueListenable: _generationClock,
    builder: (context, _, _) => ChatStatusIndicator(label: _streamStatusLabel),
  );

  String get _elapsedLabel {
    final seconds = _generationElapsed.inSeconds;
    return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
  }

  String _precedingUserPrompt(int index) {
    for (var i = index - 1; i >= 0; i--) {
      if (_messages[i].isUser) return _rawUserPrompt(_messages[i]);
    }
    return '';
  }

  static final RegExp _imageFilePattern = RegExp(
    r'\[gama_image_file\]\s*mime:[^\n]+\s*path:([^\n]+)\s*\[/gama_image_file\]',
  );

  List<String> _imagePathsFromContent(String content) => _imageFilePattern
      .allMatches(content)
      .map((match) => match.group(1)!.trim())
      .toList();

  String? _imagePathFromContent(String content) =>
      _imagePathsFromContent(content).lastOrNull;

  String _imagePrompt(Message message, String? path, int index) =>
      message.artifacts
          .where((a) => a['kind'] == 'image' && a['local_path'] == path)
          .map((a) => a['prompt']?.toString())
          .whereType<String>()
          .lastOrNull ??
      _precedingUserPrompt(index);

  String? _beforeImageFor(Message message, String? path) =>
      message.artifacts
          .where((a) => a['kind'] == 'image' && a['local_path'] == path)
          .map((a) => a['before_path']?.toString())
          .whereType<String>()
          .lastOrNull ??
      _beforeByMessageId[message.id];

  bool _looksLikeImageEditRequest(String text) =>
      ImageReferenceIntent.requiresPreviousImage(
        text,
        strict: widget.oficinaKind == OficinaKind.imagem,
      );

  String? _latestGeneratedImagePath() {
    for (final message in _messages.reversed) {
      if (!message.isAssistant) continue;
      final path = _imagePathFromContent(message.content);
      if (path != null && path.isNotEmpty && File(path).existsSync()) {
        return path;
      }
    }
    return null;
  }

  Future<void> _toggleVoiceConversation() async {
    if (_voiceConversationMode && _isLoading) {
      await _stopGeneration();
      if (mounted) {
        _voiceMutedByUser = false;
        unawaited(_resumeVoiceConversation());
      }
      return;
    }
    if (_voiceConversationMode && (_isSpeaking || TtsService.instance.isBusy)) {
      // Interrupção por toque durante a reprodução: para a fala, mantém o
      // modo de voz ativo e reabre o microfone para a próxima mensagem.
      try {
        await TtsService.instance.stop();
      } catch (error, stack) {
        logSwallowed(error, stack);
      }
      if (mounted) setState(() => _isSpeaking = false);
      _micArmed = false;
      _speechSessionId++;
      try {
        await _speech.stop();
      } catch (error, stack) {
        logSwallowed(error, stack);
      }
      if (mounted) setState(() => _isListening = false);
      await _toggleListen();
      if (mounted && _micArmed) _snack('Resposta interrompida. Pode falar.');
      return;
    }
    if (_voiceConversationMode) {
      _voiceConversationMode = false;
      _voiceMutedByUser = false;
      _cancelSpeechRestart();
      _voiceAutoSendTimer?.cancel();
      _voiceAutoSendTimer = null;
      _micArmed = false;
      _speechSessionId++;
      _speechRestartScheduled = false;
      try {
        await _speech.stop();
      } catch (error, stack) {
        logSwallowed(error, stack);
      }
      try {
        await TtsService.instance.stop();
      } catch (error, stack) {
        logSwallowed(error, stack);
      }
      if (mounted) {
        setState(() {
          _isListening = false;
          _isSpeaking = false;
        });
        _snack('Conversa por voz encerrada.');
      }
      return;
    }
    _voiceConversationMode = true;
    _voiceMutedByUser = false;
    if (mounted) setState(() {});
    if (!_micArmed) await _toggleListen();
    if (!mounted) return;
    if (_micArmed) {
      _snack(
        'Conversa por voz ativada. Toque no ícone para interromper a fala ou encerrar.',
      );
    } else {
      _voiceConversationMode = false;
      setState(() {});
      _snack(
        'Não foi possível iniciar a conversa por voz. Verifique a permissão e a disponibilidade do microfone.',
      );
    }
  }

  Future<void> _toggleVoiceMicrophone() async {
    await _toggleListen();
    _voiceMutedByUser = !_micArmed;
  }

  Future<void> _sendMessageWithVoiceReply() async {
    if (_controller.text.trim().isEmpty && _attachments.isEmpty) return;
    _speakNextReply = true;
    await _sendMessage();
  }

  Future<void> _resumeVoiceConversation() async {
    if (!mounted ||
        !_voiceConversationMode ||
        _isLoading ||
        _micArmed ||
        _voiceMutedByUser) {
      return;
    }
    try {
      await _toggleListen();
    } catch (error, stack) {
      logSwallowed(error, stack);
    }
  }

  String _citationMarkdown(String messageId, String content) {
    final sources = _sourcesByMessageId[messageId] ?? const [];
    if (sources.isEmpty || !content.contains('[')) return content;
    final chunks = content.split(RegExp(r'(```[\s\S]*?```)'));
    for (var i = 0; i < chunks.length; i++) {
      if (chunks[i].startsWith('```')) continue;
      chunks[i] = chunks[i].replaceAllMapped(
        RegExp(r'\[(\d{1,2})\](?!\s*\()'),
        (match) {
          final sourceIndex = int.tryParse(match.group(1) ?? '') ?? 0;
          if (sourceIndex < 1 || sourceIndex > sources.length) {
            return match.group(0)!;
          }
          final url = Uri.tryParse(
            sources[sourceIndex - 1]['url']?.toString() ?? '',
          );
          if (url == null || !{'http', 'https'}.contains(url.scheme)) {
            return match.group(0)!;
          }
          return '[${match.group(1)}](${url.toString()})';
        },
      );
    }
    return chunks.join();
  }

  void _showPendingImagePreview(ProcessedAttachment attachment) {
    final path = attachment.sourcePath;
    if (path == null || path.isEmpty) return;
    showDialog<void>(
      context: context,
      builder: (dialogContext) => Dialog(
        backgroundColor: context.gama.surfaceElevated,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 520,
                  maxHeight: 560,
                ),
                child: Image.file(
                  File(path),
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) =>
                      const Text('Não foi possível abrir esta imagem.'),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                attachment.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => Navigator.pop(dialogContext),
                  child: const Text('Fechar'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Junta o trecho confirmado com o parcial da sessão atual.
  /// O parcial nunca substitui o que já foi confirmado.
  void _applySpeechToField() {
    final confirmed = _speechConfirmed.trimRight();
    final partial = _speechPartial.trim();
    final separator = confirmed.isEmpty || partial.isEmpty ? '' : ' ';
    final combined = '$confirmed$separator$partial'.trimLeft();
    if (_controller.text == combined) return;
    _controller.value = _controller.value.copyWith(
      text: combined,
      selection: TextSelection.collapsed(offset: combined.length),
      composing: TextRange.empty,
    );
  }

  String _normalizeSpeechText(String value) {
    return value.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  /// Só acrescenta um resultado que ainda não foi confirmado.
  /// Não faz "overlap" de palavras: palavras repetidas pelo usuário são
  /// válidas e não devem ser removidas pelo algoritmo.
  void _appendSpeechConfirmed(String value) {
    final text = _normalizeSpeechText(value);
    if (text.isEmpty) return;

    final confirmed = _normalizeSpeechText(_speechConfirmed);
    if (confirmed.isEmpty) {
      _speechConfirmed = text;
    } else {
      _speechConfirmed = '$confirmed $text';
    }
  }

  void _flushSpeechPartial() {
    final partial = _speechPartial.trim();
    _speechPartial = '';
    if (partial.isEmpty) {
      _applySpeechToField();
      return;
    }
    _appendSpeechConfirmed(partial);
    _applySpeechToField();
  }

  Future<void> _initSpeech() async {
    try {
      _speechReady = await _speech.initialize(
        onStatus: (status) {
          if (!mounted || !_micArmed) return;
          debugPrint('speech status: $status (armed=$_micArmed)');
          if (status == 'listening') {
            _cancelSpeechRestart();
            _speechRecovery.reset();
            if (!_isListening) setState(() => _isListening = true);
          } else if (status == 'done' || status == 'notListening') {
            if (_isListening) setState(() => _isListening = false);
            // O fim normal da sessão (silêncio) não consome tentativas.
            _scheduleSpeechRestart();
          }
        },
        onError: (error) {
          debugPrint('speech error: $error');
          if (!_micArmed || !mounted) return;
          _handleSpeechFailure(permanent: error.permanent);
        },
        debugLogging: kDebugMode,
      );
      if (mounted) setState(() {});
    } catch (e, stack) {
      logSwallowed(e, stack, context: 'preparar o microfone');
      _speechReady = false;
    }
  }

  void _cancelSpeechRestart() {
    _speechRestartTimer?.cancel();
    _speechRestartTimer = null;
    _speechRestartScheduled = false;
  }

  void _handleSpeechFailure({required bool permanent}) {
    if (!_micArmed || !mounted) return;
    final delay = _speechRecovery.recordFailure(permanent: permanent);
    if (delay == null) {
      _cancelSpeechRestart();
      _micArmed = false;
      _speechSessionId++;
      _flushSpeechPartial();
      setState(() => _isListening = false);
      _snack(
        permanent
            ? 'O acesso ao microfone foi negado ou não está disponível. Confira as permissões e ative novamente.'
            : 'Não foi possível restabelecer o microfone. Toque para tentar novamente.',
      );
      return;
    }
    if (_isListening) setState(() => _isListening = false);
    _scheduleSpeechRestart(delay: delay, replaceExisting: true);
  }

  void _scheduleSpeechRestart({
    Duration delay = const Duration(milliseconds: 850),
    bool replaceExisting = false,
  }) {
    if (!_micArmed || !mounted) return;
    if (_speechRestartScheduled && !replaceExisting) return;
    _cancelSpeechRestart();
    _speechRestartScheduled = true;
    final sessionId = _speechSessionId;
    _speechRestartTimer = Timer(delay, () async {
      _speechRestartTimer = null;
      if (!mounted || !_micArmed || sessionId != _speechSessionId) {
        _speechRestartScheduled = false;
        return;
      }
      // O Android pode entregar o finalResult um pouco depois de "done".
      _flushSpeechPartial();
      try {
        await _speech.stop();
      } catch (error, stack) {
        logSwallowed(error, stack);
      }
      if (!mounted || !_micArmed || sessionId != _speechSessionId) {
        _speechRestartScheduled = false;
        return;
      }
      _speechRestartScheduled = false;
      await _resumeListenIfArmed();
    });
  }

  Future<void> _resumeListenIfArmed() async {
    if (!_micArmed || !mounted || !_speechReady) return;
    try {
      _flushSpeechPartial();
      _speechLastFinalText = '';
      await _startListenSession();
    } catch (e, stack) {
      logSwallowed(e, stack, context: 'reconexão de voz');
      _handleSpeechFailure(permanent: false);
    }
  }

  Future<void> _startListenSession() async {
    if (!_micArmed || !_speechReady) return;

    final sessionId = ++_speechSessionId;
    _flushSpeechPartial();
    _speechLastFinalText = '';

    Future<void> listen() async {
      await _speech.listen(
        listenOptions: SpeechListenOptions(
          localeId: 'pt_BR',
          partialResults: true,
          cancelOnError: false,
          listenMode: ListenMode.dictation,
          listenFor: const Duration(minutes: 30),
          // O Android pode ignorar valores longos e encerrar por silêncio.
          // onStatus faz a reabertura automática enquanto _micArmed == true.
          pauseFor: const Duration(seconds: 2),
        ),
        onResult: (result) => _onSpeechResult(result, sessionId),
        onSoundLevelChange: (level) {
          if (!mounted || sessionId != _speechSessionId) return;
          // Valor relativo retornado pela plataforma, não volume calibrado.
          _voiceSoundLevel = ((level + 25) / 55).clamp(0.0, 1.0).toDouble();
        },
      );
    }

    try {
      await listen();
    } catch (error, stack) {
      logSwallowed(error, stack);
      try {
        await _speech.stop();
      } catch (error, stack) {
        logSwallowed(error, stack);
      }
      try {
        await listen();
      } catch (e, stack) {
        logSwallowed(e, stack, context: 'iniciar reconhecimento de voz');
        _handleSpeechFailure(permanent: false);
        return;
      }
    }

    if (mounted && _micArmed && sessionId == _speechSessionId) {
      // O botão pode estar armado enquanto a plataforma reconecta.
      setState(() => _isListening = _speech.isListening);
    }
  }

  void _onSpeechResult(dynamic result, int sessionId) {
    if (!mounted || !_micArmed || sessionId != _speechSessionId) return;

    final words = _normalizeSpeechText(
      (result.recognizedWords as String?) ?? '',
    );
    final isFinal = result.finalResult == true;

    if (words.isEmpty) {
      if (isFinal) {
        // Ao ficar em silêncio o Android costuma entregar um finalResult
        // VAZIO. Antes o parcial era zerado aqui e o texto ainda não
        // confirmado sumia do campo. Agora ele é promovido a confirmado.
        _flushSpeechPartial();
      }
      return;
    }

    if (isFinal) {
      // O final substitui o parcial da mesma sessão. Portanto nunca
      // adicionamos parcial + final, o que era uma das fontes de duplicação.
      if (words.toLowerCase() != _speechLastFinalText.toLowerCase()) {
        _speechLastFinalText = words;
        _appendSpeechConfirmed(words);
      }
      _speechPartial = '';
    } else {
      // partialResults é cumulativo dentro da sessão. Apenas substituímos
      // o parcial visual; o texto confirmado permanece intacto.
      _speechPartial = words;
    }

    _applySpeechToField();

    if (_voiceConversationMode && isFinal && words.isNotEmpty && !_isLoading) {
      _voiceAutoSendTimer?.cancel();
      _voiceAutoSendTimer = Timer(const Duration(milliseconds: 450), () {
        _voiceAutoSendTimer = null;
        if (!mounted ||
            !_voiceConversationMode ||
            _isLoading ||
            _controller.text.trim().isEmpty) {
          return;
        }
        _speakNextReply = true;
        unawaited(_sendMessage());
      });
    }

    // Se o Android marcou a sessão como final enquanto o botão ainda está
    // ligado, o próximo status fará a troca automática sem desligar o mic.
  }

  Future<void> _toggleListen() async {
    if (!_speechReady) {
      await _initSpeech();
      if (!_speechReady) {
        _snack(
          'Microfone indisponível.\n'
          'Windows: Configurações → Fala → Português (Brasil)\n'
          'e permita o microfone para o app.',
        );
        return;
      }
    }

    if (_micArmed || _isListening) {
      // Só aqui o usuário desligou o microfone. Silêncio nunca entra neste
      // caminho: enquanto o botão estiver ligado, _micArmed continua true.
      _micArmed = false;
      _speechSessionId++;
      _cancelSpeechRestart();
      _speechRecovery.reset();
      _flushSpeechPartial();
      try {
        await _speech.stop();
      } catch (error, stack) {
        logSwallowed(error, stack);
      }
      if (mounted) setState(() => _isListening = false);
      return;
    }

    // Início: o texto que já estava no campo vira a base permanente.
    _speechConfirmed = _controller.text;
    _speechPartial = '';
    _speechLastFinalText = '';
    _speechSessionId++;
    _cancelSpeechRestart();
    _speechRecovery.reset();
    _micArmed = true;
    if (mounted) setState(() => _isListening = true);

    try {
      await _startListenSession();
    } catch (e, stack) {
      _micArmed = false;
      if (mounted) setState(() => _isListening = false);
      _showActionError(
        e,
        stack,
        acao: 'iniciar o microfone',
        retry: _toggleListen,
      );
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final controller = WindowsConversationShortcuts.stopControllerOf(context);
    if (identical(controller, _windowsStopController)) return;
    _windowsStopController?.detach(this);
    _windowsStopController = controller;
    controller?.attach(
      this,
      () => _isLoading || _isSpeaking,
      () => unawaited(_stopGeneration()),
    );
  }

  @override
  void didUpdateWidget(covariant ChatScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.conversationId != widget.conversationId) {
      ConversationSyncService.instance.releaseGeneration(_lastAttemptId);
      _lastAttemptId = null;
      _manualSpeechEpoch++;
      _speechReveal.reset();
      _voiceReplyDisplayMessageId = null;
      _voiceReplyDisplayedText.value = '';
      unawaited(TtsService.instance.stop());
      _generation.invalidate();
      _stopGenerationClock();
      _streamSubscription?.cancel();
      _resetStreamReveal();
      _streamRawText = StringBuffer();
      _streamDisplayFilter.reset();
      _streamingText.value = '';
      _streamSearchQuery = '';
      _isLoading = false;
      _chatErrorMessage = null;
      _failedAssistantMessageId = null;
      _firstTokenReceived = false;
      _regeneratingAssistantMessage = null;
      _regeneratingUserMessage = null;
      _attachments.clear();
      _micArmed = false;
      _speechConfirmed = '';
      _speechPartial = '';
      _speechLastFinalText = '';
      _speechSessionId++;
      _cancelSpeechRestart();
      try {
        _speech.stop();
      } catch (error, stack) {
        logSwallowed(error, stack);
      }
      _isListening = false;
      _loadMessages();
      unawaited(ConversationSyncService.instance.syncPendingGenerations());
    }
  }

  void _onRecoveredConversation() {
    final recovered = ConversationSyncService.instance.recoveredMessage.value;
    if (!mounted || _isLoading || recovered.conversation != widget.conversationId) return;
    if (_failedAssistantMessageId == recovered.message) {
      _failedAssistantMessageId = null;
      _lastAttemptId = null;
      _chatErrorMessage = null;
      _retryRawText = null;
      _retryAttachments = <ProcessedAttachment>[];
    }
    _loadMessages();
  }

  void _loadMessages() {
    setState(() {
      _selectedMessageId = null;
      _windowsCodePanel = null;
      _codeFilesCache.clear();
      _messages = _service.getMessages(widget.conversationId);
      _artifactsByMessageId.clear();
      _sourcesByMessageId.clear();
      _activityByMessageId.clear();
      _truncatedMessageIds.clear();
      _beforeByMessageId.clear();
      for (final message in _messages) {
        _showVariantMetadata(message);
      }
      _messageKeys.clear();
      _historyWindow.reset();
      _followStream = true;
      _nearBottomCache = true;
    });
    _scrollToBottom(force: true);
  }

  void _scrollToBottom({bool force = false, bool followStream = false}) {
    // O stream pode emitir dezenas de tokens por segundo. Coalescemos os
    // callbacks e limitamos animações automáticas para evitar trepidação.
    if (_scrollCallbackScheduled) {
      _pendingForceScroll = _pendingForceScroll || force;
      return;
    }
    if (!force) {
      final now = DateTime.now();
      final last = _lastAutoScrollAt;
      if (last != null &&
          now.difference(last) < const Duration(milliseconds: 120)) {
        return;
      }
      _lastAutoScrollAt = now;
    }
    _scrollCallbackScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollCallbackScheduled = false;
      final effectiveForce = force || _pendingForceScroll;
      _pendingForceScroll = false;
      if (!mounted || !_scrollController.hasClients) return;
      final position = _scrollController.position;
      if (ChatScrollPolicy.shouldFollow(
        forced: effectiveForce,
        userFollowing: _followStream && (followStream || _nearBottomCache),
      )) {
        if (effectiveForce &&
            !(MediaQuery.maybeOf(context)?.disableAnimations ?? false)) {
          _scrollController.animateTo(
            position.maxScrollExtent,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
          );
        } else {
          // Não empilhar dezenas de animações concorrentes por segundo.
          _scrollController.jumpTo(position.maxScrollExtent);
        }
      }
    });
  }

  Map<String, dynamic>? _readAttachmentMetadata(Message message) {
    final encoded = message.attachmentMetadataJson.trim();
    if (encoded.isEmpty) return null;
    try {
      final decoded = jsonDecode(encoded);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (error, stack) {
      logSwallowed(error, stack);
    }
    return null;
  }

  String _rawUserPrompt(Message message) {
    final metadata = _readAttachmentMetadata(message);
    final rawText = metadata?['rawText'];
    if (rawText is String) return rawText;
    final marker = message.content.indexOf('Anexos para análise:');
    return marker < 0
        ? message.content
        : message.content.substring(0, marker).trim();
  }

  List<GeneratedImageData> _messageImageAttachments(Message message) {
    if (!message.isUser) return const [];
    final attachments = _readAttachmentMetadata(message)?['attachments'];
    if (attachments is! List) return const [];
    return attachments
        .whereType<Map>()
        .map((raw) {
          final item = Map<String, dynamic>.from(raw);
          if (item['kind']?.toString() != AttachmentKind.image.name) {
            return null;
          }
          final path = (item['libraryPath'] ?? item['sourcePath'] ?? '')
              .toString();
          if (path.isEmpty) return null;
          return GeneratedImageData(
            mime: (item['mimeType'] ?? 'image/jpeg').toString(),
            filePath: path,
          );
        })
        .whereType<GeneratedImageData>()
        .toList(growable: false);
  }

  String _encodeAttachmentMetadata(
    String rawText,
    List<ProcessedAttachment> attachments,
  ) {
    final saved = attachments.map((a) {
      final hasStableReference = RegExp(
        r'\[(?:project_id|video_artifact_id):',
        caseSensitive: false,
      ).hasMatch(a.contentForModel);
      return <String, dynamic>{
        'name': a.name,
        'ext': a.ext,
        'kind': a.kind.name,
        'contentForModel': hasStableReference ? a.contentForModel : '',
        'label': a.label,
        'bytes': a.bytes,
        'sourcePath': a.sourcePath,
        'libraryPath': a.libraryPath,
        'mimeType': a.mimeType,
      };
    }).toList();
    return jsonEncode({'rawText': rawText, 'attachments': saved});
  }

  Future<List<ProcessedAttachment>> _restoreAttachmentsForMessage(
    Message message,
  ) async {
    final metadata = _readAttachmentMetadata(message);
    final rawAttachments = metadata?['attachments'];
    if (rawAttachments is! List || rawAttachments.isEmpty) {
      return <ProcessedAttachment>[];
    }

    final restored = <ProcessedAttachment>[];
    for (final item in rawAttachments) {
      if (item is! Map) continue;
      final data = Map<String, dynamic>.from(item);
      final name = (data['name'] ?? 'anexo').toString();
      final ext = (data['ext'] ?? '').toString();
      final sourcePath = (data['sourcePath'] ?? '').toString();
      final libraryPath = (data['libraryPath'] ?? '').toString();
      final path = sourcePath.isNotEmpty && File(sourcePath).existsSync()
          ? sourcePath
          : libraryPath;
      final label = (data['label'] ?? name).toString();
      final bytes = int.tryParse((data['bytes'] ?? 0).toString()) ?? 0;
      final mime = data['mimeType']?.toString();
      final savedContent = (data['contentForModel'] ?? '').toString();
      final kindName = (data['kind'] ?? 'other').toString();
      final kind = AttachmentKind.values.firstWhere(
        (value) => value.name == kindName,
        orElse: () => AttachmentKind.other,
      );
      final hasStableReference = RegExp(
        r'\[(?:project_id|video_artifact_id):',
        caseSensitive: false,
      ).hasMatch(savedContent);

      // ZIP/PDF/vídeo já indexado: reutiliza o identificador remoto, sem fazer upload duplicado.
      if (hasStableReference) {
        restored.add(
          ProcessedAttachment(
            name: name,
            ext: ext,
            kind: kind,
            contentForModel: savedContent,
            label: label,
            bytes: bytes,
            sourcePath: path.isEmpty ? null : path,
            mimeType: mime,
          )..libraryPath = libraryPath.isEmpty ? null : libraryPath,
        );
        continue;
      }

      if (path.isNotEmpty && await File(path).exists()) {
        final attachment = await _attachmentService.processFile(path);
        attachment.libraryPath = libraryPath.isEmpty ? null : libraryPath;
        restored.add(attachment);
        continue;
      }
      throw StateError(
        'O anexo "$name" não está disponível neste dispositivo. Anexe-o novamente para regenerar.',
      );
    }
    return restored;
  }

  String get _streamStatusLabel => _voiceResponsePending
      ? '$kAppName ainda está respondendo'
      : _chatStatusLabel;

  String get _chatStatusLabel {
    if (_streamPhase.startsWith('artifact_generating:')) {
      final completed = _streamPhase.substring('artifact_generating:'.length);
      return 'Gerando arquivos · $completed concluídos';
    }
    switch (_streamPhase) {
      case 'searching':
        return _streamSearchQuery.isEmpty
            ? 'Buscando na web…'
            : 'Buscando: $_streamSearchQuery…';
      case 'project_analyzing':
        return _generationElapsed.inSeconds < 3
            ? 'Lendo arquivos do projeto… · $_elapsedLabel'
            : _generationElapsed.inSeconds < 8
            ? 'Mapeando dependências… · $_elapsedLabel'
            : 'Resumindo arquivos e pontos de entrada… · $_elapsedLabel';
      case 'generating_image':
        return _looksLikeImageEditRequest(
              _precedingUserPrompt(_messages.length),
            )
            ? 'Editando imagem…'
            : 'Criando imagem…';
      case 'image_analyzing':
        return 'Analisando imagem…';
      case 'video_queued':
        return 'Na fila · $_elapsedLabel';
      case 'video_generating':
        return 'Gerando vídeo · $_elapsedLabel';
      case 'video_downloading':
        return 'Salvando vídeo · $_elapsedLabel';
      case 'video_analyzing':
        return 'Analisando quadros do vídeo…';
      case 'video_editing':
        return 'Criando versão editada…';
      case 'video_improving':
        return 'Aprimorando vídeo…';
      case 'artifact_preparing':
        return 'Organizando arquivos solicitados…';
      case 'artifact_generating':
        return 'Gerando o conteúdo dos arquivos… · $_elapsedLabel';
      case 'artifact_validating':
        return 'Validando o pacote para download…';
      case 'thinking':
        return _generationElapsed.inSeconds < 3
            ? 'Analisando seu pedido…'
            : _generationElapsed.inSeconds < 8
            ? 'Preparando uma resposta…'
            : 'Ainda estou trabalhando na resposta… · $_elapsedLabel';
      case 'typing':
        return 'Escrevendo a resposta…';
      default:
        return '$kAppName está respondendo…';
    }
  }

  void _recordActivity(String phase, {String? query}) {
    if (_messages.isEmpty || !_messages.last.isAssistant) return;
    final messageId = _messages.last.id;
    final label = switch (phase) {
      'searching' =>
        query == null || query.isEmpty
            ? 'Pesquisou na web'
            : 'Pesquisou: $query',
      'project_analyzing' => 'Leu arquivos do projeto',
      'generating_image' || 'image_analyzing' => 'Trabalhou com uma imagem',
      'video_queued' ||
      'video_generating' ||
      'video_downloading' => 'Gerou um vídeo',
      'video_analyzing' => 'Analisou o vídeo',
      'video_editing' => 'Editou o vídeo',
      'video_improving' => 'Aprimorou o vídeo',
      'artifact_preparing' => 'Preparou a entrega dos arquivos',
      'artifact_generating' => 'Gerou arquivos',
      'artifact_validating' => 'Validou o pacote gerado',
      _ => null,
    };
    if (label == null) return;
    final steps = _activityByMessageId.putIfAbsent(messageId, () => <String>[]);
    if (query != null && steps.isNotEmpty && steps.last == 'Pesquisou na web') {
      steps[steps.length - 1] = label;
      return;
    }
    if (steps.isEmpty || steps.last != label) steps.add(label);
  }

  Future<void> _selectResponseVariant(Message message, int index) async {
    if (_isLoading || index < 0 || index >= message.variants.length) return;
    setState(() {
      message.selectVariant(index);
      _showVariantMetadata(message);
      _windowsCodePanel = null;
      _voiceReplyDisplayMessageId = null;
    });
    await _service.updateMessageContent(message, message.content);
  }

  void _showVariantMetadata(Message message) {
    final id = message.id;
    final sources = message.sources;
    _sourcesByMessageId[id] = sources;
    _activityByMessageId[id] = [if (sources.isNotEmpty) 'Pesquisou na web'];
    _artifactsByMessageId[id] = message.artifacts
        .where((a) => a['kind'] != 'image' || a['artifact_id'] != null)
        .toList();
    _beforeByMessageId.remove(id);
    if (message.isTruncated) {
      _truncatedMessageIds.add(id);
    } else {
      _truncatedMessageIds.remove(id);
    }
    _codeFilesCache.remove(id);
  }

  void _discardVariant(Message? message) {
    if (message == null) return;
    message.discardCurrentVariant();
    _showVariantMetadata(message);
  }

  bool _canReusePrompt(Message message) {
    if (!message.isUser) return false;
    if (_readAttachmentMetadata(message) != null) return true;
    final content = message.content;
    // Histórico antigo sem metadados confiáveis não deve ser reenviado incompleto.
    return !content.contains('Anexos para análise:') &&
        !content.contains('[arquivo:') &&
        !content.contains('[project_id:') &&
        !content.contains('[gama_image]') &&
        !content.contains('[gama_image_file]');
  }

  Future<void> _editAndResend(Message message, int index) async {
    if (_isLoading ||
        !_canReusePrompt(message) ||
        index < 0 ||
        index >= _messages.length) {
      return;
    }
    final editController = TextEditingController(text: _rawUserPrompt(message));
    final edited = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: context.gama.surfaceElevated,
        title: Text(
          'Editar mensagem',
          style: TextStyle(color: context.gama.textPrimary),
        ),
        content: SizedBox(
          width: 560,
          child: TextField(
            controller: editController,
            autofocus: true,
            minLines: 3,
            maxLines: 12,
            style: TextStyle(color: context.gama.textPrimary),
            decoration: const InputDecoration(
              hintText: 'Edite o pedido para a $kAppName',
              border: OutlineInputBorder(),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, editController.text.trim()),
            child: const Text('Reenviar'),
          ),
        ],
      ),
    );
    editController.dispose();
    if (!mounted || edited == null || edited.trim().isEmpty) return;
    if (index >= _messages.length || _messages[index].id != message.id) return;

    List<ProcessedAttachment> restored;
    try {
      restored = await _restoreAttachmentsForMessage(message);
    } catch (e, stack) {
      _showActionError(e, stack, acao: 'recuperar os anexos');
      return;
    }
    if (!mounted) return;

    final isLastTurn =
        index == _messages.length - 2 && _messages.last.isAssistant;
    final displayText = AttachmentService.buildDisplayMessage(
      edited.trim(),
      restored,
    );
    if (isLastTurn) {
      final assistant = _messages.last;
      // Persiste as versões atuais antes de abrir a nova variante.
      await _service.updateMessageContent(assistant, assistant.content);
      message.beginNewVariant(
        initialContent: displayText.isEmpty ? edited.trim() : displayText,
      );
      message.attachmentMetadataJson = restored.isEmpty
          ? ''
          : _encodeAttachmentMetadata(edited.trim(), restored);
      assistant.beginNewVariant();
      setState(() {
        _controller.text = edited.trim();
        _attachments
          ..clear()
          ..addAll(restored);
        _attachmentProcessingFailed = false;
        _chatErrorMessage = null;
        _failedAssistantMessageId = null;
        _regeneratingAssistantMessage = assistant;
        _regeneratingUserMessage = message;
      });
      await _service.updateMessageContent(
        message,
        message.content,
        sync: false,
      );
      await _sendMessage();
      return;
    }

    // Ramificação segura: preserva a conversa original e todos os turnos
    // posteriores. O novo ramo recebe cópias das mensagens até a edição;
    // ids novos garantem sincronização independente entre dispositivos.
    final original = _service.conversationById(widget.conversationId);
    final branch = await _service.createDetachedConversation(
      title: 'Ramo · ${original?.title ?? 'Conversa'}',
      mode: original?.mode,
    );
    await _service.copyMessagesToBranch(
      sourceMessages: _messages.take(index).toList(),
      targetConversationId: branch.id,
    );
    if (!mounted) return;
    if (restored.isNotEmpty) {
      _snack(
        'Ramo criado. Reanexe os arquivos do pedido editado antes de enviar.',
      );
    }
    // Anexos não são transportados automaticamente para outro chat:
    // o texto editado fica como rascunho, sem simular envio de anexos.
    await Navigator.of(context).push(
      GamaPageRoute<void>(
        builder: (_) => ChatScreen(
          conversationId: branch.id,
          persistentSidebar: false,
          oficinaKind: widget.oficinaKind,
          initialPrompt: edited.trim(),
        ),
      ),
    );
  }

  Future<void> _regenerateResponse(int assistantIndex) async {
    if (_isLoading ||
        assistantIndex != _messages.length - 1 ||
        assistantIndex <= 0 ||
        !_messages[assistantIndex].isAssistant) {
      return;
    }
    final prompt = _messages[assistantIndex - 1];
    if (!_canReusePrompt(prompt)) {
      _snack(
        'Esta mensagem antiga não tem referências recuperáveis dos anexos. Anexe os arquivos novamente para regenerar.',
      );
      return;
    }

    List<ProcessedAttachment> restored;
    try {
      restored = await _restoreAttachmentsForMessage(prompt);
    } catch (e, stack) {
      _showActionError(e, stack, acao: 'recuperar os anexos');
      return;
    }
    if (!mounted) return;

    final assistant = _messages[assistantIndex];
    // Salva a versão selecionada antes de criar outra variante.
    if (assistant.isInBox) {
      await _service.updateMessageContent(assistant, assistant.content);
    }
    assistant.beginNewVariant();
    setState(() {
      _controller.text = _rawUserPrompt(prompt);
      _attachments
        ..clear()
        ..addAll(restored);
      _attachmentProcessingFailed = false;
      _failedAssistantMessageId = null;
      _chatErrorMessage = null;
      _regeneratingAssistantMessage = assistant;
      _regeneratingUserMessage = prompt;
    });
    await _sendMessage();
  }

  Future<void> _openLink(String? href) async {
    if (href == null || href.trim().isEmpty) return;
    var raw = href.trim();
    final artifactUri = Uri.tryParse(raw);
    if (artifactUri?.scheme == 'gama-artifact') {
      final segments = artifactUri!.pathSegments;
      final artifactId = segments.isNotEmpty ? segments.first : '';
      final filename =
          artifactUri.queryParameters['filename'] ?? 'gama_arquivo.zip';
      if (artifactUri.host != 'download' ||
          !RegExp(r'^[A-Za-z0-9_-]{6,128}$').hasMatch(artifactId)) {
        _snack('Link de download inválido');
        return;
      }
      await _downloadGeneratedArtifact(artifactId, filename);
      return;
    }
    if (!raw.startsWith('http://') && !raw.startsWith('https://')) {
      raw = 'https://$raw';
    }
    final uri = Uri.tryParse(raw);
    if (uri == null) {
      _snack('Link inválido');
      return;
    }
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok) {
        // fallback Windows / alguns Android
        if (!await launchUrl(uri, mode: LaunchMode.platformDefault)) {
          throw StateError('Nenhum aplicativo abriu o link.');
        }
      }
    } catch (e, stack) {
      _showActionError(
        e,
        stack,
        acao: 'abrir o link',
        retry: () => _openLink(href),
      );
    }
  }

  void _showActionError(
    Object error,
    StackTrace stack, {
    required String acao,
    VoidCallback? retry,
    String? prefix,
  }) {
    showFriendlyError(
      mounted ? context : null,
      error,
      stack,
      acao: acao,
      retry: retry,
      prefix: prefix,
    );
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), duration: const Duration(seconds: 2)),
    );
  }

  String _cleanMessageText(Message message) {
    return MessageSanitize.forApi(message.content)
        .replaceAll('[imagem gerada anteriormente nesta conversa]', '')
        .trim();
  }

  String _conversationMarkdown() {
    final title =
        _service.conversationById(widget.conversationId)?.title ??
        'Conversa $kAppName';
    final out = StringBuffer('# $title\n\n');
    for (final message in _messages) {
      final text = _cleanMessageText(message);
      if (text.isEmpty) continue;
      out.writeln(message.isUser ? '## Você' : '## $kAppName');
      out.writeln();
      out.writeln(text);
      out.writeln();
    }
    return out.toString().trim();
  }

  Future<void> _exportConversation() async {
    try {
      final text = _conversationMarkdown();
      final path = await DownloadService.instance.saveText(
        text,
        filename: 'conversa_gama_${DateTime.now().millisecondsSinceEpoch}.md',
      );
      await DownloadService.instance.openPath(path);
      _snack('Conversa exportada');
    } catch (error, stack) {
      logSwallowed(error, stack);
      _snack('Não foi possível exportar a conversa.');
    }
  }

  Future<void> _shareConversation(BuildContext shareContext) async {
    final text = _conversationMarkdown();
    if (text.isEmpty) return;
    try {
      final object = shareContext.findRenderObject();
      final box = object is RenderBox ? object : null;
      await SharePlus.instance.share(
        ShareParams(
          title: 'Conversa da $kAppName',
          text: text,
          sharePositionOrigin: box == null
              ? null
              : box.localToGlobal(Offset.zero) & box.size,
        ),
      );
    } catch (error, stack) {
      logSwallowed(error, stack);
      _snack('Não foi possível compartilhar a conversa.');
    }
  }

  Future<void> _copyMessage(Message message) async {
    try {
      await Clipboard.setData(ClipboardData(text: _cleanMessageText(message)));
      _snack('Mensagem copiada');
    } catch (error, stack) {
      _showActionError(
        error,
        stack,
        acao: 'copiar a mensagem',
        retry: () => _copyMessage(message),
      );
    }
  }

  Future<void> _speakMessage(Message message) async {
    if (!await PluginSettingsService.instance.isEnabled('tts')) {
      _snack('Voz (TTS) está desativada em Preferências.');
      return;
    }
    final text = _cleanMessageText(message);
    if (text.isEmpty || _isLoading) return;
    final request = ++_manualSpeechEpoch;
    if (TtsService.instance.isBusy) {
      await TtsService.instance.stop();
    }
    if (!mounted || request != _manualSpeechEpoch) return;
    _speechReveal.reset();
    _voiceReplyDisplayedText.value = '';
    setState(() {
      _voiceReplyDisplayMessageId = message.id;
      _isSpeaking = true;
    });
    try {
      await TtsService.instance.speakFull(
        text,
        onChunkPlaybackProgress: (chunk, fraction) {
          if (!mounted || request != _manualSpeechEpoch) return;
          _showSpeechProgress(chunk, fraction);
        },
      );
    } catch (error, stack) {
      _showActionError(error, stack, acao: 'reproduzir a mensagem');
    } finally {
      if (mounted && request == _manualSpeechEpoch) {
        _voiceReplyDisplayMessageId = null;
        _voiceReplyDisplayedText.value = '';
        _speechReveal.reset();
        setState(() => _isSpeaking = false);
      }
    }
  }

  Future<void> _retryUserMessage(Message message, int index) async {
    if (_isLoading || !_canReusePrompt(message)) return;
    final assistantIndex = index + 1;
    if (assistantIndex == _messages.length - 1 &&
        _messages[assistantIndex].isAssistant) {
      if (_failedAssistantMessageId == _messages[assistantIndex].id) {
        await _retryLastFailedRequest();
      } else {
        await _regenerateResponse(assistantIndex);
      }
      return;
    }
    await _editAndResend(message, index);
  }

  bool _canRegenerateMessage(int index) =>
      !_isLoading &&
      index > 0 &&
      index == _messages.length - 1 &&
      _messages[index - 1].isUser &&
      _canReusePrompt(_messages[index - 1]);

  Future<void> _showMessageContextMenu(Message message, int index) async {
    final canEdit = message.isUser && !_isLoading && _canReusePrompt(message);
    final actions = <(IconData, String, VoidCallback)>[
      (Icons.copy_rounded, 'Copiar', () => _copyMessage(message)),
      if (canEdit) ...[
        (
          Icons.edit_outlined,
          'Editar e reenviar',
          () => _editAndResend(message, index),
        ),
        (
          Icons.refresh_rounded,
          'Tentar novamente',
          () => _retryUserMessage(message, index),
        ),
      ],
      if (!message.isUser) ...[
        (
          Icons.volume_up_outlined,
          'Ouvir resposta',
          () => _speakMessage(message),
        ),
        (
          Icons.share_outlined,
          'Compartilhar',
          () => _shareMessage(message, context),
        ),
        if (_canRegenerateMessage(index))
          (
            Icons.refresh_rounded,
            'Regenerar resposta',
            () => _regenerateResponse(index),
          ),
      ],
      (Icons.download_outlined, 'Baixar', () => _downloadMessage(message)),
    ];
    final action = await showModalBottomSheet<VoidCallback>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                TimeOfDay.fromDateTime(message.timestamp.toLocal())
                    .format(sheetContext),
                style: TextStyle(
                  color: sheetContext.gama.textSecondary,
                  fontSize: 12,
                ),
              ),
            ),
            for (final (icon, label, perform) in actions)
              ListTile(
                leading: Icon(icon),
                title: Text(label),
                onTap: () => Navigator.pop(sheetContext, perform),
              ),
          ],
        ),
      ),
    );
    if (!mounted ||
        index >= _messages.length ||
        _messages[index].id != message.id) {
      return;
    }
    action?.call();
  }

  Widget _messageInteraction(
    Message message,
    int index, {
    required Widget child,
  }) {
    return SelectionArea(
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () => setState(() {
          _selectedMessageId = _selectedMessageId == message.id
              ? null
              : message.id;
        }),
        // Pressionar e segurar pertence à seleção nativa de texto.
        // O menu de ações fica disponível pelo botão "Mais ações".
        child: child,
      ),
    );
  }

  Widget _messageActions(Message message, int index, {required bool selected}) {
    return Wrap(
      spacing: 2,
      crossAxisAlignment: WrapCrossAlignment.center,
      alignment: message.isUser ? WrapAlignment.end : WrapAlignment.start,
      children: [
        if (selected)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(
              TimeOfDay.fromDateTime(message.timestamp.toLocal())
                  .format(context),
              style: TextStyle(color: context.gama.textSecondary, fontSize: 12),
            ),
          ),
        _messageAction(
          Icons.copy_rounded,
          'Copiar',
          () => _copyMessage(message),
        ),
        if (selected &&
            message.isUser &&
            !_isLoading &&
            _canReusePrompt(message))
          _messageAction(
            Icons.edit_outlined,
            'Editar e reenviar',
            () => _editAndResend(message, index),
          ),
        if (selected && !message.isUser) ...[
          _messageAction(
            Icons.volume_up_outlined,
            'Ouvir resposta',
            () => _speakMessage(message),
          ),
          if (_canRegenerateMessage(index))
            _messageAction(
              Icons.refresh_rounded,
              'Regenerar resposta',
              () => _regenerateResponse(index),
            ),
        ],
        _messageAction(
          Icons.more_horiz_rounded,
          'Mais ações',
          () => _showMessageContextMenu(message, index),
        ),
      ],
    );
  }

  Widget _messageAction(IconData icon, String label, VoidCallback onPressed) {
    return IconButton(
      tooltip: label,
      icon: Icon(icon, size: 18),
      color: context.gama.textMuted,
      onPressed: onPressed,
    );
  }

  Widget _messageDate(DateTime timestamp, DateTime now) {
    final local = timestamp.toLocal();
    final daysAgo = localDaysAgo(local, now);
    final dateFormat = MaterialLocalizations.of(context);
    final label = switch (daysAgo) {
      0 => 'Hoje',
      1 => 'Ontem',
      _ =>
        local.year == now.year
            ? dateFormat.formatShortMonthDay(local)
            : dateFormat.formatCompactDate(local),
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Semantics(
        header: true,
        child: Text(
          label,
          style: TextStyle(
            color: context.gama.textSecondary,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  Future<void> _downloadMessage(Message message) async {
    try {
      final filePattern = RegExp(
        r'\[gama_image_file\]\s*mime:([^\n]+)\s*path:([^\n]+)\s*\[/gama_image_file\]',
        multiLine: true,
      );
      final legacyPattern = RegExp(
        r'\[gama_image\]\s*mime:([^\n]+)\s*data:([A-Za-z0-9+/=\s]+)\s*\[/gama_image\]',
        multiLine: true,
      );
      var savedImages = 0;
      for (final match in filePattern.allMatches(message.content)) {
        final sourcePath = match.group(2)!.trim();
        if (await File(sourcePath).exists()) {
          await DownloadService.instance.copyFile(sourcePath);
          savedImages++;
        }
      }
      for (final match in legacyPattern.allMatches(message.content)) {
        await DownloadService.instance.saveBase64Image(
          match.group(2)!.replaceAll(RegExp(r'\s'), ''),
          mime: match.group(1)!.trim(),
        );
        savedImages++;
      }

      final text = _cleanMessageText(message);
      String? path;
      if (text.isNotEmpty) {
        path = await DownloadService.instance.saveText(text);
      }
      if (path != null) await DownloadService.instance.openPath(path);
      _snack(
        savedImages > 0
            ? 'Salvo ($savedImages imagem(ns))'
            : path != null
            ? 'Mensagem salva no dispositivo'
            : 'Não há conteúdo para salvar',
      );
    } catch (error, stack) {
      logSwallowed(error, stack);
      _snack('Não foi possível salvar a mensagem no dispositivo.');
    }
  }

  Future<void> _shareMessage(Message message, BuildContext shareContext) async {
    final text = _cleanMessageText(message);
    if (text.isEmpty) {
      _snack('Não há texto para compartilhar');
      return;
    }

    try {
      final renderObject = shareContext.findRenderObject();
      final box = renderObject is RenderBox ? renderObject : null;
      final origin = box == null
          ? null
          : box.localToGlobal(Offset.zero) & box.size;
      await SharePlus.instance.share(
        ShareParams(
          title: 'Mensagem da $kAppName',
          text: text,
          sharePositionOrigin: origin,
        ),
      );
    } catch (error, stack) {
      _showActionError(error, stack, acao: 'compartilhar a mensagem');
    }
  }

  Future<void> _downloadGeneratedArtifact(
    String artifactId,
    String filename, {
    String? expectedSha256,
    int? expectedSize,
    bool openAfterDownload = true,
  }) async {
    late final String savedPath;
    try {
      savedPath = await DownloadService.instance.downloadArtifact(
        '/artifacts/$artifactId/download',
        filename: filename,
        expectedSha256: expectedSha256,
        expectedSize: expectedSize,
      );
      final file = File(savedPath);
      final lowerName = filename.toLowerCase();
      final kind = lowerName.endsWith('.pdf')
          ? 'pdf'
          : (lowerName.endsWith('.mp4') ||
                lowerName.endsWith('.webm') ||
                lowerName.endsWith('.mov') ||
                lowerName.endsWith('.m4v') ||
                lowerName.endsWith('.mkv'))
          ? 'video'
          : 'zip';
      final fileSize = await file.length();
      if (fileSize == 0) {
        throw const FormatException('Arquivo vazio ou incompleto.');
      }
      await LibraryScreen.addEntry(
        name: filename,
        kind: kind,
        bytes: fileSize,
        sourcePath: savedPath,
      );
      if (!openAfterDownload) {
        await DownloadService.instance.exportToDownloads(
          savedPath,
          filename: filename,
        );
      }
    } catch (e, stack) {
      _showActionError(e, stack, acao: 'baixar o arquivo');
      return;
    }

    if (!openAfterDownload) {
      _snack('Arquivo salvo na Biblioteca e na pasta de downloads.');
      return;
    }
    try {
      await DownloadService.instance.openGeneratedFile(savedPath);
    } catch (e, stack) {
      _showActionError(
        e,
        stack,
        acao: 'abrir o arquivo',
        prefix: 'Arquivo salvo na Biblioteca.',
      );
    }
  }

  Future<void> _cacheVideoArtifact(Map<String, dynamic> artifact) async {
    final id = artifact['artifact_id']?.toString() ?? '';
    final filename = artifact['filename']?.toString() ?? 'gama_video.mp4';
    if (id.isEmpty) return;
    try {
      final path = await DownloadService.instance.downloadArtifact(
        '/artifacts/$id/download',
        filename: filename,
      );
      await LibraryScreen.addEntry(
        name: filename,
        kind: 'video',
        bytes: await File(path).length(),
        sourcePath: path,
        conversationId: widget.conversationId,
      );
      if (mounted) setState(() => _videoPathsByArtifactId[id] = path);
    } catch (error, stack) {
      _showActionError(
        error,
        stack,
        acao: 'preparar o vídeo',
        retry: () => _cacheVideoArtifact(artifact),
      );
    }
  }

  List<CodeArtifactFile> _codeFilesFor(Message message) {
    final cached = _codeFilesCache[message.id];
    if (cached != null && cached.$1 == message.content) return cached.$2;
    final files = CodeArtifactFile.fromMarkdown(
      extractGamaImages(message.content).$1,
    );
    if (_codeFilesCache.length >= 80 && cached == null) {
      _codeFilesCache.remove(_codeFilesCache.keys.first);
    }
    _codeFilesCache[message.id] = (message.content, files);
    return files;
  }

  List<CodeArchive> _codeArchivesFor(Message message) =>
      CodeArchive.fromArtifacts(
        _artifactsByMessageId[message.id] ?? message.artifacts,
      );

  Map<String, String> _codeOriginals(
    Message message,
    int index,
    List<CodeArtifactFile> snippets,
  ) {
    final previous = message.selectedVariantIndex > 0
        ? CodeArtifactFile.fromMarkdown(
            message.variants[message.selectedVariantIndex - 1],
          )
        : index > 0 && _messages[index - 1].isUser
        ? _codeFilesFor(_messages[index - 1])
        : const <CodeArtifactFile>[];
    final originals = {for (final file in previous) file.name: file.content!};
    final reference = widget.codeComparisonBase;
    if (reference != null &&
        reference.trim().isNotEmpty &&
        snippets.length == 1) {
      final language = widget.codeComparisonLanguage?.toLowerCase() ?? '';
      if (language.isEmpty ||
          snippets.single.language.toLowerCase() == language) {
        originals.putIfAbsent(snippets.single.name, () => reference);
      }
    }
    return originals;
  }

  void _openCodePanel(
    Message message,
    int index, {
    String? archiveId,
    String? initialFile,
  }) {
    if (!mounted || _artifactRouteOpen) return;
    final snippets = _codeFilesFor(message);
    final archives = _codeArchivesFor(message);
    if (snippets.isEmpty && archives.isEmpty) return;
    final originals = _codeOriginals(message, index, snippets);

    Widget panel(VoidCallback close) => CodeArtifactPanel(
      key: UniqueKey(),
      snippets: snippets,
      archives: archives,
      originals: originals,
      initialArchiveId: archiveId,
      initialFile: initialFile,
      onClose: close,
      onDownloadArchive: (archive) => _downloadGeneratedArtifact(
        archive.id,
        archive.name,
        expectedSha256: archive.sha256,
        expectedSize: archive.size,
        openAfterDownload: false,
      ),
    );

    if (_isWindows) {
      setState(
        () => _windowsCodePanel = panel(() {
          if (mounted) setState(() => _windowsCodePanel = null);
        }),
      );
      return;
    }
    _artifactRouteOpen = true;
    Navigator.of(context)
        .push(
          GamaPageRoute<void>(
            builder: (context) =>
                Scaffold(body: panel(() => Navigator.of(context).pop())),
          ),
        )
        .whenComplete(() => _artifactRouteOpen = false);
  }

  void _maybeOpenCodePanel(Message message, int generationEpoch) {
    final shouldOpen =
        _codeArchivesFor(message).isNotEmpty ||
        _codeFilesFor(message).any((file) => file.isLong);
    if (!shouldOpen) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !_generation.isCurrent(generationEpoch) ||
          _isLoading ||
          !_followStream ||
          _controller.text.trim().isNotEmpty ||
          _windowsCodePanel != null ||
          ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      final index = _messages.indexOf(message);
      if (index >= 0) _openCodePanel(message, index);
    });
  }

  Widget _codeActions(
    Message message,
    int index, {
    required bool showQuickActions,
  }) {
    final files = _codeFilesFor(message);
    final archives = _codeArchivesFor(message);
    if (files.isEmpty && archives.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 4),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        children: [
          ActionChip(
            avatar: const Icon(Icons.folder_open_outlined, size: 17),
            label: const Text('Abrir artefatos'),
            onPressed: () => _openCodePanel(message, index),
          ),
          if (showQuickActions && files.any((file) => file.isCode))
            PopupMenuButton<String>(
              tooltip: 'Trabalhar neste código',
              enabled: !_isLoading,
              color: context.gama.surfaceElevated,
              onSelected: (action) {
                if (!mounted || _isLoading) return;
                if (action == 'convert') {
                  _chooseCodeLanguage();
                  return;
                }
                final prompts = <String, String>{
                  'explain': 'Explique o código da resposta anterior e como as partes se conectam.',
                  'simplify': 'Simplifique o código da resposta anterior sem mudar o comportamento.',
                  'tests': 'Adicione testes para o código da resposta anterior, incluindo os casos de borda.',
                  'optimize': 'Otimize o código da resposta anterior e explique o efeito das mudanças.',
                };
                final prompt = prompts[action];
                if (prompt != null) _draftCodeFollowUp(prompt);
              },
              itemBuilder: (context) => const [
                PopupMenuItem(value: 'explain', child: Text('Explicar')),
                PopupMenuItem(value: 'simplify', child: Text('Simplificar')),
                PopupMenuItem(value: 'tests', child: Text('Adicionar testes')),
                PopupMenuItem(value: 'optimize', child: Text('Otimizar')),
                PopupMenuDivider(),
                PopupMenuItem(value: 'convert', child: Text('Converter para…')),
              ],
              child: Chip(
                avatar: const Icon(Icons.code_rounded, size: 17),
                label: const Text('Trabalhar no código'),
              ),
            ),
        ],
      ),
    );
  }

  void _showMemoryUpdated(String? eventId) {
    if (!mounted) return;
    final scope = LocalAccountScope.current().key;
    final id = eventId?.trim() ?? '';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text('Memória atualizada'),
        duration: const Duration(seconds: 8),
        action: id.isEmpty
            ? null
            : SnackBarAction(
                label: 'Desfazer',
                onPressed: () async {
                  if (!mounted || LocalAccountScope.current().key != scope) {
                    return;
                  }
                  try {
                    await _memory.undo(id);
                    _snack('Alteração na memória desfeita');
                  } catch (error, stack) {
                    _showActionError(
                      error,
                      stack,
                      acao: 'desfazer a alteração na memória',
                    );
                  }
                },
              ),
      ),
    );
  }

  Future<void> _showAttachMenu() async {
    if (_isLoading || _waitingForAttachment) return;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: context.gama.surfaceElevated,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 8, 8, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    color: context.gama.border,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Text(
                  'Anexar',
                  style: TextStyle(
                    color: context.gama.textPrimary,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 8),
                ListTile(
                  leading: Icon(
                    Icons.photo_camera_outlined,
                    color: context.gama.accent,
                  ),
                  title: Text(
                    'Câmera',
                    style: TextStyle(color: context.gama.textPrimary),
                  ),
                  subtitle: Text(
                    'Tirar foto',
                    style: TextStyle(
                      color: context.gama.textMuted,
                      fontSize: 12,
                    ),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    _pickFromCamera();
                  },
                ),
                ListTile(
                  leading: Icon(
                    Icons.photo_library_outlined,
                    color: context.gama.accent,
                  ),
                  title: Text(
                    'Galeria',
                    style: TextStyle(color: context.gama.textPrimary),
                  ),
                  subtitle: Text(
                    'Escolher imagem',
                    style: TextStyle(
                      color: context.gama.textMuted,
                      fontSize: 12,
                    ),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    _pickFromGallery();
                  },
                ),
                ListTile(
                  leading: Icon(
                    Icons.folder_open_rounded,
                    color: context.gama.accent,
                  ),
                  title: Text(
                    'Arquivos',
                    style: TextStyle(color: context.gama.textPrimary),
                  ),
                  subtitle: Text(
                    'PDF, ZIP, código, documentos…',
                    style: TextStyle(
                      color: context.gama.textMuted,
                      fontSize: 12,
                    ),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    _pickFiles();
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<bool> _ensurePermission(Permission permission, String label) async {
    var status = await permission.status;
    if (status.isGranted || status.isLimited) return true;
    status = await permission.request();
    if (status.isGranted || status.isLimited) return true;
    if (status.isPermanentlyDenied) {
      _snack('Permissão de $label negada. Ative nas configurações do app.');
      await openAppSettings();
      return false;
    }
    _snack('Permissão de $label necessária');
    return false;
  }

  Future<void> _pickFromCamera() async {
    try {
      final ok = await _ensurePermission(Permission.camera, 'câmera');
      if (!ok || !mounted) return;
      final picker = ImagePicker();
      final shot = await picker.pickImage(
        source: ImageSource.camera,
        imageQuality: 85,
        maxWidth: 1920,
      );
      if (shot == null) return;
      await _addPath(shot.path);
    } catch (e, stack) {
      _showActionError(
        e,
        stack,
        acao: 'abrir a câmera',
        retry: _pickFromCamera,
      );
    }
  }

  Future<void> _pickFromGallery() async {
    // image_picker usa o seletor de fotos do sistema: não exige permissão.
    try {
      final picker = ImagePicker();
      final img = await picker.pickImage(
        source: ImageSource.gallery,
        imageQuality: 85,
        maxWidth: 1920,
      );
      if (img == null) return;
      await _addPath(img.path);
    } catch (e, stack) {
      _showActionError(
        e,
        stack,
        acao: 'abrir a galeria',
        retry: _pickFromGallery,
      );
    }
  }

  Future<void> _pickFiles({bool zipOnly = false}) async {
    try {
      final result = await FilePicker.pickFiles(
        type: zipOnly ? FileType.custom : FileType.any,
        allowedExtensions: zipOnly ? const ['zip'] : null,
      );
      if (result.isEmpty) return;
      // Processa sequencialmente para não iniciar vários uploads grandes em
      // paralelo (Android tem memória limitada e o backend também é protegido).
      for (final f in result) {
        final path = f.path;
        if (path == null || path.isEmpty) {
          _snack('${f.name}: caminho indisponível');
          continue;
        }
        await _addPath(path);
      }
    } catch (e, stack) {
      _showActionError(
        e,
        stack,
        acao: 'selecionar arquivos',
        retry: () => _pickFiles(zipOnly: zipOnly),
      );
    }
  }

  Future<void> _addPath(String path) async {
    final name = path.split(RegExp(r'[/\\]')).last;
    final isZip = name.toLowerCase().endsWith('.zip');
    if (_attachmentsInProgress == 0) {
      _attachmentsReady = Completer<void>();
      _attachmentProcessingFailed = false;
    }
    _attachmentsInProgress++;
    setState(() {
      _processingAttachment = true;
      _processingLabel = isZip ? 'Indexando $name…' : 'Anexando $name…';
    });
    try {
      final processed = await _attachmentService.processFile(path);
      if (!mounted) return;
      processed.libraryPath = await LibraryScreen.addEntry(
        name: processed.name,
        kind: processed.kind.name,
        bytes: processed.bytes,
        sourcePath: path,
        conversationId: widget.conversationId,
      );
      setState(() {
        _attachments.add(processed);
      });
    } catch (e, stack) {
      _attachmentProcessingFailed = true;
      _showActionError(e, stack, acao: 'anexar o arquivo');
    } finally {
      _attachmentsInProgress--;
      if (_attachmentsInProgress == 0) {
        final ready = _attachmentsReady;
        _attachmentsReady = null;
        if (mounted) {
          setState(() {
            _processingAttachment = false;
            _processingLabel = null;
            // Um anexo que falhou não entra em _attachments: o erro já foi
            // mostrado ao usuário. Não mantenha botão/Enter desativados
            // indefinidamente após a falha (especialmente no Windows).
            _attachmentProcessingFailed = false;
          });
        }
        if (ready != null && !ready.isCompleted) ready.complete();
      }
    }
  }

  /// Comandos locais /memoria — não vão para o modelo.
  Future<bool> _handleSlashCommand(String text) async {
    if (widget.oficinaKind != null) return false;
    final t = text.trim();
    final lower = t.toLowerCase();

    if (lower == '/limpar') {
      await _clearCurrentConversation();
      return true;
    }
    if (lower == '/modo programar' || lower == '/modo conversar') {
      final mode = lower.endsWith('programar')
          ? GamaMode.programar
          : GamaMode.conversar;
      setState(() => _mode = mode);
      await SettingsService.instance.setMode(mode);
      _snack(
        'Modo alterado para ${mode == GamaMode.programar ? 'Programar' : 'Conversar'}',
      );
      return true;
    }

    if (lower == '/memoria' ||
        lower == '/memoria listar' ||
        lower == '/memory') {
      try {
        final facts = await _memory.listFacts();
        if (!mounted) return true;
        if (facts.isEmpty) {
          _snack('Memória vazia');
        } else {
          final body = facts.map((f) => '• ${f.text}').join('\n');
          await showDialog<void>(
            context: context,
            builder: (ctx) => AlertDialog(
              backgroundColor: context.gama.surfaceCard,
              title: Text(
                'Memória',
                style: TextStyle(color: context.gama.textPrimary),
              ),
              content: SingleChildScrollView(
                child: Text(
                  body,
                  style: TextStyle(color: context.gama.textSecondary),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(
                    'Fechar',
                    style: TextStyle(color: context.gama.accent),
                  ),
                ),
              ],
            ),
          );
        }
      } catch (e, stack) {
        _showActionError(e, stack, acao: 'listar a memória');
      }
      return true;
    }

    if (lower == '/memoria limpar' || lower == '/memory clear') {
      try {
        await _memory.clear();
        _snack('Memória limpa');
      } catch (e, stack) {
        _showActionError(e, stack, acao: 'limpar a memória');
      }
      return true;
    }

    if (lower.startsWith('/memoria ') || lower.startsWith('/memory ')) {
      final fact = t
          .replaceFirst(
            RegExp(r'^/(memoria|memory)\s+', caseSensitive: false),
            '',
          )
          .trim();
      if (fact.length >= 3) {
        try {
          final saved = await _memory.addFact(fact);
          if (saved.changed) {
            _showMemoryUpdated(saved.undoEventId);
          } else {
            _snack('Essa informação já estava na memória.');
          }
        } catch (e, stack) {
          _showActionError(e, stack, acao: 'salvar na memória');
        }
        return true;
      }
    }

    return false;
  }

  /// O primeiro vocábulo troca o indicador de síntese pela mensagem real.
  /// Depois disso apenas o ValueNotifier da mensagem é reconstruído.
  void _showSpeechProgress(String chunk, double fraction) {
    if (!mounted) return;
    final hadText = _voiceReplyDisplayedText.value.isNotEmpty;
    final next = _speechReveal.advance(chunk, fraction);
    if (_voiceReplyDisplayedText.value != next) {
      _voiceReplyDisplayedText.value = next;
    }
    if (!hadText && next.isNotEmpty) setState(() {});
    if (next.isNotEmpty && _followStream && _voiceResponsePending) {
      _scrollToBottom(followStream: true);
    }
  }

  Future<void> _maybeSpeak(
    String text, {
    bool revealWhileSpeaking = false,
  }) async {
    final ttsEnabled = await PluginSettingsService.instance.isEnabled('tts');
    final want =
        ttsEnabled && (_speakNextReply || SettingsService.instance.ttsAuto);
    _speakNextReply = false;
    if (!want) {
      if (revealWhileSpeaking && mounted) {
        _voiceReplyDisplayMessageId = null;
        _voiceReplyDisplayedText.value = '';
        setState(() {});
      }
      return;
    }

    final t = text.trim();
    if (t.isEmpty || !mounted) return;

    // Garante que qualquer fala anterior seja interrompida antes de iniciar
    // a nova (ex.: usuário enviou outra mensagem enquanto a Gama falava).
    if (TtsService.instance.isBusy) {
      await TtsService.instance.stop();
    }

    // A geração do texto terminou, mas a Gama ainda está entregando
    // a resposta em áudio. O indicador permanece no mesmo lugar do
    // "Pensando..." até a reprodução terminar de verdade.
    setState(() => _isSpeaking = true);

    try {
      if (!revealWhileSpeaking) {
        // Comportamento original: fala o texto inteiro, frase a frase.
        await TtsService.instance.speakFull(t);
        return;
      }

      // Somente para o botão "Enviar e ouvir": o texto já foi recebido,
      // mas permanece oculto até o primeiro áudio começar a tocar.
      _speechReveal.reset();
      await TtsService.instance.speakFull(
        t,
        onChunkPlaybackProgress: (chunk, fraction) {
          if (!mounted) return;
          _showSpeechProgress(chunk, fraction);
        },
      );
    } finally {
      if (revealWhileSpeaking && mounted) {
        _voiceReplyDisplayMessageId = null;
        _voiceReplyDisplayedText.value = '';
      }
      if (mounted) {
        setState(() => _isSpeaking = false);
      }
    }
  }

  Future<void> _storeGeneratedImage({
    required int generationEpoch,
    required String data,
    required String mime,
    required String messageId,
    String? prompt,
    String? beforePath,
  }) async {
    String? storedPath;
    String block;
    try {
      final bytes = base64Decode(data);
      final normalizedMime = mime.toLowerCase().split(';').first.trim();
      final ext = switch (normalizedMime) {
        'image/jpeg' || 'image/jpg' => 'jpg',
        'image/webp' => 'webp',
        'image/gif' => 'gif',
        'image/bmp' => 'bmp',
        _ => 'png',
      };
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final path = await LibraryScreen.addEntry(
        name: 'gama_gerada_${timestamp}_$messageId.$ext',
        kind: 'image',
        bytes: bytes.length,
        sourceBytes: bytes,
        conversationId: widget.conversationId,
      );
      storedPath = path;
      if (path == null || path.isEmpty) {
        // Último recurso de compatibilidade: mantém a imagem visível caso o
        // armazenamento local falhe, embora esse caso excepcional ocupe mais
        // espaço no Hive do que o caminho de arquivo.
        block =
            '\n[gama_image]\nmime:$normalizedMime\ndata:${base64Encode(bytes)}\n[/gama_image]\n';
      } else {
        block =
            '\n[gama_image_file]\nmime:$normalizedMime\npath:$path\n[/gama_image_file]\n';
      }
    } catch (error, stack) {
      logSwallowed(error, stack);
      block = '\n[gama_image]\nmime:$mime\ndata:$data\n[/gama_image]\n';
    }

    if (!mounted || !_generation.isCurrent(generationEpoch)) return;
    Message? target;
    for (final message in _messages) {
      if (message.id == messageId) {
        target = message;
        break;
      }
    }
    final messageToUpdate = target;
    if (messageToUpdate == null) return;
    setState(() {
      messageToUpdate.content = '${messageToUpdate.content}$block';
      if (beforePath != null) _beforeByMessageId[messageId] = beforePath;
      messageToUpdate.artifacts = [
        ...messageToUpdate.artifacts,
        {
          'kind': 'image',
          'local_path': storedPath,
          'prompt': prompt,
          'before_path': beforePath,
        },
      ];
    });
    if (messageToUpdate.isInBox) {
      try {
        await _service.updateMessageContent(
          messageToUpdate,
          messageToUpdate.content,
        );
      } catch (error, stack) {
        logSwallowed(error, stack);
      }
    }
    _scrollToBottom();
  }

  Future<void> _retryLastFailedRequest() async {
    if (_isLoading ||
        !_failedRequestRetryable ||
        _failedAssistantMessageId == null) {
      return;
    }
    final failedId = _failedAssistantMessageId!;
    final retryAttemptId = _lastAttemptId;
    final failedIndex = _messages.indexWhere((m) => m.id == failedId);
    if (failedIndex < 0) return;
    final failedMessage = _messages[failedIndex];

    if (failedIndex > 0 && _messages[failedIndex - 1].isUser) {
      final prompt = _messages[failedIndex - 1];
      final rawText = _retryRawText ?? _rawUserPrompt(prompt);
      List<ProcessedAttachment> attachments;
      try {
        attachments = _retryAttachments.isNotEmpty
            ? List<ProcessedAttachment>.from(_retryAttachments)
            : await _restoreAttachmentsForMessage(prompt);
      } catch (e, stack) {
        _showActionError(e, stack, acao: 'recuperar os anexos');
        return;
      }
      if (!mounted || _failedAssistantMessageId != failedId || _isLoading) return;
      if (retryAttemptId == null && failedMessage.content.isNotEmpty) {
        if (failedMessage.isInBox) {
          await _service.updateMessageContent(failedMessage, failedMessage.content);
          if (!mounted || _failedAssistantMessageId != failedId || _isLoading) return;
        }
        failedMessage.beginNewVariant();
      }
      setState(() {
        _failedAssistantMessageId = null;
        _chatErrorMessage = null;
        _controller.text = rawText;
        _attachments
          ..clear()
          ..addAll(attachments);
        _regeneratingAssistantMessage = failedMessage;
        _regeneratingUserMessage = prompt;
      });
      await _sendMessage(retryAttemptId: retryAttemptId);
    }
  }

  /// Ponto único de entrada para botão, Enter, sugestões e ditado.
  /// Falhas antes do stream (preferências, Hive etc.) também devem ser
  /// visíveis: no Windows eram exceções fora do catch da geração.
  Future<void> _sendMessage({String? retryAttemptId}) async {
    if (_submittingMessage || _isLoading || _waitingForAttachment) return;
    _submittingMessage = true;
    final originalDraft = _controller.text;
    try {
      await _sendMessageImpl(retryAttemptId: retryAttemptId);
    } catch (error, stack) {
      logSwallowed(error, stack, context: 'preparar o envio');
      _stopGenerationClock();
      if (mounted) {
        setState(() {
          _isLoading = false;
          _streamPhase = '';
          _speakNextReply = false;
          _voiceResponsePending = false;
          _isSpeaking = false;
          _chatErrorMessage = friendlyError(error, acao: 'preparar o envio');
        });
        // Se o campo já tiver sido limpo, preserve o rascunho para reenvio.
        if (_controller.text.isEmpty && originalDraft.trim().isNotEmpty) {
          _controller.text = originalDraft;
          _controller.selection = TextSelection.collapsed(
            offset: originalDraft.length,
          );
        }
        _snack(_chatErrorMessage!);
      }
    } finally {
      _submittingMessage = false;
    }
  }

  Future<void> _sendMessageImpl({String? retryAttemptId}) async {
    if (_isLoading || _waitingForAttachment) return;

    // Continuidade visual: a API precisa receber os bytes da imagem de
    // referência na mensagem atual; o histórico substitui esses bytes por um
    // marcador para evitar reenviar base64 antigo.
    await _imageSettingsReady;
    if (!mounted) return;
    final draftText = _controller.text.trim();
    final isImageEdit = _looksLikeImageEditRequest(draftText);
    final alreadyHasImage = _attachments.any((a) => a.isNativeImage);
    if (isImageEdit &&
        !alreadyHasImage &&
        _regeneratingAssistantMessage == null) {
      final previousImagePath = _latestGeneratedImagePath();
      if (previousImagePath != null) {
        try {
          final attachment = await _attachmentService.processFile(
            previousImagePath,
          );
          if (!mounted) return;
          if (!attachment.isNativeImage) {
            _snack('Não consegui preparar a imagem anterior para edição.');
            return;
          }
          setState(() => _attachments.add(attachment));
        } catch (error, stack) {
          logSwallowed(error, stack);
          _snack('Não consegui carregar a imagem anterior para edição.');
          return;
        }
      }
    }

    if (widget.oficinaKind == OficinaKind.imagem &&
        _attachments.where((a) => a.isNativeImage).length > 3) {
      _snack('Use no máximo 3 imagens de referência por pedido.');
      return;
    }

    // A seleção do arquivo pode terminar antes da indexação no servidor.
    // Só envie depois que o project_id estiver pronto e incluído no anexo.
    if (_processingAttachment) {
      final ready = _attachmentsReady;
      if (ready != null) {
        setState(() => _waitingForAttachment = true);
        _snack('Aguarde a indexação do anexo para enviar a mensagem.');
        try {
          await ready.future;
        } finally {
          if (mounted) setState(() => _waitingForAttachment = false);
        }
      }
      if (!mounted) return;
    }
    if (_attachmentProcessingFailed) {
      _snack(
        'O anexo não foi processado. Tente anexá-lo novamente antes de enviar.',
      );
      return;
    }

    if (_voiceConversationMode) _speakNextReply = true;
    var rawText = _controller.text.trim();
    if ((rawText.isEmpty && _attachments.isEmpty) || _isLoading) return;

    // O envio continua se o armazenamento local de preferências falhar.
    late final Map<String, bool> pluginFlags;
    try {
      pluginFlags = await PluginSettingsService.instance.load().timeout(
        const Duration(seconds: 5),
      );
    } catch (error, stack) {
      logSwallowed(
        error,
        stack,
        context: 'carregar preferências antes do envio',
      );
      pluginFlags = <String, bool>{
        'web_search': false,
        'memory': false,
        'attachments': true,
        'vision': true,
        'code_analyzer': true,
        'tts': false,
        'scheduled': false,
      };
    }
    if (pluginFlags['tts'] == false &&
        (_speakNextReply || SettingsService.instance.ttsAuto)) {
      _speakNextReply = false;
      _snack(
        'Voz (TTS) está desativada em Preferências; a resposta será exibida em texto.',
      );
    }

    // Se a Gama ainda estiver falando a resposta anterior, interrompe
    // imediatamente e começa a tratar a mensagem atual.
    if (_isSpeaking || TtsService.instance.isBusy) {
      _manualSpeechEpoch++;
      await TtsService.instance.stop();
      _voiceReplyDisplayMessageId = null;
      _voiceReplyDisplayedText.value = '';
      _speechReveal.reset();
      if (mounted) setState(() => _isSpeaking = false);
    }

    if (_micArmed || _isListening) {
      _micArmed = false;
      _speechSessionId++;
      _cancelSpeechRestart();
      _flushSpeechPartial();
      try {
        await _speech.stop();
      } catch (error, stack) {
        logSwallowed(error, stack);
      }
      if (mounted) setState(() => _isListening = false);
    }

    // Comandos de memória
    if (rawText.startsWith('/') && _attachments.isEmpty) {
      final handled = await _handleSlashCommand(rawText);
      if (handled) {
        _controller.clear();
        return;
      }
    }

    final voiceRequested =
        (_speakNextReply || SettingsService.instance.ttsAuto) &&
        (pluginFlags['tts'] ?? true) &&
        widget.oficinaKind == null;

    unawaited(HapticFeedback.lightImpact());
    _followStream = true;
    _streamSearchQuery = '';
    _streamRawText = StringBuffer();
    _streamDisplayFilter.reset();
    _pendingGeneratedImages.clear();
    _assistantPersistence = null;
    _resetStreamReveal();
    _speechReveal.reset();
    _voiceReplyDisplayedText.value = '';
    _streamingText.value = '';

    final isRegeneration =
        _regeneratingAssistantMessage != null &&
        _regeneratingUserMessage != null;
    final pending = List<ProcessedAttachment>.from(_attachments);
    _generationImageAspectRatio = await _resolveImageRatio(rawText, pending);
    if (!mounted) return;
    _pendingBeforePath = pending
        .where((a) => a.isNativeImage)
        .map((a) => a.sourcePath)
        .whereType<String>()
        .firstOrNull;
    _retryRawText = rawText;
    _retryAttachments = List<ProcessedAttachment>.from(pending);
    if (_failedAssistantMessageId != null && !isRegeneration) {
      final failedId = _failedAssistantMessageId;
      final orphaned = _messages
          .where((m) => m.id == failedId && m.isAssistant)
          .toList();
      _messages.removeWhere((m) => m.id == failedId && m.isAssistant);
      if (orphaned.isNotEmpty) {
        await _service.deleteMessages(orphaned);
        _truncatedMessageIds.remove(failedId);
        _sourcesByMessageId.remove(failedId);
      }
    }
    _failedAssistantMessageId = null;
    _chatErrorMessage = null;
    _failedRequestRetryable = true;
    _firstTokenReceived = false;
    final apiText = AttachmentService.buildMessageBody(rawText, pending);
    final displayText = AttachmentService.buildDisplayMessage(rawText, pending);
    final imagePayload = AttachmentService.buildImagesPayload(pending);
    _attachments.clear();

    final userMessage = isRegeneration
        ? _regeneratingUserMessage!
        : Message(
            id: DateTime.now().millisecondsSinceEpoch.toString(),
            role: 'user',
            content: displayText.isEmpty ? apiText : displayText,
            conversationId: widget.conversationId,
            attachmentMetadataJson: pending.isEmpty
                ? ''
                : _encodeAttachmentMetadata(rawText, pending),
          );

    final generationEpoch = _generation.start();
    _lastAttemptId = null;
    if (!isRegeneration) {
      setState(() {
        _messages.add(userMessage);
        _newMessageAnimationId = userMessage.id;
        _isLoading = true;
        _streamPhase = 'thinking';
      });
      try {
        await _service
            .addMessage(userMessage)
            .timeout(const Duration(seconds: 7));
      } catch (error, stack) {
        // O chat utiliza _messages em memória para montar a requisição.
        // Um bloqueio do Hive/sync no Windows não deve impedir a API de receber.
        logSwallowed(error, stack, context: 'salvar mensagem local');
        _snack('Histórico local indisponível; tentando enviar normalmente.');
      }
    } else {
      setState(() {
        _isLoading = true;
        _streamPhase = 'thinking';
      });
    }
    if (!mounted || !_generation.isCurrent(generationEpoch)) return;
    _startGenerationClock();
    _controller.clear();
    _speechConfirmed = '';
    _speechPartial = '';
    _speechLastFinalText = '';
    if (!isRegeneration) _scrollToMessageTop(userMessage.id);

    final assistantMessage = isRegeneration
        ? _regeneratingAssistantMessage!
        : Message(
            id: '${DateTime.now().millisecondsSinceEpoch}_ai',
            role: 'assistant',
            content: '',
            conversationId: widget.conversationId,
          );
    final attemptId = retryAttemptId ?? const Uuid().v4();
    _lastAttemptId = attemptId;
    assistantMessage.isTruncated = false;
    assistantMessage.sources = const <Map<String, dynamic>>[];
    _showVariantMetadata(assistantMessage);

    setState(() {
      if (!isRegeneration) {
        _messages.add(assistantMessage);
        _newMessageAnimationId = assistantMessage.id;
      }
      _voiceResponsePending = voiceRequested;
      _voiceResponseBuffer = '';
      _voiceReplyDisplayMessageId = voiceRequested ? assistantMessage.id : null;
      _voiceReplyDisplayedText.value = '';
    });
    try {
      try {
        await ConversationSyncService.instance
            .trackPendingGeneration(
              conversationId: widget.conversationId,
              assistantMessageId: assistantMessage.id,
              attemptId: attemptId,
            )
            .timeout(const Duration(seconds: 5));
      } catch (error, stack) {
        // Checkpoint de recuperação é auxiliar, não pré-requisito do chat.
        logSwallowed(error, stack, context: 'checkpoint da geração');
      }
      if (!mounted || !_generation.isCurrent(generationEpoch)) return;
      final apiMessages = <Message>[
        for (final m in _messages)
          if (m.content.isNotEmpty && m.id != assistantMessage.id)
            m.id == userMessage.id
                ? Message(
                    id: m.id,
                    role: m.role,
                    content: apiText,
                    conversationId: m.conversationId,
                    timestamp: m.timestamp,
                  )
                : m,
      ];

      // Fala (botão de ouvir / TTS automático) ou modo Conversar →
      // pede resposta só em frases naturais, sem listas/código/símbolos.
      final willSpeak =
          (pluginFlags['tts'] ?? true) &&
          (voiceRequested || SettingsService.instance.ttsAuto);
      final oficina = widget.oficinaKind;
      final resolvedChatMode = oficina != null
          ? oficina.chatMode
          : (_mode == GamaMode.conversar ? 'conversar' : 'programar');
      final resolvedModel = oficina == OficinaKind.programar
          ? AppConstants.modelOficinaProgramar
          : SettingsService.modelForMode(_mode);
      final stream = _ollama.chatStream(
        messages: apiMessages,
        model: resolvedModel,
        images: imagePayload.isEmpty ? null : imagePayload,
        voiceMode: willSpeak && oficina == null,
        featurePreferences: pluginFlags,
        chatMode: resolvedChatMode,
        imageAspectRatio: oficina == OficinaKind.imagem
            ? (_imageAspectRatio == 'Auto' ? null : _imageAspectRatio)
            : null,
        imageStyle: oficina == OficinaKind.imagem ? _imageStyle : null,
        videoDuration: oficina == OficinaKind.video ? _videoDuration : null,
        videoResolution: oficina == OficinaKind.video ? _videoResolution : null,
        videoAspectRatio: oficina == OficinaKind.video
            ? _videoAspectRatio
            : null,
        videoGenerateAudio: oficina == OficinaKind.video
            ? _videoGenerateAudio
            : null,
        conversationId: widget.conversationId,
        assistantMessageId: assistantMessage.id,
        generationAttemptId: attemptId,
        assistantCreatedAt: oficina == null && imagePayload.isEmpty && IdentityService.instance.provider == 'google'
            ? assistantMessage.timestamp : null,
      );

      // TTS explícito e TTS automático usam a mesma sincronização incremental
      // durante a geração, sem esperar toda a resposta ficar pronta.
      if (voiceRequested && oficina == null && willSpeak) {
        try {
          _liveSpeech = await TtsService.instance.startStreamingSpeech(
            onChunkPlaybackStart: (chunk) {
              if (!mounted || !_generation.isCurrent(generationEpoch)) return;
              if (!_isSpeaking) setState(() => _isSpeaking = true);
            },
            onChunkPlaybackProgress: (chunk, fraction) {
              if (!mounted || !_generation.isCurrent(generationEpoch)) return;
              _showSpeechProgress(chunk, fraction);
            },
          );
        } catch (error, stack) {
          logSwallowed(error, stack);
          _liveSpeech = null;
        }
      }
      if (!mounted || !_generation.isCurrent(generationEpoch)) return;
      _streamSubscription = stream.listen(
        (event) {
          if (!_generation.isCurrent(generationEpoch)) return;
          if (event.truncated &&
              _messages.isNotEmpty &&
              _messages.last.isAssistant) {
            final truncatedMessage = _messages.last;
            truncatedMessage.isTruncated = true;
            _truncatedMessageIds.add(truncatedMessage.id);
            if (truncatedMessage.isInBox) {
              unawaited(
                _service.updateMessageContent(
                  truncatedMessage,
                  truncatedMessage.content,
                  sync: false,
                ),
              );
            }
            if (mounted) setState(() {});
          }
          if (!mounted) {
            final token = event.token;
            if (token != null) {
              if (_voiceResponsePending) {
                _voiceResponseBuffer += token;
                _liveSpeech?.append(token);
              } else {
                _streamRawText.write(token);
              }
            }
            return;
          }

          if (event.phase != null) {
            if (_streamPhase != event.phase) {
              setState(() => _streamPhase = event.phase!);
            }
            _recordActivity(event.phase!);
          }
          if (event.webSearchQuery != null &&
              event.webSearchQuery!.trim().isNotEmpty) {
            _streamSearchQuery = event.webSearchQuery!.trim();
            _streamPhase = 'searching';
            _recordActivity('searching', query: _streamSearchQuery);
            if (mounted) setState(() {});
          }
          if (event.memorySaved != null &&
              event.memorySaved!.trim().isNotEmpty) {
            _showMemoryUpdated(event.memoryUndoEventId);
          }
          if (event.sources != null &&
              _messages.isNotEmpty &&
              _messages.last.isAssistant) {
            _recordActivity('searching', query: _streamSearchQuery);
            final sourceMessage = _messages.last;
            final sources = List<Map<String, dynamic>>.from(event.sources!);
            sourceMessage.sources = sources;
            _sourcesByMessageId[sourceMessage.id] = sources;
            if (sourceMessage.isInBox) {
              unawaited(
                _service.updateMessageContent(
                  sourceMessage,
                  sourceMessage.content,
                  sync: false,
                ),
              );
            }
            setState(() {});
          }

          // Metadados confiáveis de entrega: separam integridade do ZIP da
          // validação sintática real dos arquivos que ele contém.
          if (event.artifact != null &&
              _messages.isNotEmpty &&
              _messages.last.isAssistant) {
            final artifacts = _artifactsByMessageId.putIfAbsent(
              _messages.last.id,
              () => <Map<String, dynamic>>[],
            );
            final incoming = Map<String, dynamic>.from(event.artifact!);
            final artifactId = incoming['artifact_id']?.toString();
            if (artifactId == null ||
                artifactId.isEmpty ||
                !artifacts.any((a) => a['artifact_id'] == artifactId)) {
              artifacts.add(incoming);
              _messages.last.artifacts = [
                ..._messages.last.artifacts.where(
                  (a) => a['kind'] == 'image' && a['artifact_id'] == null,
                ),
                ...artifacts,
              ];
              // Salva imediatamente se esta mensagem já estiver no Hive.
              // Respostas novas são salvas completas em onDone/onError.
              if (_messages.last.isInBox) {
                unawaited(
                  _service.updateMessageContent(
                    _messages.last,
                    _messages.last.content,
                    sync: false,
                  ),
                );
              }
              setState(() {});
            }
          }

          // Imagem gerada pelo backend (GPT Image 2.5 Sunburst)
          if (event.imageBase64 != null && event.imageBase64!.isNotEmpty) {
            final assistant = _messages.where((m) => m.isAssistant).toList();
            if (assistant.isNotEmpty) {
              final imageStore = _storeGeneratedImage(
                generationEpoch: generationEpoch,
                data: event.imageBase64!,
                mime: event.imageMime ?? 'image/png',
                messageId: assistant.last.id,
                prompt: event.imagePrompt,
                beforePath: _pendingBeforePath,
              );
              _pendingGeneratedImages.add(imageStore);
            }
          }

          final token = event.token;
          if (token == null) return;

          final isFirstToken = !_firstTokenReceived;
          _firstTokenReceived = true;
          _streamPhase = 'typing';
          if (_voiceResponsePending) {
            // Mantém a resposta fora da UI enquanto a Gama ainda está
            // gerando. O conteúdo será revelado quando o áudio começar.
            _voiceResponseBuffer += token;
            _liveSpeech?.append(token);
          } else if (_messages.isNotEmpty && _messages.last.isAssistant) {
            _queueStreamText(token);
          }
          if (isFirstToken && mounted) setState(() {});
        },
        onDone: () async {
          if (!_generation.isCurrent(generationEpoch)) return;
          _streamSubscription = null;
          final isVoiceReply = _voiceResponsePending;
          // Evita corrida: a geração pode fechar enquanto a imagem ainda
          // está sendo escrita no disco/Hive. Aguarde antes de consolidar.
          if (_pendingGeneratedImages.isNotEmpty) {
            await Future.wait(List<Future<void>>.from(_pendingGeneratedImages));
            _pendingGeneratedImages.clear();
          }
          if (!_generation.isCurrent(generationEpoch)) return;
          _voiceResponseBuffer = _voiceResponseBuffer
              .replaceAll(
                RegExp(
                  r'\[\[GAMA_FILES\]\][\s\S]*?\[\[/GAMA_FILES\]\]',
                  caseSensitive: false,
                ),
                '',
              )
              .trim();
          if (_messages.isNotEmpty && _messages.last.isAssistant) {
            final completedText = _streamRawText
                .toString()
                .replaceAll(
                  RegExp(
                    r'\[\[GAMA_FILES\]\][\s\S]*?\[\[/GAMA_FILES\]\]',
                    caseSensitive: false,
                  ),
                  '',
                )
                .trim();
            // A imagem pode ser salva na biblioteca enquanto o texto da
            // resposta ainda está chegando. Preserve o bloco anexado pelo
            // _storeGeneratedImage em vez de sobrescrevê-lo ao fechar o stream.
            final generatedImageBlocks =
                RegExp(
                      r'\[gama_image_file\][\s\S]*?\[/gama_image_file\]|'
                      r'\[gama_image\][\s\S]*?\[/gama_image\]',
                    )
                    .allMatches(_messages.last.content)
                    .map((match) => match.group(0)!);
            _messages.last.content = [
              if (!isVoiceReply && completedText.isNotEmpty) completedText,
              ...generatedImageBlocks,
            ].join('\n\n');
            _resetStreamReveal();
          }
          final latestAssistant =
              _messages.isNotEmpty && _messages.last.isAssistant
              ? _messages.last
              : null;
          final hasArtifact =
              latestAssistant != null &&
              (_artifactsByMessageId[latestAssistant.id]?.isNotEmpty ?? false);
          final hasResponse = isVoiceReply
              ? (_voiceResponseBuffer.trim().isNotEmpty ||
                    (latestAssistant?.content.trim().isNotEmpty ?? false) ||
                    hasArtifact)
              : ((latestAssistant?.content.trim().isNotEmpty ?? false) ||
                    hasArtifact);
          if (!hasResponse) {
            final speech = _liveSpeech;
            _liveSpeech = null;
            if (speech != null) await speech.cancel();
            _stopGenerationClock();
            _discardVariant(latestAssistant);
            if (mounted) {
              setState(() {
                _lastAttemptId = null;
                _isLoading = false;
                _streamPhase = '';
                _failedAssistantMessageId = latestAssistant?.id;
                _chatErrorMessage =
                    'Não recebi resposta do servidor. Tente novamente.';
                _voiceResponsePending = false;
                _voiceResponseBuffer = '';
                _speakNextReply = false;
                _isSpeaking = false;
              });
            }
            await ConversationSyncService.instance.clearPendingGeneration(
              assistantMessage.id,
              attemptId: attemptId,
            );
            if (!_generation.isCurrent(generationEpoch)) return;
            _regeneratingAssistantMessage = null;
            _regeneratingUserMessage = null;
            return;
          }

          if (mounted) {
            setState(() {
              _isLoading = false;
              _streamPhase = '';
            });
          }
          _stopGenerationClock();
          if (_followStream) _scrollToBottom(force: true);

          if (_messages.isNotEmpty && _messages.last.isAssistant) {
            final responseText = isVoiceReply
                ? _voiceResponseBuffer
                : extractGamaImages(_messages.last.content).$1;
            final assistantToSave = _messages.last;
            if (!isVoiceReply && mounted) {
              _maybeOpenCodePanel(assistantToSave, generationEpoch);
            }
            if (isVoiceReply) {
              // Preserve imagens criadas pela ferramenta mesmo quando a
              // resposta textual é revelada pelo TTS. O áudio fala apenas
              // responseText; o histórico mantém os blocos de mídia.
              final imageBlocks =
                  RegExp(
                        r'\[gama_image_file\][\s\S]*?\[/gama_image_file\]|'
                        r'\[gama_image\][\s\S]*?\[/gama_image\]',
                      )
                      .allMatches(assistantToSave.content)
                      .map((match) => match.group(0)!)
                      .toList();
              assistantToSave.content = [
                responseText,
                ...imageBlocks,
              ].where((part) => part.trim().isNotEmpty).join('\n\n');
              _voiceReplyDisplayMessageId = assistantToSave.id;
              // A fala pode ter começado antes de o stream terminar.
              // Não apague as frases que já foram reproduzidas.
              if (_liveSpeech == null) _voiceReplyDisplayedText.value = '';
            }
            try {
              final pendingWrite = _assistantPersistence;
              if (pendingWrite != null) await pendingWrite;
              if (!_generation.isCurrent(generationEpoch)) return;
              if (assistantToSave.isInBox) {
                await _service.updateMessageContent(
                  assistantToSave,
                  assistantToSave.content,
                );
              } else {
                await _service.addMessage(assistantToSave);
              }
              await ConversationSyncService.instance.clearPendingGeneration(
                assistantToSave.id,
                attemptId: attemptId,
              );
              // A resposta já está no Hive antes de iniciar qualquer TTS.
              if (!_generation.isCurrent(generationEpoch)) return;
              if (mounted) {
                if (isVoiceReply && _liveSpeech != null) {
                  final speech = _liveSpeech!;
                  try {
                    await speech.finish();
                  } finally {
                    if (identical(_liveSpeech, speech)) _liveSpeech = null;
                    if (_generation.isCurrent(generationEpoch) &&
                        _voiceReplyDisplayMessageId == assistantToSave.id) {
                      _speakNextReply = false;
                      _voiceReplyDisplayMessageId = null;
                      _voiceReplyDisplayedText.value = '';
                      if (mounted) setState(() => _isSpeaking = false);
                    }
                  }
                } else if (isVoiceReply) {
                  await _maybeSpeak(responseText, revealWhileSpeaking: true);
                } else {
                  await _maybeSpeak(responseText);
                }
              }
              if (!_generation.isCurrent(generationEpoch)) return;
              unawaited(
                _ensureConversationTitle(
                  userMessage: rawText.isEmpty ? 'Arquivo anexado' : rawText,
                  assistantMessage: responseText,
                ),
              );
              _failedAssistantMessageId = null;
              _retryRawText = null;
              _retryAttachments = <ProcessedAttachment>[];
              _chatErrorMessage = null;
              _regeneratingAssistantMessage = null;
              _regeneratingUserMessage = null;
            } catch (e, stack) {
              logSwallowed(e, stack, context: 'concluir a resposta');
              ConversationSyncService.instance.releaseGeneration(attemptId);
              if (!_generation.isCurrent(generationEpoch)) return;
              // Se o áudio falhar, ainda mostramos a resposta completa para
              // não perder a mensagem que o servidor já gerou.
              if (isVoiceReply && mounted) {
                setState(() {
                  if (_messages.isNotEmpty && _messages.last.isAssistant) {
                    _messages.last.content = responseText;
                  }
                });
              }
              if (!assistantToSave.isInBox) {
                await _service.addMessage(assistantToSave);
              } else {
                await _service.updateMessageContent(
                  assistantToSave,
                  assistantToSave.content,
                );
              }
              if (!_generation.isCurrent(generationEpoch)) return;
              unawaited(
                _ensureConversationTitle(
                  userMessage: rawText.isEmpty ? 'Arquivo anexado' : rawText,
                  assistantMessage: responseText,
                ),
              );
              _failedAssistantMessageId = null;
              _retryRawText = null;
              _retryAttachments = <ProcessedAttachment>[];
              _chatErrorMessage = null;
              _regeneratingAssistantMessage = null;
              _regeneratingUserMessage = null;
              if (mounted && e is! ChatApiException) {
                _snack(friendlyError(e, acao: 'reproduzir a resposta'));
              }
            } finally {
              if (_generation.isCurrent(generationEpoch)) {
                _voiceResponsePending = false;
                _voiceResponseBuffer = '';
                if (mounted && _voiceConversationMode) {
                  unawaited(_resumeVoiceConversation());
                }
              }
            }
          }
        },
        onError: (Object e, StackTrace stack) async {
          logSwallowed(e, stack, context: 'receber a resposta');
          if (!_generation.isCurrent(generationEpoch)) return;
          final speech = _liveSpeech;
          _liveSpeech = null;
          if (speech != null) await speech.cancel();
          _stopGenerationClock();
          _resetStreamReveal();
          final friendly = e is ChatApiException
              ? e.message
              : friendlyError(e, acao: 'receber a resposta completa');
          final failed = _messages.isNotEmpty && _messages.last.isAssistant
              ? _messages.last
              : null;
          final partial =
              _voiceResponsePending && _voiceResponseBuffer.isNotEmpty
              ? _voiceResponseBuffer
              : _streamRawText.toString();
          if (failed != null && partial.trim().isNotEmpty) {
            failed.content = partial;
            try {
              final pendingWrite = _assistantPersistence;
              if (pendingWrite != null) await pendingWrite;
              if (!_generation.isCurrent(generationEpoch)) return;
              if (failed.isInBox) {
                await _service.updateMessageContent(failed, partial, sync: false);
              } else {
                await _service.addMessage(failed, sync: false);
              }
            } catch (persistError) {
              debugPrint(
                'Não foi possível persistir resposta parcial: $persistError',
              );
            }
          }
          if (!_generation.isCurrent(generationEpoch)) return;
          if (mounted) {
            setState(() {
              _failedAssistantMessageId = failed?.id;
              if (e is ChatApiException && e.attemptFinished) _lastAttemptId = null;
              _chatErrorMessage = friendly;
              _failedRequestRetryable = e is! ChatApiException || e.retryable;
              _isLoading = false;
              _streamPhase = '';
              _voiceResponsePending = false;
              _voiceResponseBuffer = '';
              _speakNextReply = false;
              _isSpeaking = false;
            });
          }
          _regeneratingAssistantMessage = null;
          _regeneratingUserMessage = null;
          ConversationSyncService.instance.releaseGeneration(attemptId);
          unawaited(ConversationSyncService.instance.syncPendingGenerations());
        },
        cancelOnError: true,
      );
    } catch (e, stack) {
      logSwallowed(e, stack, context: 'enviar a mensagem');
      ConversationSyncService.instance.releaseGeneration(attemptId);
      _stopGenerationClock();
      if (!mounted) return;
      final friendly = e is ChatApiException
          ? e.message
          : friendlyError(e, acao: 'enviar a mensagem');
      final failed = _messages.isNotEmpty && _messages.last.isAssistant
          ? _messages.last
          : null;
      _discardVariant(failed);
      setState(() {
        _failedAssistantMessageId = failed?.id;
        _chatErrorMessage = friendly;
        _failedRequestRetryable = e is! ChatApiException || e.retryable;
        _isLoading = false;
        _streamPhase = '';
        _voiceResponsePending = false;
        _voiceResponseBuffer = '';
        _speakNextReply = false;
        _isSpeaking = false;
      });
      _regeneratingAssistantMessage = null;
      _regeneratingUserMessage = null;
    }
  }

  Future<void> _stopGeneration() async {
    if (_stoppingGeneration || (!_isLoading && !_isSpeaking)) return;
    _stoppingGeneration = true;
    try {
      await _stopGenerationNow();
    } finally {
      _stoppingGeneration = false;
    }
  }

  Future<void> _cancelRemoteGeneration(String id, String attemptId) async {
    final scope = _service.activeScope;
    try {
      await ConversationSyncService.instance.markCancellation(id, attemptId);
    } catch (error, stack) {
      logSwallowed(error, stack, context: 'salvar pedido de cancelamento');
    }
    try {
      if (!_service.ownsScope(scope)) return;
      if (await _ollama.cancelChatGeneration(id, attemptId: attemptId)) {
        return;
      }
    } catch (error, stack) {
      logSwallowed(error, stack, context: 'cancelar a geração');
    }
    if (mounted) _snack('Geração parada no aparelho. O servidor ainda não confirmou o cancelamento.');
  }

  Future<void> _stopGenerationNow() async {
    final wasGenerating = _isLoading;
    final stopEpoch = _generation.start();
    final speech = _liveSpeech;
    _liveSpeech = null;
    final subscription = _streamSubscription;
    _streamSubscription = null;
    _stopGenerationClock();
    _resetStreamReveal();
    final activeAssistant = _messages.isNotEmpty && _messages.last.isAssistant
        ? _messages.last
        : null;
    final attemptId = _lastAttemptId;
    final remoteCancellation = wasGenerating && activeAssistant != null && attemptId != null
        ? _cancelRemoteGeneration(activeAssistant.id, attemptId)
        : null;
    try {
      await subscription?.cancel();
      if (speech != null) await speech.cancel();
    } catch (error, stack) {
      logSwallowed(error, stack, context: 'parar o stream');
    }
    try {
      await TtsService.instance.stop();
    } catch (error, stack) {
      logSwallowed(error, stack, context: 'parar áudio');
    }
    if (!mounted || !_generation.isCurrent(stopEpoch)) return;
    final lastMessage = wasGenerating ? activeAssistant : null;
    if (lastMessage != null) {
      if (_voiceResponsePending && _voiceResponseBuffer.isNotEmpty) {
        lastMessage.content = _voiceResponseBuffer;
      } else if (_streamRawText.length > 0) {
        lastMessage.content = _streamRawText.toString();
      }
      if (lastMessage.content.isNotEmpty) {
        try {
          final pending = _assistantPersistence;
          if (pending != null) await pending;
          if (!_generation.isCurrent(stopEpoch)) return;
          if (lastMessage.isInBox) {
            await _service.updateMessageContent(
              lastMessage,
              lastMessage.content,
              sync: false,
            );
          } else {
            await _service.addMessage(lastMessage, sync: false);
          }
        } catch (error, stack) {
          logSwallowed(error, stack, context: 'salvar resposta interrompida');
        }
      }
    }
    if (!mounted || !_generation.isCurrent(stopEpoch)) return;
    _voiceResponsePending = false;
    _voiceResponseBuffer = '';
    _voiceReplyDisplayMessageId = null;
    _speechReveal.reset();
    _voiceReplyDisplayedText.value = '';
    _speakNextReply = false;
    _isSpeaking = false;
    _chatErrorMessage = null;
    _regeneratingAssistantMessage = null;
    _regeneratingUserMessage = null;
    setState(() {
      if (lastMessage != null &&
          lastMessage.isAssistant &&
          lastMessage.content.isEmpty) {
        if (lastMessage.variants.isNotEmpty) {
          _discardVariant(lastMessage);
        } else {
          _messages.remove(lastMessage);
        }
      }
      _isLoading = false;
      _streamPhase = '';
    });
    ConversationSyncService.instance.releaseGeneration(attemptId);
    if (remoteCancellation != null) {
      await remoteCancellation;
      await ConversationSyncService.instance.syncPendingGenerations();
    }
  }

  Future<void> _clearCurrentConversation() async {
    final removed = List<Message>.from(_messages);
    if (removed.isEmpty) return;
    _clearMessagesTimer?.cancel();
    setState(() => _messages.clear());
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text('Conversa limpa'),
        duration: const Duration(seconds: 5),
        action: SnackBarAction(
          label: 'Desfazer',
          onPressed: () {
            _clearMessagesTimer?.cancel();
            if (mounted) {
              setState(() {
                _messages = [...removed, ..._messages]
                  ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
              });
            }
          },
        ),
      ),
    );
    _clearMessagesTimer = Timer(const Duration(seconds: 5), () {
      _clearMessagesTimer = null;
      // ignore: unawaited_futures
      _service.deleteMessages(removed);
    });
  }

  String _attachmentPrompt(String action) {
    final kind = _attachments.isEmpty
        ? AttachmentKind.other
        : _attachments.first.kind;
    final subject = switch (kind) {
      AttachmentKind.image => 'imagem',
      AttachmentKind.video => 'vídeo',
      AttachmentKind.audio => 'áudio',
      AttachmentKind.zip => 'projeto compactado',
      AttachmentKind.pdf => 'PDF',
      _ => 'arquivo',
    };
    return switch (action) {
      'Resuma' => 'Resuma o conteúdo do $subject que enviei.',
      'Analise' => 'Analise o $subject que enviei e destaque o que importa.',
      _ => 'Extraia os pontos principais e os próximos passos do $subject.',
    };
  }

  @override
  void dispose() {
    ConversationSyncService.instance.recoveredMessage.removeListener(_onRecoveredConversation);
    ConversationSyncService.instance.releaseGeneration(_lastAttemptId);
    _windowsStopController?.detach(this);
    _manualSpeechEpoch++;
    if (_isSpeaking || TtsService.instance.isBusy) {
      unawaited(TtsService.instance.stop());
    }
    final speech = _liveSpeech;
    _liveSpeech = null;
    if (speech != null) unawaited(speech.cancel());
    SettingsService.instance.removeListener(_onModeSettingsChanged);
    _generation.invalidate();
    _generationClock.dispose();
    _cancelSpeechRestart();
    _micArmed = false;
    try {
      _speech.stop();
    } catch (error, stack) {
      logSwallowed(error, stack);
    }
    final activeAssistant = _messages.isNotEmpty && _messages.last.isAssistant
        ? _messages.last
        : null;
    if (_isLoading && activeAssistant != null) {
      final partial = _voiceResponsePending && _voiceResponseBuffer.isNotEmpty
          ? _voiceResponseBuffer
          : _streamRawText.toString();
      if (partial.trim().isNotEmpty) {
        activeAssistant.content = partial;
        _assistantPersistence = activeAssistant.isInBox
            ? _service.updateMessageContent(
                activeAssistant,
                partial,
                sync: false,
              )
            : _service.addMessage(activeAssistant, sync: false);
        unawaited(_assistantPersistence!);
      }
    }
    _resetStreamReveal();
    _voiceAutoSendTimer?.cancel();
    _draftSaveTimer?.cancel();
    unawaited(_persistDraft(_controller.text));
    _controller.removeListener(_queueDraftSave);
    _scrollController.removeListener(_handleScrollChange);
    _controller.dispose();
    _composerFocusNode.dispose();
    _scrollController.dispose();
    _streamingText.dispose();
    _voiceReplyDisplayedText.dispose();
    super.dispose();
  }

  Widget _buildModeFloatingControl(
    BuildContext context, {
    bool compact = false,
  }) {
    final palette = context.gama;
    final menu = PopupMenuButton<GamaMode>(
      enabled: !_isLoading,
      tooltip: 'Selecionar modo de IA',
      onSelected: (value) async {
        if (_mode == value) return;
        setState(() => _mode = value);
        await SettingsService.instance.setMode(value);
      },
      itemBuilder: (context) => [
        const PopupMenuItem(
          value: GamaMode.conversar,
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.chat_bubble_outline_rounded),
            title: Text('Conversar'),
            subtitle: Text('Conversas e tarefas do dia a dia'),
          ),
        ),
        const PopupMenuItem(
          value: GamaMode.programar,
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.code_rounded),
            title: Text('Programar'),
            subtitle: Text('Código e análise técnica'),
          ),
        ),
      ],
      padding: EdgeInsets.zero,
      shape: palette.isCyberpunk
          ? null
          : RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: SizedBox(
        height: _headerControlHeight,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 13),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                _mode == GamaMode.conversar
                    ? Icons.chat_bubble_outline_rounded
                    : Icons.auto_awesome_rounded,
                size: 17,
                color: palette.textPrimary,
              ),
              if (!compact) ...[
                const SizedBox(width: 8),
                Text(
                  _mode == GamaMode.conversar ? 'Conversar' : 'Programar',
                  style: TextStyle(
                    color: palette.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
              const SizedBox(width: 4),
              Icon(
                Icons.expand_more_rounded,
                size: 18,
                color: palette.textSecondary,
              ),
            ],
          ),
        ),
      ),
    );
    if (palette.isCyberpunk) return GamaFloatingControl(child: menu);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: palette.border.withValues(alpha: 0.55)),
        color: palette.surfaceCard,
      ),
      child: ClipRRect(borderRadius: BorderRadius.circular(23), child: menu),
    );
  }

  Widget _buildConversationHeading(BuildContext context) {
    return AnimatedBuilder(
      animation: _service,
      builder: (context, _) {
        final savedTitle = _service
            .conversationById(widget.conversationId)
            ?.title
            .trim();
        final title = (savedTitle == null || savedTitle.isEmpty)
            ? (widget.oficinaKind?.conversationTitle ?? 'Nova conversa')
            : savedTitle;
        return Semantics(
          header: true,
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: context.gama.textSecondary,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              letterSpacing: .1,
            ),
          ),
        );
      },
    );
  }

  Widget _buildAttachmentTray(BuildContext context) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 0),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            context.gama.surfaceCard.withValues(alpha: 0.84),
            context.gama.surfaceHover.withValues(alpha: 0.76),
          ],
        ),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: context.gama.border.withValues(alpha: 0.8)),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: _attachments.map((a) {
          if (a.kind.name == 'image' && a.sourcePath != null) {
            return Container(
              width: 220,
              padding: const EdgeInsets.all(7),
              decoration: BoxDecoration(
                color: context.gama.surfaceCard,
                borderRadius: BorderRadius.circular(13),
                border: Border.all(color: context.gama.border),
              ),
              child: Row(
                children: [
                  GestureDetector(
                    onTap: () => _showPendingImagePreview(a),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Image.file(
                        File(a.sourcePath!),
                        width: 56,
                        height: 56,
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) => Container(
                          width: 56,
                          height: 56,
                          color: context.gama.surfaceHover,
                          child: const Icon(Icons.broken_image_outlined),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: GestureDetector(
                      onTap: () => _showPendingImagePreview(a),
                      child: Text(
                        a.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: context.gama.textPrimary,
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Remover anexo',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => setState(() => _attachments.remove(a)),
                    icon: const Icon(Icons.close_rounded, size: 17),
                    constraints: const BoxConstraints.tightFor(
                      width: 28,
                      height: 32,
                    ),
                    padding: EdgeInsets.zero,
                  ),
                ],
              ),
            );
          }
          return Container(
            padding: const EdgeInsets.only(left: 4, right: 4),
            decoration: BoxDecoration(
              color: context.gama.surfaceCard,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: context.gama.border),
            ),
            child: Chip(
              avatar: CircleAvatar(
                backgroundColor: context.gama.accentSoft,
                child: Icon(
                  a.kind.name == 'image'
                      ? Icons.image_rounded
                      : a.kind.name == 'video'
                      ? Icons.movie_creation_outlined
                      : a.kind.name == 'zip'
                      ? Icons.folder_zip_rounded
                      : a.kind.name == 'pdf'
                      ? Icons.picture_as_pdf_rounded
                      : Icons.insert_drive_file_rounded,
                  size: 16,
                  color: context.gama.accent,
                ),
              ),
              label: Text(
                a.label,
                style: TextStyle(fontSize: 12, color: context.gama.textPrimary),
              ),
              backgroundColor: Colors.transparent,
              side: BorderSide.none,
              deleteIcon: Icon(
                Icons.close_rounded,
                size: 16,
                color: context.gama.textMuted,
              ),
              onDeleted: () {
                setState(() => _attachments.remove(a));
              },
            ),
          );
        }).toList(),
      ),
    );
  }

  void _measureComposer() {
    if (_composerMeasurementPending) return;
    _composerMeasurementPending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _composerMeasurementPending = false;
      if (!mounted) return;
      final height = _composerLayoutKey.currentContext?.size?.height;
      if (height == null || height == _composerHeight) return;
      final userScrollDirection = _scrollController.hasClients
          ? _scrollController.position.userScrollDirection
          : ScrollDirection.idle;
      final keepAtEnd =
          _nearBottomCache &&
          (!_isLoading || _followStream) &&
          userScrollDirection == ScrollDirection.idle;
      setState(() => _composerHeight = height);
      if (keepAtEnd) _scrollToBottom(force: true);
    });
  }

  Widget _buildComposerOverlay(BuildContext context) {
    return ChatComposer(
      controller: _controller,
      focusNode: _composerFocusNode,
      isLoading: _isLoading,
      isListening: _isListening,
      hasAttachments: _attachments.isNotEmpty,
      attachmentsReady:
          !_processingAttachment &&
          !_waitingForAttachment &&
          !_attachmentProcessingFailed,
      mode: _mode,
      onAttach: _showAttachMenu,
      onToggleListen: _toggleListen,
      onOpenVoice: widget.oficinaKind == null ? _openVoiceMode : null,
      onSend: _sendMessage,
      onSpeakSend: _sendMessageWithVoiceReply,
      onPasteImage: _pasteClipboardContent,
      showSlashMenu: _showSlashSuggestions,
      oficinaKind: widget.oficinaKind,
      placeholder: switch (widget.oficinaKind) {
        OficinaKind.imagem => 'Descreva a imagem que quer criar…',
        OficinaKind.video => 'Descreva o vídeo…',
        OficinaKind.programar =>
          'Peça um app, anexe um ZIP ou cole um link do GitHub…',
        null => null,
      },
      onExitOficina: widget.oficinaKind == null
          ? null
          : () async {
              await _service.updateConversationMode(
                widget.conversationId,
                null,
              );
              if (context.mounted) {
                Navigator.of(context).popUntil((route) => route.isFirst);
              }
            },
      imageAspectRatio: _imageAspectRatio,
      imageStyle: _imageStyle,
      videoDuration: _videoDuration,
      videoResolution: _videoResolution,
      videoAspectRatio: _videoAspectRatio,
      videoGenerateAudio: _videoGenerateAudio,
      onVideoDurationChanged: (v) => setState(() => _videoDuration = v),
      onVideoResolutionChanged: (v) => setState(() => _videoResolution = v),
      onVideoAspectRatioChanged: (v) => setState(() => _videoAspectRatio = v),
      onVideoGenerateAudioChanged: (v) =>
          setState(() => _videoGenerateAudio = v),
      onImageAspectRatioChanged: (value) {
        setState(() => _imageAspectRatio = value);
        unawaited(_saveImageSetting('oficina_image_ratio', value));
      },
      onImageStyleChanged: (value) {
        setState(() => _imageStyle = value);
        unawaited(_saveImageSetting('oficina_image_style', value));
      },
      oficinaShortcuts: widget.oficinaKind == OficinaKind.programar
          ? [
              ActionChip(
                avatar: const Icon(Icons.folder_zip_outlined, size: 16),
                label: const Text('Anexar ZIP'),
                onPressed: () => _pickFiles(zipOnly: true),
              ),
              ActionChip(
                avatar: const Icon(Icons.link_rounded, size: 16),
                label: const Text('Colar link do GitHub'),
                onPressed: () {
                  _controller.text =
                      'Analise este repositório: https://github.com/';
                  _composerFocusNode.requestFocus();
                },
              ),
              ActionChip(
                avatar: const Icon(Icons.bug_report_outlined, size: 16),
                label: const Text('Colar erro'),
                onPressed: () {
                  _controller.text = 'Explique este erro:\n';
                  _composerFocusNode.requestFocus();
                },
              ),
            ]
          : const [],
      onSlashCommandSelected: _selectSlashCommand,
      onStop: _stopGeneration,
      onModeChanged: (m) async {
        setState(() => _mode = m);
        await SettingsService.instance.setMode(m);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final isWideDesktop = widget.persistentSidebar;
    final today = DateTime.now();
    final messagePresentation = ChatMessagePresentation(
      messages: _messages,
      window: _historyWindow,
    );
    final lastAssistantIndex = messagePresentation.lastAssistantIndex;
    final cyberpunk = context.gama.isCyberpunk;
    final topInset =
        MediaQuery.paddingOf(context).top +
        _headerControlHeight +
        2 * _headerVerticalPadding +
        (cyberpunk ? GamaCyberpunkHeaderRule.height : 0);
    final bottomInset = _composerHeight + _messageInset;
    _measureComposer();
    final chatContent = Material(
      color: Colors.transparent,
      child: DropTarget(
        onDragDone: _handleDroppedFiles,
        onDragEntered: (_) {
          if (mounted) setState(() => _draggingFiles = true);
        },
        onDragExited: (_) {
          if (mounted) setState(() => _draggingFiles = false);
        },
        child: Stack(
          children: [
            Column(
              children: [
                if (_draggingFiles)
                  Container(
                    width: double.infinity,
                    color: context.gama.accentSoft,
                    padding: const EdgeInsets.symmetric(vertical: 7),
                    child: Text(
                      'Solte os arquivos para anexá-los',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: context.gama.accentBright,
                        fontSize: 12,
                      ),
                    ),
                  ),
                // Messages
                if (!_isLoading)
                  ValueListenableBuilder<Map<String, PendingGeneration>>(
                    valueListenable: ConversationSyncService.instance.generationNotices,
                    builder: (context, entries, _) {
                      final notice = entries.entries.where(
                        (e) => e.value.conversation == widget.conversationId,
                      ).lastOrNull;
                      if (notice == null) return const SizedBox.shrink();
                      return ListTile(
                        dense: true,
                        title: Text(notice.value.description),
                        trailing: notice.value.terminal || const {'unknown', 'unconfirmed'}.contains(notice.value.status)
                            ? IconButton(
                                tooltip: notice.value.terminal ? 'Dispensar aviso' : 'Encerrar verificação desta tentativa',
                                icon: const Icon(Icons.close),
                                onPressed: () => ConversationSyncService.instance.clearPendingGeneration(
                                  notice.key, attemptId: notice.value.attempt,
                                ),
                              )
                            : null,
                      );
                    },
                  ),
                Expanded(
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: AnimatedSwitcher(
                          duration: MediaQuery.of(context).disableAnimations
                              ? Duration.zero
                              : GamaMotion.standard,
                          switchInCurve: GamaMotion.curve,
                          switchOutCurve: Curves.easeInCubic,
                          child: _messages.isEmpty
                              ? EmptyState(
                                  key: const ValueKey('chat-empty'),
                                  topInset: topInset,
                                  bottomInset: bottomInset,
                                  oficinaKind: widget.oficinaKind,
                                  attachmentKinds: _attachments
                                      .map((attachment) => attachment.kind)
                                      .toList(growable: false),
                                  draft: _controller,
                                  onSuggestion: (action, text) {
                                    if (widget.oficinaKind != null) {
                                      _controller.text = text;
                                      if (widget.oficinaKind ==
                                              OficinaKind.imagem &&
                                          _attachments.isEmpty &&
                                          (text.contains('imagem anexada') ||
                                              text.startsWith(
                                                'Analise esta imagem',
                                              ))) {
                                        _showAttachMenu();
                                        return;
                                      }
                                      _composerFocusNode.requestFocus();
                                      return;
                                    }
                                    if (action ==
                                        EmptySuggestionAction.reviewProject) {
                                      _controller.text = 'Revise meu projeto e destaque problemas e melhorias.';
                                      _showAttachMenu();
                                      return;
                                    }
                                    if (action ==
                                        EmptySuggestionAction.explainError) {
                                      _controller.text =
                                          'Explique este erro:\n';
                                      _composerFocusNode.requestFocus();
                                      return;
                                    }
                                    _controller.text = switch (action) {
                                      EmptySuggestionAction.write =>
                                        'Ajude-me a escrever: ',
                                      EmptySuggestionAction.explain => 'Explique este assunto de forma simples: ',
                                      EmptySuggestionAction.brainstorm =>
                                        'Ajude-me a pensar em ideias para: ',
                                      EmptySuggestionAction
                                          .summarizeAttachment =>
                                        _attachmentPrompt('Resuma'),
                                      EmptySuggestionAction
                                          .describeAttachment =>
                                        'Descreva a imagem anexada com detalhes visuais claros, incluindo textos legíveis, se houver.',
                                      EmptySuggestionAction.analyzeAttachment =>
                                        _attachmentPrompt('Analise'),
                                      EmptySuggestionAction.extractTasks =>
                                        _attachmentPrompt(
                                          'Extraia os pontos principais e as tarefas de',
                                        ),
                                      EmptySuggestionAction.editAttachment => 'Sugira alterações para a imagem anexada.',
                                      _ => 'Ajude-me com: ',
                                    };
                                    _composerFocusNode.requestFocus();
                                  },
                                )
                              : NotificationListener<ScrollNotification>(
                                  key: const ValueKey('chat-messages'),
                                  onNotification: _handleListScrollNotification,
                                  child: ListView.builder(
                                    controller: _scrollController,
                                    padding: EdgeInsets.fromLTRB(
                                      16,
                                      topInset + _messageInset,
                                      16,
                                      bottomInset,
                                    ),
                                    scrollCacheExtent: const ScrollCacheExtent.pixels(320),
                                    itemCount: messagePresentation.itemCount,
                                    itemBuilder: (context, listIndex) {
                                      if (messagePresentation.isLoadEarlierRow(
                                        listIndex,
                                      )) {
                                        return Center(
                                          child: Padding(
                                            padding: const EdgeInsets.only(
                                              bottom: 14,
                                            ),
                                            child: TextButton.icon(
                                              onPressed: _loadEarlierMessages,
                                              icon: const Icon(
                                                Icons.history_rounded,
                                                size: 18,
                                              ),
                                              label: Text(
                                                'Carregar mensagens anteriores (${messagePresentation.olderCount})',
                                              ),
                                            ),
                                          ),
                                        );
                                      }
                                      // Mantém o índice REAL usado por editar,
                                      // regenerar, anexos e histórico de fontes.
                                      final index = messagePresentation
                                          .messageIndexForRow(listIndex);
                                      final msg = _messages[index];
                                      final isUser = msg.isUser;
                                      final isLastAssistant =
                                          !isUser &&
                                          index == _messages.length - 1;

                                      final isSelected =
                                          _selectedMessageId == msg.id;
                                      final startsDay = messagePresentation
                                          .startsDayAt(index);

                                      final bubble = TweenAnimationBuilder<double>(
                                        key: ValueKey(
                                          'message-enter-${msg.id}',
                                        ),
                                        tween: Tween(
                                          begin:
                                              msg.id == _newMessageAnimationId
                                              ? 0.0
                                              : 1.0,
                                          end: 1.0,
                                        ),
                                        duration:
                                            MediaQuery.of(context)
                                                .disableAnimations
                                            ? Duration.zero
                                            : msg.id == _newMessageAnimationId
                                            ? const Duration(milliseconds: 180)
                                            : Duration.zero,
                                        curve: Curves.easeOutCubic,
                                        onEnd: () {
                                          if (mounted &&
                                              _newMessageAnimationId ==
                                                  msg.id) {
                                            setState(
                                              () =>
                                                  _newMessageAnimationId = null,
                                            );
                                          }
                                        },
                                        child: Semantics(
                                          container: true,
                                          explicitChildNodes: true,
                                          label: isUser
                                              ? 'Você disse'
                                              : '$kAppName respondeu',
                                          child: _messageInteraction(
                                            msg,
                                            index,
                                            child: RepaintBoundary(
                                              key: _messageKeyFor(msg.id),
                                              child: Center(
                                                child: ConstrainedBox(
                                                  constraints:
                                                      const BoxConstraints(
                                                        maxWidth: 760,
                                                      ),
                                                  child: Align(
                                                    alignment: isUser
                                                        ? Alignment.centerRight
                                                        : Alignment.centerLeft,
                                                    child: Column(
                                                      crossAxisAlignment: isUser
                                                          ? CrossAxisAlignment
                                                                .end
                                                          : CrossAxisAlignment
                                                                .start,
                                                      mainAxisSize:
                                                          MainAxisSize.min,
                                                      children: [
                                                        Container(
                                                          constraints:
                                                              BoxConstraints(
                                                                maxWidth: isUser
                                                                    ? 680
                                                                    : 760,
                                                              ),
                                                          margin:
                                                              EdgeInsets.only(
                                                                bottom: isUser
                                                                    ? 8
                                                                    : 4,
                                                              ),
                                                          padding: isUser
                                                              ? const EdgeInsets.symmetric(
                                                                  horizontal:
                                                                      16,
                                                                  vertical: 12,
                                                                )
                                                              : const EdgeInsets.symmetric(
                                                                  horizontal: 2,
                                                                  vertical: 8,
                                                                ),
                                                          decoration: isUser
                                                              ? BoxDecoration(
                                                                  // Balão sólido, sem gradiente decorativo.
                                                                  color: context
                                                                      .gama
                                                                      .bubbleUser,
                                                                  borderRadius: const BorderRadius.only(
                                                                    topLeft:
                                                                        Radius.circular(
                                                                          22,
                                                                        ),
                                                                    topRight:
                                                                        Radius.circular(
                                                                          22,
                                                                        ),
                                                                    bottomLeft:
                                                                        Radius.circular(
                                                                          22,
                                                                        ),
                                                                    bottomRight:
                                                                        Radius.circular(
                                                                          7,
                                                                        ),
                                                                  ),
                                                                )
                                                              : null,
                                                          child: Column(
                                                            crossAxisAlignment:
                                                                CrossAxisAlignment
                                                                    .start,
                                                            mainAxisSize:
                                                                MainAxisSize
                                                                    .min,
                                                            children: [
                                                              if (!isUser &&
                                                                  msg.id ==
                                                                      _failedAssistantMessageId &&
                                                                  _chatErrorMessage !=
                                                                      null) ...[
                                                                if (msg.content
                                                                    .trim()
                                                                    .isNotEmpty)
                                                                  MessageContentView(
                                                                    standaloneSelection:
                                                                        false,
                                                                    content: msg
                                                                        .content,
                                                                    isUser:
                                                                        false,
                                                                    onTapLink:
                                                                        _openLink,
                                                                  ),
                                                                const SizedBox(
                                                                  height: 8,
                                                                ),
                                                                ChatStatusIndicator(
                                                                  label:
                                                                      _chatErrorMessage!,
                                                                  isError: true,
                                                                  onViewPlan:
                                                                      CommercialLimitMessage.isPlanLimit(
                                                                        _chatErrorMessage,
                                                                      )
                                                                      ? () => Navigator.of(context).push(
                                                                          GamaPageRoute(
                                                                            builder: (
                                                                              _,
                                                                            ) => const CommercialScreen(),
                                                                          ),
                                                                        )
                                                                      : null,
                                                                  onRetry:
                                                                      _isLoading ||
                                                                          !_failedRequestRetryable
                                                                      ? null
                                                                      : _retryLastFailedRequest,
                                                                  onContinue:
                                                                      !_isLoading &&
                                                                          msg.content
                                                                              .trim()
                                                                              .isNotEmpty &&
                                                                          _truncatedMessageIds.contains(
                                                                            msg.id,
                                                                          )
                                                                      ? _continueResponse
                                                                      : null,
                                                                ),
                                                              ] else if (msg
                                                                      .content
                                                                      .isEmpty &&
                                                                  !isUser &&
                                                                  _isLoading &&
                                                                  !_firstTokenReceived)
                                                                widget.oficinaKind ==
                                                                            OficinaKind.imagem &&
                                                                        _streamPhase ==
                                                                            'generating_image'
                                                                    ? _ImageGenerationPlaceholder(
                                                                        aspectRatio:
                                                                            _generationImageAspectRatio,
                                                                        clock:
                                                                            _generationClock,
                                                                        onCancel:
                                                                            _stopGeneration,
                                                                      )
                                                                    : widget.oficinaKind ==
                                                                          OficinaKind
                                                                              .video
                                                                    ? Column(
                                                                        crossAxisAlignment:
                                                                            CrossAxisAlignment.start,
                                                                        children: [
                                                                          _timedStreamStatus(),
                                                                          _VideoGenerationProgress(
                                                                            phase:
                                                                                _streamPhase,
                                                                          ),
                                                                          TextButton.icon(
                                                                            onPressed:
                                                                                _stopGeneration,
                                                                            icon: const Icon(
                                                                              Icons.close_rounded,
                                                                              size: 16,
                                                                            ),
                                                                            label: const Text(
                                                                              'Cancelar',
                                                                            ),
                                                                          ),
                                                                        ],
                                                                      )
                                                                    : _timedStreamStatus()
                                                              else if (!isUser &&
                                                                  isLastAssistant &&
                                                                  _voiceResponsePending &&
                                                                  _voiceReplyDisplayedText
                                                                      .value
                                                                      .isEmpty)
                                                                Column(
                                                                  crossAxisAlignment:
                                                                      CrossAxisAlignment
                                                                          .start,
                                                                  mainAxisSize:
                                                                      MainAxisSize
                                                                          .min,
                                                                  children: [
                                                                    _timedStreamStatus(),
                                                                    const SizedBox(
                                                                      height: 7,
                                                                    ),
                                                                    const _TypingDots(),
                                                                  ],
                                                                )
                                                              else if (!isUser &&
                                                                  isLastAssistant &&
                                                                  _isLoading &&
                                                                  !_voiceResponsePending &&
                                                                  _firstTokenReceived)
                                                                ValueListenableBuilder<
                                                                  String
                                                                >(
                                                                  valueListenable:
                                                                      _streamingText,
                                                                  builder:
                                                                      (
                                                                        context,
                                                                        content,
                                                                        _,
                                                                      ) => widget.oficinaKind == OficinaKind.imagem && _streamPhase == 'generating_image'
                                                                      ? _ImageGenerationPlaceholder(
                                                                          aspectRatio:
                                                                              _generationImageAspectRatio,
                                                                          clock:
                                                                              _generationClock,
                                                                          onCancel:
                                                                              _stopGeneration,
                                                                        )
                                                                      : Column(
                                                                          crossAxisAlignment:
                                                                              CrossAxisAlignment.start,
                                                                          mainAxisSize:
                                                                              MainAxisSize.min,
                                                                          children: [
                                                                            MessageContentView(
                                                                              streaming: true,
                                                                              content: _citationMarkdown(
                                                                                msg.id,
                                                                                content,
                                                                              ),
                                                                              isUser: false,
                                                                              onTapLink: _openLink,
                                                                            ),
                                                                            const _StreamingCursor(),
                                                                          ],
                                                                        ),
                                                                )
                                                              else if (!isUser &&
                                                                  msg.id ==
                                                                      _voiceReplyDisplayMessageId &&
                                                                  _voiceReplyDisplayedText
                                                                      .value
                                                                      .isEmpty)
                                                                const Column(
                                                                  crossAxisAlignment:
                                                                      CrossAxisAlignment
                                                                          .start,
                                                                  mainAxisSize:
                                                                      MainAxisSize
                                                                          .min,
                                                                  children: [
                                                                    ChatStatusIndicator(
                                                                      label: 'Preparando áudio…',
                                                                    ),
                                                                    SizedBox(
                                                                      height: 7,
                                                                    ),
                                                                    _TypingDots(),
                                                                  ],
                                                                )
                                                              else if (!isUser &&
                                                                  msg.id ==
                                                                      _voiceReplyDisplayMessageId)
                                                                ValueListenableBuilder<
                                                                  String
                                                                >(
                                                                  valueListenable:
                                                                      _voiceReplyDisplayedText,
                                                                  builder: (context, content, _) => Column(
                                                                    crossAxisAlignment:
                                                                        CrossAxisAlignment
                                                                            .start,
                                                                    mainAxisSize:
                                                                        MainAxisSize
                                                                            .min,
                                                                    children: [
                                                                      if (content
                                                                          .trim()
                                                                          .isNotEmpty)
                                                                        RepaintBoundary(
                                                                          child: MessageContentView(
                                                                            streaming:
                                                                                true,
                                                                            content: _citationMarkdown(
                                                                              msg.id,
                                                                              content,
                                                                            ),
                                                                            isUser:
                                                                                false,
                                                                            onTapLink:
                                                                                _openLink,
                                                                          ),
                                                                        ),
                                                                      const SizedBox(
                                                                        height:
                                                                            7,
                                                                      ),
                                                                      // A animação permanece até o último
                                                                      // trecho do áudio terminar de tocar.
                                                                      const RepaintBoundary(
                                                                        child:
                                                                            _TypingDots(),
                                                                      ),
                                                                    ],
                                                                  ),
                                                                )
                                                              else
                                                                MemoizedMessageContentView(
                                                                  standaloneSelection:
                                                                      false,
                                                                  referenceCode:
                                                                      !isUser &&
                                                                          widget.oficinaKind ==
                                                                              OficinaKind.programar
                                                                      ? widget
                                                                            .codeComparisonBase
                                                                      : null,
                                                                  referenceLanguage:
                                                                      widget
                                                                          .codeComparisonLanguage,
                                                                  content:
                                                                      _citationMarkdown(
                                                                        msg.id,
                                                                        msg.content,
                                                                      ),
                                                                  isUser:
                                                                      isUser,
                                                                  onTapLink:
                                                                      _openLink,
                                                                  additionalImages:
                                                                      _messageImageAttachments(
                                                                        msg,
                                                                      ),
                                                                ),
                                                              if (!isUser &&
                                                                  widget.oficinaKind ==
                                                                      OficinaKind
                                                                          .imagem &&
                                                                  (msg.content
                                                                          .contains(
                                                                            '[gama_image_file]',
                                                                          ) ||
                                                                      msg.content
                                                                          .contains(
                                                                            '[gama_image]',
                                                                          ))) ...[
                                                                for (final imagePath
                                                                    in extractGamaImages(
                                                                      msg.content,
                                                                    ).$2.map(
                                                                      (
                                                                        image,
                                                                      ) => image
                                                                          .filePath,
                                                                    )) ...[
                                                                  if (imagePath !=
                                                                          null &&
                                                                      _beforeImageFor(
                                                                            msg,
                                                                            imagePath,
                                                                          ) !=
                                                                          null &&
                                                                      _beforeImageFor(
                                                                            msg,
                                                                            imagePath,
                                                                          ) !=
                                                                          imagePath)
                                                                    _BeforeAfterImageSlider(
                                                                      beforePath:
                                                                          _beforeImageFor(
                                                                            msg,
                                                                            imagePath,
                                                                          )!,
                                                                      afterPath:
                                                                          imagePath,
                                                                    ),
                                                                  _ImageCreationActions(
                                                                    enabled:
                                                                        !_isLoading &&
                                                                        !_submittingMessage,
                                                                    canRegenerate:
                                                                        index ==
                                                                        _messages.length -
                                                                            1,
                                                                    onVary: () =>
                                                                        _varyGeneratedImage(
                                                                          imagePath,
                                                                          'Crie uma variação da imagem anterior com esta direção: ${_precedingUserPrompt(index)}',
                                                                        ),
                                                                    onImprove: () =>
                                                                        _varyGeneratedImage(
                                                                          imagePath,
                                                                          'Melhore a qualidade desta imagem, preservando rostos, texto, composição e cores.',
                                                                        ),
                                                                    onEdit: () =>
                                                                        _editGeneratedImage(
                                                                          imagePath,
                                                                        ),
                                                                    onRegenerate: () =>
                                                                        _regenerateResponse(
                                                                          index,
                                                                        ),
                                                                    onViewPrompt: () => showDialog<void>(
                                                                      context:
                                                                          context,
                                                                      builder: (ctx) => AlertDialog(
                                                                        title:
                                                                            const Text(
                                                                              'Prompt da imagem',
                                                                            ),
                                                                        content: SingleChildScrollView(
                                                                          child: SelectableText(
                                                                            _imagePrompt(
                                                                              msg,
                                                                              imagePath,
                                                                              index,
                                                                            ),
                                                                          ),
                                                                        ),
                                                                        actions: [
                                                                          TextButton.icon(
                                                                            onPressed: () => Clipboard.setData(
                                                                              ClipboardData(
                                                                                text: _imagePrompt(msg, imagePath, index),
                                                                              ),
                                                                            ),
                                                                            icon: const Icon(
                                                                              Icons.copy_rounded,
                                                                              size: 16,
                                                                            ),
                                                                            label: const Text(
                                                                              'Copiar',
                                                                            ),
                                                                          ),
                                                                          TextButton(
                                                                            onPressed: () => Navigator.pop(
                                                                              ctx,
                                                                            ),
                                                                            child: const Text(
                                                                              'Fechar',
                                                                            ),
                                                                          ),
                                                                        ],
                                                                      ),
                                                                    ),
                                                                  ),
                                                                ],
                                                              ],
                                                              if (!isUser &&
                                                                  (msg.content
                                                                          .contains(
                                                                            'diff --git',
                                                                          ) ||
                                                                      RegExp(
                                                                        r'^@@ .* @@',
                                                                        multiLine:
                                                                            true,
                                                                      ).hasMatch(
                                                                        msg.content,
                                                                      )))
                                                                _UnifiedDiffCard(
                                                                  content: msg
                                                                      .content,
                                                                ),
                                                              if (!isUser &&
                                                                  (_artifactsByMessageId[msg
                                                                              .id]
                                                                          ?.isNotEmpty ??
                                                                      false)) ...[
                                                                const SizedBox(
                                                                  height: 12,
                                                                ),
                                                                ArtifactStatusList(
                                                                  artifacts:
                                                                      _artifactsByMessageId[msg
                                                                          .id]!,
                                                                  videoPaths:
                                                                      _videoPathsByArtifactId,
                                                                  onPlayVideo:
                                                                      _cacheVideoArtifact,
                                                                  onPreview: (file) => _openCodePanel(
                                                                    msg,
                                                                    index,
                                                                    archiveId:
                                                                        file['archive_id']
                                                                            ?.toString(),
                                                                    initialFile:
                                                                        file['name']
                                                                            ?.toString(),
                                                                  ),
                                                                  onDownload: (artifact) {
                                                                    final id =
                                                                        artifact['artifact_id']
                                                                            ?.toString() ??
                                                                        '';
                                                                    final filename =
                                                                        artifact['filename']
                                                                            ?.toString() ??
                                                                        'gamma_arquivo.zip';
                                                                    if (id
                                                                        .isNotEmpty) {
                                                                      _downloadGeneratedArtifact(
                                                                        id,
                                                                        filename,
                                                                        expectedSha256:
                                                                            artifact['sha256']?.toString(),
                                                                        expectedSize:
                                                                            int.tryParse(
                                                                              artifact['size']?.toString() ?? '',
                                                                            ),
                                                                        openAfterDownload:
                                                                            artifact['kind'] != 'video',
                                                                      );
                                                                    }
                                                                  },
                                                                ),
                                                              ],
                                                              if (!isUser &&
                                                                  ((_activityByMessageId[msg.id]
                                                                              ?.isNotEmpty ??
                                                                          false) ||
                                                                      (_sourcesByMessageId[msg.id]
                                                                              ?.isNotEmpty ??
                                                                          false) ||
                                                                      (_isLoading &&
                                                                          isLastAssistant &&
                                                                          const <String>[
                                                                            'searching',
                                                                            'project_analyzing',
                                                                            'image_analyzing',
                                                                            'generating_image',
                                                                            'video_analyzing',
                                                                            'video_generating',
                                                                            'video_downloading',
                                                                          ].contains(
                                                                            _streamPhase,
                                                                          ))))
                                                                ValueListenableBuilder<
                                                                  Duration
                                                                >(
                                                                  valueListenable:
                                                                      _generationClock,
                                                                  builder: (context, _, _) => _ActivityTimeline(
                                                                    key: ValueKey(
                                                                      'activity-${msg.id}',
                                                                    ),
                                                                    steps:
                                                                        _activityByMessageId[msg
                                                                            .id] ??
                                                                        const [],
                                                                    sources:
                                                                        _sourcesByMessageId[msg
                                                                            .id] ??
                                                                        const [],
                                                                    isRunning:
                                                                        _isLoading &&
                                                                        isLastAssistant,
                                                                    activeStep:
                                                                        _isLoading &&
                                                                            isLastAssistant
                                                                        ? _chatStatusLabel
                                                                        : null,
                                                                  ),
                                                                ),
                                                              if (!isUser &&
                                                                  !_isLoading &&
                                                                  _truncatedMessageIds
                                                                      .contains(
                                                                        msg.id,
                                                                      ))
                                                                Align(
                                                                  alignment:
                                                                      Alignment
                                                                          .centerLeft,
                                                                  child: TextButton.icon(
                                                                    onPressed:
                                                                        _continueResponse,
                                                                    icon: const Icon(
                                                                      Icons
                                                                          .more_horiz_rounded,
                                                                      size: 18,
                                                                    ),
                                                                    label:
                                                                        const Text(
                                                                          'Continuar',
                                                                        ),
                                                                  ),
                                                                ),
                                                              if (!isUser &&
                                                                  !_isLoading &&
                                                                  msg
                                                                          .variants
                                                                          .length >
                                                                      1)
                                                                Padding(
                                                                  padding:
                                                                      const EdgeInsets.only(
                                                                        top: 8,
                                                                      ),
                                                                  child: Row(
                                                                    mainAxisSize:
                                                                        MainAxisSize
                                                                            .min,
                                                                    children: [
                                                                      IconButton(
                                                                        tooltip: 'Versão anterior',
                                                                        constraints: const BoxConstraints.tightFor(
                                                                          width:
                                                                              48,
                                                                          height:
                                                                              48,
                                                                        ),
                                                                        padding:
                                                                            EdgeInsets.zero,
                                                                        onPressed:
                                                                            msg.selectedVariantIndex >
                                                                                0
                                                                            ? () => _selectResponseVariant(
                                                                                msg,
                                                                                msg.selectedVariantIndex - 1,
                                                                              )
                                                                            : null,
                                                                        icon: const Icon(
                                                                          Icons
                                                                              .chevron_left_rounded,
                                                                          size:
                                                                              20,
                                                                        ),
                                                                      ),
                                                                      Text(
                                                                        '${msg.selectedVariantIndex + 1}/${msg.variants.length}',
                                                                        style: TextStyle(
                                                                          color: context
                                                                              .gama
                                                                              .textMuted,
                                                                          fontSize:
                                                                              12,
                                                                        ),
                                                                      ),
                                                                      IconButton(
                                                                        tooltip: 'Próxima versão',
                                                                        constraints: const BoxConstraints.tightFor(
                                                                          width:
                                                                              48,
                                                                          height:
                                                                              48,
                                                                        ),
                                                                        padding:
                                                                            EdgeInsets.zero,
                                                                        onPressed:
                                                                            msg.selectedVariantIndex <
                                                                                msg.variants.length - 1
                                                                            ? () => _selectResponseVariant(
                                                                                msg,
                                                                                msg.selectedVariantIndex + 1,
                                                                              )
                                                                            : null,
                                                                        icon: const Icon(
                                                                          Icons
                                                                              .chevron_right_rounded,
                                                                          size:
                                                                              20,
                                                                        ),
                                                                      ),
                                                                    ],
                                                                  ),
                                                                ),
                                                            ],
                                                          ),
                                                        ),
                                                        if ((isSelected ||
                                                                index ==
                                                                    lastAssistantIndex) &&
                                                            msg.content
                                                                .trim()
                                                                .isNotEmpty)
                                                          _messageActions(
                                                            msg,
                                                            index,
                                                            selected:
                                                                isSelected,
                                                          ),
                                                        if (!isUser &&
                                                            !(_isLoading &&
                                                                isLastAssistant))
                                                          _codeActions(
                                                            msg,
                                                            index,
                                                            showQuickActions:
                                                                index ==
                                                                    lastAssistantIndex &&
                                                                !_isLoading &&
                                                                _failedAssistantMessageId !=
                                                                    msg.id,
                                                          ),
                                                        if (!isUser)
                                                          const SizedBox(
                                                            height: 12,
                                                          ),
                                                      ],
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                        builder: (context, value, child) =>
                                            Opacity(
                                              opacity: value,
                                              child: Transform.translate(
                                                offset: Offset(
                                                  0,
                                                  (1 - value) * 8,
                                                ),
                                                child: child,
                                              ),
                                            ),
                                      );
                                      if (!startsDay) return bubble;
                                      return Column(
                                        key: ValueKey('message-day-${msg.id}'),
                                        children: [
                                          _messageDate(msg.timestamp, today),
                                          bubble,
                                        ],
                                      );
                                    },
                                  ),
                                ),
                        ),
                      ),
                      if (_showScrollToBottom || (_isLoading && !_followStream))
                        Positioned(
                          right: 16,
                          bottom: bottomInset,
                          child: AnimatedOpacity(
                            opacity: 1,
                            duration: MediaQuery.of(context).disableAnimations
                                ? Duration.zero
                                : const Duration(milliseconds: 150),
                            child: FloatingActionButton.small(
                              heroTag: 'gama_scroll_to_bottom',
                              tooltip: 'Ir para o fim da conversa',
                              backgroundColor: context.gama.surfaceElevated,
                              foregroundColor: context.gama.accentBright,
                              onPressed: () {
                                _followStream = true;
                                _scrollToBottom(force: true);
                              },
                              child: const Icon(
                                Icons.keyboard_arrow_down_rounded,
                                size: 26,
                              ),
                            ),
                          ),
                        ),
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child:
                            NotificationListener<SizeChangedLayoutNotification>(
                              onNotification: (_) {
                                _measureComposer();
                                return false;
                              },
                              child: SizeChangedLayoutNotifier(
                                key: _composerLayoutKey,
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (_attachments.isNotEmpty)
                                      _buildAttachmentTray(context),
                                    _buildComposerOverlay(context),
                                  ],
                                ),
                              ),
                            ),
                      ),
                    ],
                  ),
                ),

                // Anexos pendentes
                if (_processingAttachment)
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: context.gama.accentSoft,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: context.gama.accent.withValues(alpha: 0.35),
                      ),
                    ),
                    child: Row(
                      children: [
                        const GamaSkeleton(width: 18, height: 18, radius: 9),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            _processingLabel ?? 'Processando anexo…',
                            style: TextStyle(
                              color: context.gama.textPrimary,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
            const Positioned(
              left: 0,
              right: 0,
              top: 0,
              child: IgnorePointer(child: GamaTopShade()),
            ),
            if (cyberpunk)
              Positioned(
                left: 12,
                right: 12,
                top: topInset - GamaCyberpunkHeaderRule.height,
                child: const GamaCyberpunkHeaderRule(),
              ),
            Positioned(
              left: 0,
              right: 0,
              top: 0,
              child: SafeArea(
                bottom: false,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: _headerVerticalPadding,
                  ),
                  child: SizedBox(
                    height: _headerControlHeight,
                    child: LayoutBuilder(
                      builder: (context, headerConstraints) {
                        final compactHeader = headerConstraints.maxWidth < 410;
                        return Row(
                          children: [
                            // O acesso ao histórico permanece visível, como no layout original.
                            // O Builder garante que o botão encontre o Scaffold que contém o drawer.
                            if (widget.oficinaKind != null)
                              GamaFloatingControl(
                                child: IconButton(
                                  tooltip: 'Voltar à Oficina',
                                  icon: const Icon(Icons.arrow_back_rounded),
                                  onPressed: () {
                                    if (Navigator.of(context).canPop()) {
                                      Navigator.of(context).pop();
                                    } else {
                                      Navigator.of(context).push(
                                        GamaPageRoute<void>(
                                          builder: (_) => const OficinaScreen(),
                                        ),
                                      );
                                    }
                                  },
                                ),
                              )
                            else if (!isWideDesktop)
                              GamaFloatingControl(
                                child: Builder(
                                  builder: (drawerContext) => IconButton(
                                    tooltip: 'Abrir conversas',
                                    icon: const Icon(
                                      Icons.menu_rounded,
                                      size: 21,
                                    ),
                                    onPressed: () =>
                                        Scaffold.of(drawerContext).openDrawer(),
                                  ),
                                ),
                              ),
                            if (!isWideDesktop) const SizedBox(width: 7),
                            // Título breve da conversa: atualiza quando a IA
                            // renomeia o histórico, sem uma AppBar pesada.
                            Expanded(
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                ),
                                child: _buildConversationHeading(context),
                              ),
                            ),
                            if (widget.oficinaKind == null)
                              _buildModeFloatingControl(
                                context,
                                compact: compactHeader,
                              ),
                            const SizedBox(width: 7),
                            GamaFloatingControl(
                              child: PopupMenuButton<String>(
                                tooltip: 'Mais opções',
                                icon: const Icon(
                                  Icons.more_vert_rounded,
                                  size: 24,
                                ),
                                onSelected: (action) async {
                                  switch (action) {
                                    case 'history':
                                      Scaffold.of(context).openDrawer();
                                      break;
                                    case 'voice':
                                      await _openVoiceMode();
                                      break;
                                    case 'stop':
                                      _stopGeneration();
                                      break;
                                    case 'settings':
                                      Navigator.push(
                                        context,
                                        GamaPageRoute(
                                          builder: (_) =>
                                              const SettingsScreen(),
                                        ),
                                      );
                                      break;
                                    case 'clear':
                                      _clearCurrentConversation();
                                      break;
                                    case 'export':
                                      await _exportConversation();
                                      break;
                                    case 'share_chat':
                                      await _shareConversation(context);
                                      break;
                                  }
                                },
                                itemBuilder: (context) => [
                                  if (!isWideDesktop)
                                    const PopupMenuItem(
                                      value: 'history',
                                      child: ListTile(
                                        dense: true,
                                        leading: Icon(Icons.menu_rounded),
                                        title: Text('Conversas e histórico'),
                                        contentPadding: EdgeInsets.zero,
                                      ),
                                    ),
                                  if (widget.oficinaKind == null)
                                    PopupMenuItem(
                                      value: 'voice',
                                      child: ListTile(
                                        dense: true,
                                        leading: Icon(
                                          _voiceConversationMode
                                              ? Icons.headset_mic_rounded
                                              : Icons.headset_rounded,
                                        ),
                                        title: Text(
                                          _voiceConversationMode
                                              ? 'Interromper conversa por voz'
                                              : 'Iniciar conversa por voz',
                                        ),
                                        contentPadding: EdgeInsets.zero,
                                      ),
                                    ),
                                  if (_isLoading || _isSpeaking)
                                    const PopupMenuItem(
                                      value: 'stop',
                                      child: ListTile(
                                        dense: true,
                                        leading: Icon(Icons.stop_rounded),
                                        title: Text('Parar geração/áudio'),
                                        contentPadding: EdgeInsets.zero,
                                      ),
                                    ),
                                  const PopupMenuItem(
                                    value: 'export',
                                    child: ListTile(
                                      dense: true,
                                      leading: Icon(Icons.download_outlined),
                                      title: Text('Exportar conversa'),
                                      contentPadding: EdgeInsets.zero,
                                    ),
                                  ),
                                  const PopupMenuItem(
                                    value: 'share_chat',
                                    child: ListTile(
                                      dense: true,
                                      leading: Icon(Icons.share_outlined),
                                      title: Text('Compartilhar conversa'),
                                      contentPadding: EdgeInsets.zero,
                                    ),
                                  ),
                                  const PopupMenuItem(
                                    value: 'settings',
                                    child: ListTile(
                                      dense: true,
                                      leading: Icon(Icons.settings_outlined),
                                      title: Text('Configurações'),
                                      contentPadding: EdgeInsets.zero,
                                    ),
                                  ),
                                  const PopupMenuDivider(),
                                  const PopupMenuItem(
                                    value: 'clear',
                                    child: ListTile(
                                      dense: true,
                                      leading: Icon(
                                        Icons.delete_outline_rounded,
                                      ),
                                      title: Text('Limpar conversa'),
                                      contentPadding: EdgeInsets.zero,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
    final chat = GamaCyberpunkBackdrop(child: chatContent);
    if (!_isWindows) return chat;
    return Focus(
      autofocus: true,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final panel = _windowsCodePanel;
          final sideBySide = constraints.maxWidth >= 700;
          return Stack(
            children: [
              Row(
                children: [
                  Expanded(child: chat),
                  if (panel != null && sideBySide) ...[
                    VerticalDivider(width: 1, color: context.gama.divider),
                    SizedBox(
                      width: (constraints.maxWidth * .46).clamp(340.0, 600.0),
                      child: panel,
                    ),
                  ],
                ],
              ),
              if (panel != null && !sideBySide) ...[
                Positioned.fill(
                  child: GestureDetector(
                    onTap: () => setState(() => _windowsCodePanel = null),
                    child: const ColoredBox(color: Colors.black26),
                  ),
                ),
                Positioned(
                  top: 0,
                  bottom: 0,
                  right: 0,
                  width: constraints.maxWidth * .92,
                  child: panel,
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _VideoGenerationProgress extends StatelessWidget {
  final String phase;
  const _VideoGenerationProgress({required this.phase});

  @override
  Widget build(BuildContext context) {
    final current = phase == 'video_downloading'
        ? 2
        : phase == 'video_generating'
        ? 1
        : 0;
    const labels = ['Na fila', 'Gerando', 'Salvando'];
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          for (var i = 0; i < labels.length; i++) ...[
            Icon(
              i < current
                  ? Icons.check_circle
                  : i == current
                  ? Icons.circle
                  : Icons.circle_outlined,
              size: 12,
              color: i <= current
                  ? context.gama.accentCool
                  : context.gama.textHint,
            ),
            const SizedBox(width: 4),
            Text(
              labels[i],
              style: TextStyle(
                color: i == current
                    ? context.gama.textSecondary
                    : context.gama.textMuted,
                fontSize: 12,
              ),
            ),
            if (i < labels.length - 1)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 5),
                child: Container(
                  width: 14,
                  height: 1,
                  color: context.gama.border,
                ),
              ),
          ],
        ],
      ),
    );
  }
}

class _UnifiedDiffCard extends StatelessWidget {
  final String content;
  const _UnifiedDiffCard({required this.content});

  @override
  Widget build(BuildContext context) {
    final lines = content
        .split('\n')
        .where(
          (line) =>
              line.startsWith('diff --git ') ||
              line.startsWith('@@ ') ||
              line.startsWith('+') ||
              line.startsWith('-') ||
              line.startsWith(' '),
        )
        .toList();
    if (lines.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(top: 10),
      decoration: BoxDecoration(
        color: context.gama.surfaceCard,
        border: Border.all(color: context.gama.borderSoft),
        borderRadius: BorderRadius.circular(12),
      ),
      child: ExpansionTile(
        leading: Icon(Icons.difference_outlined, color: context.gama.accent),
        title: const Text('Visualização de alterações'),
        children: [
          Container(
            constraints: const BoxConstraints(maxHeight: 360),
            width: double.infinity,
            color: context.gama.surface,
            child: UnifiedCodeDiffView(
              content: lines.join('\n'),
              shrinkWrap: true,
            ),
          ),
        ],
      ),
    );
  }
}

class _ActivityTimeline extends StatelessWidget {
  final List<String> steps;
  final List<Map<String, dynamic>> sources;
  final bool isRunning;
  final String? activeStep;

  const _ActivityTimeline({
    super.key,
    required this.steps,
    required this.sources,
    required this.isRunning,
    this.activeStep,
  });

  @override
  Widget build(BuildContext context) {
    final title = isRunning ? 'Atividade em andamento' : 'Etapas da resposta';
    final tile = Material(
      color: context.gama.surfaceCard,
      shape: RoundedRectangleBorder(
        side: BorderSide(color: context.gama.borderSoft),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          initiallyExpanded: false,
          dense: true,
          tilePadding: const EdgeInsets.symmetric(horizontal: 10),
          childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
          leading: Icon(
            isRunning ? Icons.pending_outlined : Icons.task_alt_outlined,
            size: 18,
            color: context.gama.accent,
          ),
          title: Text(
            title,
            style: TextStyle(
              color: context.gama.textSecondary,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
          children: [
            if (isRunning && activeStep != null && activeStep!.isNotEmpty)
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: Row(
                    children: [
                      Icon(
                        Icons.bolt_rounded,
                        size: 15,
                        color: context.gama.accent,
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          activeStep!,
                          style: TextStyle(
                            color: context.gama.textSecondary,
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            for (final step in steps)
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Text(
                    '•  $step',
                    style: TextStyle(
                      color: context.gama.textMuted,
                      fontSize: 12,
                    ),
                  ),
                ),
              ),
            for (var index = 0; index < sources.length; index++)
              Builder(
                builder: (context) {
                  final source = sources[index];
                  final title =
                      (source['title'] ?? source['url'] ?? 'Fonte ${index + 1}')
                          .toString();
                  final url = (source['url'] ?? source['link'] ?? '')
                      .toString();
                  return Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: url.isEmpty
                          ? null
                          : () => launchUrl(
                              Uri.parse(url),
                              mode: LaunchMode.externalApplication,
                            ),
                      icon: const Icon(Icons.open_in_new_rounded, size: 14),
                      label: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
    return Padding(padding: const EdgeInsets.only(top: 8), child: tile);
  }
}

class _ImageCreationActions extends StatelessWidget {
  final bool enabled;
  final bool canRegenerate;
  final VoidCallback onImprove;
  final VoidCallback onVary;
  final VoidCallback onEdit;
  final VoidCallback onRegenerate;
  final VoidCallback onViewPrompt;

  const _ImageCreationActions({
    required this.enabled,
    required this.canRegenerate,
    required this.onImprove,
    required this.onVary,
    required this.onEdit,
    required this.onRegenerate,
    required this.onViewPrompt,
  });

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 4,
    runSpacing: 2,
    children: [
      TextButton.icon(
        onPressed: enabled ? onVary : null,
        icon: const Icon(Icons.auto_awesome, size: 16),
        label: const Text('Variar'),
      ),
      TextButton.icon(
        onPressed: enabled ? onEdit : null,
        icon: const Icon(Icons.tune_rounded, size: 16),
        label: const Text('Editar'),
      ),
      TextButton.icon(
        onPressed: enabled ? onImprove : null,
        icon: const Icon(Icons.auto_fix_high_rounded, size: 16),
        label: const Text('Melhorar'),
      ),
      TextButton.icon(
        onPressed: enabled && canRegenerate ? onRegenerate : null,
        icon: const Icon(Icons.refresh_rounded, size: 16),
        label: const Text('Regenerar'),
      ),
      TextButton.icon(
        onPressed: onViewPrompt,
        icon: const Icon(Icons.subject_rounded, size: 16),
        label: const Text('Ver prompt'),
      ),
    ],
  );
}

class _BeforeAfterImageSlider extends StatefulWidget {
  final String beforePath;
  final String afterPath;
  const _BeforeAfterImageSlider({
    required this.beforePath,
    required this.afterPath,
  });

  @override
  State<_BeforeAfterImageSlider> createState() =>
      _BeforeAfterImageSliderState();
}

class _BeforeAfterImageSliderState extends State<_BeforeAfterImageSlider> {
  double _position = 0.5;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        'Antes · Depois',
        style: TextStyle(
          color: context.gama.textSecondary,
          fontSize: 12,
          fontWeight: FontWeight.w600,
        ),
      ),
      const SizedBox(height: 6),
      ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: AspectRatio(
          aspectRatio: 4 / 3,
          child: LayoutBuilder(
            builder: (context, bounds) => Stack(
              fit: StackFit.expand,
              children: [
                Image.file(
                  File(widget.beforePath),
                  fit: BoxFit.contain,
                  cacheWidth:
                      (bounds.maxWidth * MediaQuery.devicePixelRatioOf(context))
                          .round(),
                ),
                ClipRect(
                  clipper: _ImageComparisonClipper(_position),
                  child: Image.file(
                    File(widget.afterPath),
                    fit: BoxFit.contain,
                    cacheWidth:
                        (bounds.maxWidth *
                                MediaQuery.devicePixelRatioOf(context))
                            .round(),
                  ),
                ),
                const Positioned(
                  left: 8,
                  top: 8,
                  child: _ComparisonLabel('Depois'),
                ),
                const Positioned(
                  right: 8,
                  top: 8,
                  child: _ComparisonLabel('Antes'),
                ),
                Positioned(
                  left: bounds.maxWidth * _position - 1,
                  top: 0,
                  bottom: 0,
                  child: Container(width: 2, color: Colors.white),
                ),
              ],
            ),
          ),
        ),
      ),
      Slider(
        value: _position,
        onChanged: (value) => setState(() => _position = value),
      ),
    ],
  );
}

class _ImageComparisonClipper extends CustomClipper<Rect> {
  final double position;
  const _ImageComparisonClipper(this.position);
  @override
  Rect getClip(Size size) =>
      Rect.fromLTWH(0, 0, size.width * position, size.height);
  @override
  bool shouldReclip(_ImageComparisonClipper oldClipper) =>
      oldClipper.position != position;
}

class _ComparisonLabel extends StatelessWidget {
  final String label;
  const _ComparisonLabel(this.label);
  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: const Color(0xB3000000),
      borderRadius: BorderRadius.circular(6),
    ),
    child: Padding(
      padding: const EdgeInsets.all(6),
      child: Text(label, style: const TextStyle(color: Colors.white)),
    ),
  );
}

class _ImageGenerationPlaceholder extends StatelessWidget {
  final String aspectRatio;
  final ValueListenable<Duration> clock;
  final VoidCallback onCancel;
  const _ImageGenerationPlaceholder({
    required this.aspectRatio,
    required this.clock,
    required this.onCancel,
  });

  @override
  Widget build(BuildContext context) {
    final parts = aspectRatio.split(':');
    final ratio = parts.length == 2
        ? (double.tryParse(parts[0]) ?? 1) / (double.tryParse(parts[1]) ?? 1)
        : 1.0;
    final reducedMotion = MediaQuery.of(context).disableAnimations;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 300),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          AspectRatio(
            aspectRatio: ratio,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: context.gama.surfaceElevated,
                borderRadius: BorderRadius.circular(15),
                border: Border.all(color: context.gama.borderSoft),
              ),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.auto_awesome_rounded,
                      color: context.gama.accent,
                      size: 32,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Criando sua imagem…',
                      style: TextStyle(color: context.gama.textPrimary),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      aspectRatio,
                      style: TextStyle(color: context.gama.textMuted),
                    ),
                    const SizedBox(height: 12),
                    if (!reducedMotion)
                      const SizedBox(
                        width: 90,
                        child: LinearProgressIndicator(minHeight: 3),
                      ),
                  ],
                ),
              ),
            ),
          ),
          ValueListenableBuilder<Duration>(
            valueListenable: clock,
            builder: (context, elapsed, _) => Text(
              'Tempo: ${elapsed.inMinutes}:${(elapsed.inSeconds % 60).toString().padLeft(2, '0')}',
              style: TextStyle(color: context.gama.textMuted),
            ),
          ),
          TextButton.icon(
            onPressed: onCancel,
            icon: const Icon(Icons.close_rounded, size: 16),
            label: const Text('Cancelar'),
          ),
        ],
      ),
    );
  }
}

class _StreamingCursor extends StatefulWidget {
  const _StreamingCursor();

  @override
  State<_StreamingCursor> createState() => _StreamingCursorState();
}

class _StreamingCursorState extends State<_StreamingCursor>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 560),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.of(context).disableAnimations) {
      _controller.stop();
      _controller.value = 1;
    } else if (!_controller.isAnimating) {
      _controller.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: Tween<double>(begin: 0.2, end: 1).animate(_controller),
    child: Text(
      '▍',
      style: TextStyle(color: context.gama.accentBright, fontSize: 17),
    ),
  );
}

class _TypingDots extends StatefulWidget {
  const _TypingDots();

  @override
  State<_TypingDots> createState() => _TypingDotsState();
}

class _TypingDotsState extends State<_TypingDots>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c;

  @override
  void initState() {
    super.initState();
    _c = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.of(context).disableAnimations) {
      _c.stop();
      _c.value = 0.5;
    } else if (!_c.isAnimating) {
      _c.repeat();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: '$kAppName está falando e exibindo a resposta',
      liveRegion: false,
      child: RepaintBoundary(
        child: AnimatedBuilder(
          animation: _c,
          builder: (_, _) => Row(
            mainAxisSize: MainAxisSize.min,
            children: List.generate(3, (i) {
              final t = (_c.value + i * 0.2) % 1.0;
              final opacity =
                  0.3 + 0.7 * (1 - (t - 0.5).abs() * 2).clamp(0.0, 1.0);
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: Opacity(
                  opacity: opacity,
                  child: Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: context.gama.accent.withValues(alpha: 0.85),
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              );
            }),
          ),
        ),
      ),
    );
  }
}
