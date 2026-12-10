import 'dart:convert';

import 'package:hive/hive.dart';

import '../utils/error_logger.dart';

part 'message.g.dart';

@HiveType(typeId: 0)
class Message extends HiveObject {
  @HiveField(0)
  final String id;

  @HiveField(1)
  final String role;

  @HiveField(2)
  String content;

  @HiveField(3)
  final DateTime timestamp;

  @HiveField(4)
  final String conversationId;

  /// JSON pequeno com prompt original + caminho/referência dos anexos.
  /// O conteúdo binário de imagens não é duplicado no histórico.
  @HiveField(5)
  String attachmentMetadataJson;

  /// Todas as versões da mensagem; content é a versão selecionada.
  @HiveField(6)
  List<String> variants;

  @HiveField(7)
  int selectedVariantIndex;

  /// Estado de apresentação que precisa sobreviver ao fechamento do app.
  @HiveField(8)
  bool isTruncated;

  @HiveField(9)
  String sourcesJson;

  /// Metadados de arquivos produzidos pelo servidor (ZIP, PDF e vídeo).
  /// Apenas identificadores/nomes; binários continuam na biblioteca/API.
  @HiveField(10)
  String artifactsJson;

  List<Map<String, dynamic>> _variantMetadata = [];
  int? _previousVariantIndex;

  Map<String, dynamic> get _selectedMetadata => {
    if (sourcesJson.isNotEmpty) 'sourcesJson': sourcesJson,
    if (artifactsJson.isNotEmpty) 'artifactsJson': artifactsJson,
    if (isTruncated) 'isTruncated': true,
  };

  // Os campos da versão selecionada também são usados pelo stream e por apps antigos.
  @HiveField(11)
  List<Map<String, dynamic>> get variantMetadata => isAssistant
      ? List.generate(
          variants.length,
          (i) => i == selectedVariantIndex
              ? _selectedMetadata
              : i < _variantMetadata.length
              ? _variantMetadata[i]
              : <String, dynamic>{},
        )
      : [];

  set variantMetadata(List<dynamic>? values) {
    _variantMetadata = [
      for (final value in values ?? const [])
        <String, dynamic>{
          if (value is Map) ...{
            for (final key in const ['sourcesJson', 'artifactsJson'])
              if (value[key] is String && (value[key] as String).isNotEmpty)
                key: value[key],
            if (value['isTruncated'] == true) 'isTruncated': true,
          },
        },
    ];
  }

  void _restoreVariantMetadata() {
    final meta = selectedVariantIndex < _variantMetadata.length
        ? _variantMetadata[selectedVariantIndex]
        : const <String, dynamic>{};
    sourcesJson = meta['sourcesJson'] as String? ?? '';
    artifactsJson = meta['artifactsJson'] as String? ?? '';
    isTruncated = meta['isTruncated'] == true;
  }

  Message({
    required this.id,
    required this.role,
    required this.content,
    required this.conversationId,
    DateTime? timestamp,
    this.attachmentMetadataJson = '',
    List<String>? variants,
    this.selectedVariantIndex = 0,
    this.isTruncated = false,
    this.sourcesJson = '',
    this.artifactsJson = '',
    List<dynamic>? variantMetadata,
  }) : variants = List<String>.from(
         variants ?? (content.isNotEmpty ? <String>[content] : <String>[]),
       ),
       timestamp = timestamp ?? DateTime.now() {
    this.variantMetadata = variantMetadata;
    if (this.variants.isEmpty && content.isNotEmpty) {
      this.variants.add(content);
      selectedVariantIndex = 0;
    } else if (this.variants.isNotEmpty) {
      if (selectedVariantIndex < 0 ||
          selectedVariantIndex >= this.variants.length) {
        selectedVariantIndex = 0;
      }
      if (content.isNotEmpty) this.variants[selectedVariantIndex] = content;
    }
  }

  bool get isUser => role == 'user';
  bool get isAssistant => role == 'assistant';

  List<Map<String, dynamic>> get sources {
    if (sourcesJson.trim().isEmpty) return const [];
    try {
      final decoded = jsonDecode(sourcesJson);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList();
    } catch (error, stack) {
      logSwallowed(error, stack);
      return const [];
    }
  }

  set sources(List<Map<String, dynamic>> value) {
    sourcesJson = jsonEncode(value);
  }

  List<Map<String, dynamic>> get artifacts {
    if (artifactsJson.trim().isEmpty) return const [];
    try {
      final decoded = jsonDecode(artifactsJson);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList();
    } catch (error, stack) {
      logSwallowed(error, stack, context: 'ler metadados de artefatos');
      return const [];
    }
  }

  set artifacts(List<Map<String, dynamic>> value) {
    // Não persistir binários nem aceitar uma lista ilimitada de metadados.
    final limited = value
        .take(30)
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
    var encoded = jsonEncode(limited);
    if (encoded.length > 90000) {
      // As prévias de código podem conter milhares de linhas; o download
      // continua disponível por artifact_id mesmo sem essas prévias.
      for (final artifact in limited) {
        artifact.remove('generated_files');
        artifact.remove('data');
        artifact.remove('preview');
      }
      encoded = jsonEncode(limited);
    }
    if (encoded.length > 90000) {
      final compact = limited
          .map(
            (item) => <String, dynamic>{
              for (final key in const [
                'artifact_id',
                'kind',
                'filename',
                'size',
                'sha256',
                'validation',
                'source_validation',
                'download_path',
                'duration_seconds',
                'resolution',
              ])
                if (item.containsKey(key)) key: item[key],
            },
          )
          .toList();
      encoded = jsonEncode(compact);
    }
    artifactsJson = encoded.length <= 90000 ? encoded : '[]';
  }

  int get variantCount => variants.length;

  /// Registra o conteúdo atual e inicia uma nova versão sem apagar a anterior.
  void beginNewVariant({String initialContent = ''}) {
    ensureCurrentVariant();
    _variantMetadata = variantMetadata;
    _previousVariantIndex = variants.isEmpty ? null : selectedVariantIndex;
    variants.add(initialContent);
    selectedVariantIndex = variants.length - 1;
    content = initialContent;
    _restoreVariantMetadata();
  }

  /// Mantém a variante selecionada consistente antes de persistir no Hive.
  void ensureCurrentVariant() {
    if (variants.isEmpty) {
      if (content.isNotEmpty) {
        variants.add(content);
        selectedVariantIndex = 0;
      }
      return;
    }
    if (selectedVariantIndex < 0 || selectedVariantIndex >= variants.length) {
      selectedVariantIndex = variants.length - 1;
    }
    variants[selectedVariantIndex] = content;
  }

  void selectVariant(int index) {
    if (index < 0 || index >= variants.length) return;
    ensureCurrentVariant();
    _variantMetadata = variantMetadata;
    _previousVariantIndex = null;
    selectedVariantIndex = index;
    content = variants[index];
    _restoreVariantMetadata();
  }

  /// Descarta somente a variante que falhou, voltando à última resposta válida.
  void discardCurrentVariant() {
    _variantMetadata = variantMetadata;
    final previous = _previousVariantIndex;
    _previousVariantIndex = null;
    if (variants.isEmpty) {
      content = '';
      selectedVariantIndex = 0;
      _restoreVariantMetadata();
      return;
    }
    var index = selectedVariantIndex;
    if (index < 0 || index >= variants.length) index = variants.length - 1;
    variants.removeAt(index);
    if (index < _variantMetadata.length) _variantMetadata.removeAt(index);
    if (variants.isEmpty) {
      selectedVariantIndex = 0;
      content = '';
      _restoreVariantMetadata();
      return;
    }
    selectedVariantIndex = (previous ?? index).clamp(0, variants.length - 1).toInt();
    content = variants[selectedVariantIndex];
    _restoreVariantMetadata();
  }

  Map<String, dynamic> toJson() => {'role': role, 'content': content};
}
