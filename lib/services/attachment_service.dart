import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../core/constants.dart';
import 'attachment_policy.dart';
import 'settings_service.dart';
import 'identity_service.dart';
import 'auth_interceptor.dart';
import '../utils/error_logger.dart';
import '../utils/friendly_error.dart';

enum AttachmentKind { text, zip, pdf, document, image, video, audio, other }

class ProcessedAttachment {
  final String name;
  final String ext;
  final AttachmentKind kind;

  /// Texto para o corpo da mensagem (docs) ou rótulo curto (imagens).
  final String contentForModel;

  final String label;
  final int bytes;

  /// Imagem nativa: base64 puro (sem data:...). Null se não for imagem.
  final String? imageBase64;
  final String? mimeType;
  final String? sourcePath;
  String? libraryPath;

  ProcessedAttachment({
    required this.name,
    required this.ext,
    required this.kind,
    required this.contentForModel,
    required this.label,
    required this.bytes,
    this.imageBase64,
    this.mimeType,
    this.sourcePath,
  });

  bool get isNativeImage =>
      kind == AttachmentKind.image &&
      imageBase64 != null &&
      imageBase64!.isNotEmpty;
}

class AttachmentService {
  static const maxBytesPerFile = 50 * 1024 * 1024; // documentos/arquivos comuns
  static const maxZipBytes =
      200 * 1024 * 1024; // teto local, sujeito ao limite do servidor
  static const maxLocalZipFallbackBytes = 50 * 1024 * 1024;
  static const maxTextExtract = 200000;

  /// Limite para mandar imagem no chat (base64 ~ +33%)
  static const maxImageBytes = 8 * 1024 * 1024; // 8 MB

  static const textExts = {
    '.dart',
    '.py',
    '.js',
    '.ts',
    '.tsx',
    '.jsx',
    '.json',
    '.yaml',
    '.yml',
    '.md',
    '.txt',
    '.html',
    '.css',
    '.xml',
    '.kt',
    '.java',
    '.swift',
    '.go',
    '.rs',
    '.sql',
    '.sh',
    '.c',
    '.cpp',
    '.h',
    '.cs',
    '.rb',
    '.php',
    '.toml',
    '.ini',
    '.cfg',
    '.gradle',
    '.csv',
  };

  static const imageExts = {'.png', '.jpg', '.jpeg', '.gif', '.webp', '.bmp'};
  static const videoExts = {'.mp4', '.mov', '.m4v', '.webm', '.mkv'};
  static const maxVideoBytes = 50 * 1024 * 1024;

  static const audioExts = {'.mp3', '.wav', '.m4a', '.aac', '.ogg', '.flac'};

  static AttachmentKind kindFor(String ext) {
    final e = ext.toLowerCase();
    if (e == '.zip') return AttachmentKind.zip;
    if (e == '.pdf') return AttachmentKind.pdf;
    if (e == '.docx') return AttachmentKind.document;
    if (imageExts.contains(e)) return AttachmentKind.image;
    if (videoExts.contains(e)) return AttachmentKind.video;
    if (audioExts.contains(e)) return AttachmentKind.audio;
    if (textExts.contains(e)) return AttachmentKind.text;
    return AttachmentKind.other;
  }

  static String mimeFor(String ext) {
    switch (ext.toLowerCase()) {
      case '.png':
        return 'image/png';
      case '.gif':
        return 'image/gif';
      case '.webp':
        return 'image/webp';
      case '.bmp':
        return 'image/bmp';
      default:
        return 'image/jpeg';
    }
  }

  Future<ProcessedAttachment> processFile(String path) async {
    final name = p.basename(path);
    final ext = p.extension(path).toLowerCase();
    final file = File(path);
    if (!await file.exists()) {
      throw FileSystemException('Arquivo não encontrado', path);
    }
    final bytes = await file.length();
    final kind = kindFor(ext);
    if (bytes == 0) {
      throw FriendlyActionException(
        '$name está vazio. Escolha um arquivo com conteúdo.',
      );
    }
    final sizeLimit = switch (kind) {
      AttachmentKind.zip => maxZipBytes,
      AttachmentKind.video => maxVideoBytes,
      AttachmentKind.image => maxImageBytes,
      _ => maxBytesPerFile,
    };
    if (bytes > sizeLimit) {
      final limitMb = sizeLimit ~/ (1024 * 1024);
      if (kind == AttachmentKind.zip) {
        throw FriendlyActionException(
          '$name tem ${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB. '
          'O limite deste app é $limitMb MiB por ZIP. Remova .git, venv, '
          'node_modules, build e caches antes de compactar novamente.',
        );
      }
      throw FriendlyActionException(
        '$name é grande demais (máx. $limitMb MiB)',
      );
    }

    if (const {
      AttachmentKind.zip,
      AttachmentKind.pdf,
      AttachmentKind.document,
      AttachmentKind.image,
      AttachmentKind.video,
    }.contains(kind)) {
      await validateContainer(file, name, ext, bytes);
    }
    switch (kind) {
      case AttachmentKind.text:
        final decoded = StringBuffer();
        try {
          await for (final chunk in utf8.decoder.bind(file.openRead())) {
            decoded.write(chunk);
            if (decoded.length > maxTextExtract) break;
          }
        } on FormatException {
          throw FriendlyActionException(
            'Salve $name como texto UTF-8 e tente de novo.',
          );
        }
        final text = decoded.toString();
        if (text.trim().isEmpty || text.contains('\x00')) {
          throw FriendlyActionException(
            '$name não contém texto legível. Envie uma cópia em UTF-8.',
          );
        }
        return ProcessedAttachment(
          name: name,
          ext: ext,
          kind: kind,
          contentForModel: _clip(text),
          label: name,
          bytes: bytes,
          sourcePath: path,
        );

      case AttachmentKind.zip:
        // Project Analyzer: envia o caminho para MultipartFile sem carregar o
        // ZIP inteiro na RAM. Isso é especialmente importante para projetos grandes.
        try {
          final summary = await _uploadFile(path, name, ext, bytes);
          final id = _requireId(summary, 'project_id');
          final plan = summary['review_plan'];
          final preview = plan is Map
              ? 'Prévia de revisão profunda: ${plan['planned_files'] ?? 0} de '
                    '${plan['eligible_files'] ?? 0} arquivos elegíveis planejados; '
                    '${plan['omitted_files'] ?? 0} não selecionados. '
                    'São estimativas de cobertura, não arquivos efetivamente analisados.'
              : '';
          final body =
              '[project_id:$id]\n'
              'Projeto anexado: $name. Use o Code Analyzer com este project_id; '
              'não peça o ZIP de novo. $preview';
          return ProcessedAttachment(
            name: name,
            ext: ext,
            kind: kind,
            contentForModel: body,
            label: name,
            bytes: bytes,
            sourcePath: path,
          );
        } on DioException catch (error) {
          // Só tente a leitura local em falhas de transporte, nunca após uma recusa.
          if (error.response != null ||
              bytes > maxLocalZipFallbackBytes ||
              !const {
                DioExceptionType.connectionError,
                DioExceptionType.connectionTimeout,
                DioExceptionType.receiveTimeout,
                DioExceptionType.sendTimeout,
              }.contains(error.type)) {
            rethrow;
          }
          try {
            final data = await file.readAsBytes();
            return ProcessedAttachment(
              name: name,
              ext: ext,
              kind: kind,
              contentForModel: _extractZipText(data, name),
              label: '$name (extração local limitada)',
              bytes: bytes,
              sourcePath: path,
            );
          } catch (_) {
            throw FriendlyActionException(
              'Não consegui ler $name localmente. Confira o ZIP e tente novamente com conexão.',
            );
          }
        }
      case AttachmentKind.pdf:
      case AttachmentKind.document:
        final summary = await _uploadFile(path, name, ext, bytes);
        final typeLabel = ext == '.docx' ? 'DOCX' : 'PDF';
        final text =
            summary['legacy_text'] as String? ??
            '[project_id:${_requireId(summary, 'project_id')}]\n'
                'Documento anexado: $name ($typeLabel). Use o Code Analyzer com este project_id; '
                'não peça o arquivo de novo.';
        return ProcessedAttachment(
          name: name,
          ext: ext,
          kind: ext == '.docx' ? AttachmentKind.document : AttachmentKind.pdf,
          contentForModel: text,
          label: '$name (${ext == '.docx' ? 'DOCX' : 'PDF'})',
          bytes: bytes,
          sourcePath: path,
        );

      case AttachmentKind.image:
        // A imagem segue em base64 junto com o pedido de chat.
        final data = await file.readAsBytes();
        final b64 = base64Encode(data);
        final mime = mimeFor(ext);
        return ProcessedAttachment(
          name: name,
          ext: ext,
          kind: kind,
          contentForModel: '', // texto não substitui a imagem
          label: '$name (imagem)',
          bytes: bytes,
          imageBase64: b64,
          mimeType: mime,
          sourcePath: path,
        );

      case AttachmentKind.video:
        final uploaded = await _uploadFile(path, name, ext, bytes);
        final id = _requireId(uploaded, 'artifact_id');
        return ProcessedAttachment(
          name: name,
          ext: ext,
          kind: kind,
          contentForModel: '[video_artifact_id:$id]\nVídeo anexado: $name.',
          label: '$name (vídeo enviado)',
          bytes: bytes,
          sourcePath: path,
        );

      case AttachmentKind.audio:
        throw const FriendlyActionException(
          'A transcrição de áudio ainda não está disponível. Envie o texto ou use o ditado.',
        );
      case AttachmentKind.other:
        if (const {'.xls', '.xlsx', '.ods'}.contains(ext)) {
          throw const FriendlyActionException(
            'Exporte a aba desejada como CSV em UTF-8 antes de anexar.',
          );
        }
        throw FriendlyActionException(
          'Não consigo ler $name. Envie PDF, DOCX, ZIP, texto, imagem ou vídeo compatível.',
        );
    }
  }

  String _clip(String text) {
    final t = text.trim();
    if (t.length <= maxTextExtract) return t;
    return '${t.substring(0, maxTextExtract)}\n\n…[texto cortado]';
  }

  String _extractZipText(List<int> data, String zipName) {
    final archive = ZipDecoder().decodeBytes(data);
    final buf = StringBuffer('### $zipName (ZIP)\n');
    var total = 0;
    var files = 0;

    for (final file in archive) {
      if (!file.isFile) continue;
      final name = file.name.replaceAll('\\', '/');
      if (name.endsWith('/') ||
          _isSensitiveArchivePath(name) ||
          _isJunkArchivePath(name)) {
        continue;
      }
      if (name.startsWith('/') || name.split('/').any((part) => part == '..')) {
        continue;
      }
      final ext = p.extension(name).toLowerCase();
      if (!textExts.contains(ext) || file.size > maxTextExtract * 4) {
        continue;
      }
      try {
        var content = utf8.decode(
          file.content as List<int>,
          allowMalformed: true,
        );
        content = _clip(content);
        if (total + content.length > maxTextExtract) {
          buf.writeln('\n…[limite do ZIP]');
          break;
        }
        buf.writeln('\n### $name');
        buf.writeln('```${ext.replaceFirst('.', '')}');
        buf.writeln(content);
        buf.writeln('```');
        total += content.length;
        files++;
      } catch (error, stack) {
        logSwallowed(error, stack);
        buf.writeln('\n(não leu: $name)');
      }
    }
    if (files == 0) {
      throw const FormatException('Nenhum texto legível no ZIP.');
    }
    return buf.toString();
  }

  String _requireId(Map<String, dynamic> data, String key) {
    final id = data[key];
    if (id is String && id.trim().isNotEmpty && data['ok'] != false) return id;
    throw const FriendlyActionException(
      'O servidor não confirmou o processamento. Tente anexar novamente.',
    );
  }

  bool _isSensitiveArchivePath(String path) {
    final normalized = path.replaceAll('\\', '/').toLowerCase();
    final parts = normalized
        .split('/')
        .where((part) => part.isNotEmpty)
        .toList();
    final name = parts.isEmpty ? '' : parts.last;
    const sensitiveDirs = {
      '.ssh',
      '.aws',
      '.azure',
      '.kube',
      '.gnupg',
      'secrets',
      'private',
    };
    if (parts.take(parts.length - 1).any(sensitiveDirs.contains)) return true;
    if (parts.take(parts.length - 1).contains('.docker') &&
        {'config.json', '.config.json'}.contains(name)) {
      return true;
    }
    for (var i = 0; i + 1 < parts.length; i++) {
      if (parts[i] == '.config' && parts[i + 1] == 'gcloud') return true;
    }
    const safeTemplates = {
      '.env.example',
      '.env.sample',
      '.env.template',
      '.env.dist',
      'example.env',
      'sample.env',
      'credentials.example.json',
      'service-account.example.json',
      '.npmrc.example',
      '.pypirc.example',
    };
    if (safeTemplates.contains(name)) return false;
    if (name.startsWith('.env.') &&
        (name.endsWith('.example') ||
            name.endsWith('.sample') ||
            name.endsWith('.template') ||
            name.endsWith('.dist'))) {
      return false;
    }
    if (name == '.env' || name.startsWith('.env.')) return true;
    const sensitiveNames = {
      '.npmrc',
      '.pypirc',
      '.netrc',
      '.git-credentials',
      'credentials',
      'credentials.json',
      'secrets',
      'secrets.json',
      'secret.json',
      'token',
      'token.json',
      'tokens.json',
      'auth.json',
      'client_secret.json',
      'service_account.json',
      'service_account_key.json',
      'application_default_credentials.json',
      'id_rsa',
      'id_ed25519',
      'id_ed25519_sk',
      'id_ecdsa',
      'id_dsa',
    };
    if (sensitiveNames.contains(name)) return true;
    const sensitiveSuffixes = {
      '.pem',
      '.key',
      '.p12',
      '.pfx',
      '.jks',
      '.keystore',
      '.mobileprovision',
      '.tfstate',
      '.tfstate.backup',
    };
    if (sensitiveSuffixes.any(name.endsWith)) return true;
    return (name.startsWith('service-account') ||
            name.startsWith('firebase-adminsdk') ||
            name.startsWith('client_secret_')) &&
        name.endsWith('.json');
  }

  bool _isJunkArchivePath(String path) {
    final normalized = path.replaceAll('\\', '/');
    final parts = normalized.split('/');
    const junkDirs = {
      '.git',
      '.svn',
      '.hg',
      '.dart_tool',
      '.idea',
      '.vs',
      '__macosx',
      '__pycache__',
      '.pytest_cache',
      '.mypy_cache',
      '.ruff_cache',
      'node_modules',
      'bower_components',
      'pods',
      'deriveddata',
      'build',
      'dist',
      'out',
      'target',
      '.gradle',
      '.next',
      '.nuxt',
      '.svelte-kit',
      'coverage',
      '.nyc_output',
      'vendor',
      'venv',
      '.venv',
      'env',
    };
    return parts
        .take(parts.length - 1)
        .any((part) => junkDirs.contains(part.toLowerCase()));
  }

  Dio _client() {
    final dio = Dio(
      BaseOptions(
        baseUrl: SettingsService.instance.baseUrl,
        headers: AppConstants.authHeaders,
        connectTimeout: const Duration(seconds: 15),
        sendTimeout: const Duration(minutes: 5),
        receiveTimeout: const Duration(minutes: 5),
      ),
    );
    dio.interceptors.add(GammaAuthInterceptor(client: dio));
    return dio;
  }

  Future<AttachmentLimits?> _limits(Dio dio) async {
    try {
      final result = await dio.get(
        '/project/attachments/capabilities',
        options: Options(receiveTimeout: const Duration(seconds: 10)),
      );
      return AttachmentLimits.parse(result.data);
    } on DioException catch (error) {
      // Instalações anteriores à fase 5.1 só conhecem os limites locais.
      if (const {404, 405}.contains(error.response?.statusCode)) return null;
      rethrow;
    }
  }

  Future<void> validateImages(List<ProcessedAttachment> attachments) async {
    final images = attachments.where((a) => a.isNativeImage);
    if (images.isEmpty) return;
    final dio = _client();
    try {
      final limits = await _limits(dio);
      limits?.checkImages(images.map((a) => a.imageBase64!.length));
    } finally {
      dio.close();
    }
  }

  Future<Map<String, dynamic>> _uploadFile(
    String path,
    String name,
    String ext,
    int size,
  ) async {
    final dio = _client();
    final owner = IdentityService.instance.userId;
    try {
      final limits = await _limits(dio);
      limits?.checkUpload(ext, size, name);
      final route = switch (ext) {
        '.zip' => '/project/ingest',
        '.pdf' => '/project/ingest/pdf',
        '.docx' => '/project/ingest/docx',
        _ => '/media/videos',
      };
      Future<Map<String, dynamic>> send(String endpoint) async {
        final part = await MultipartFile.fromFile(path, filename: name);
        if (part.length != size || owner != IdentityService.instance.userId) {
          throw const FriendlyActionException(
            'O arquivo ou a conta mudou durante o envio. Selecione o anexo novamente.',
          );
        }
        final response = await dio.post(
          endpoint,
          data: FormData.fromMap({'file': part}),
        );
        final data = response.data;
        if (data is! Map<String, dynamic> ||
            owner != IdentityService.instance.userId) {
          throw const FriendlyActionException(
            'Não foi possível confirmar o envio do anexo.',
          );
        }
        return data;
      }

      try {
        return await send(route);
      } on DioException catch (error) {
        if (limits != null ||
            ext != '.pdf' ||
            !const {404, 405}.contains(error.response?.statusCode)) {
          rethrow;
        }
        // Somente servidores antigos sem a rota de indexação recebem outro envio.
        final legacy = await send('/extract');
        final content = legacy['text'];
        if (legacy['ok'] != true ||
            content is! String ||
            content.trim().isEmpty) {
          throw const FriendlyActionException(
            'Não consegui extrair texto deste PDF.',
          );
        }
        return {'legacy_text': content.trim()};
      }
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (status == 413) {
        throw FriendlyActionException(
          '$name excedeu o limite do servidor ou da hospedagem. Reduza o arquivo e tente de novo.',
        );
      }
      if (status == 400 || status == 415 || status == 422) {
        final data = error.response?.data;
        final detail = data is Map ? data['detail'] : null;
        final hint =
            detail is String &&
                detail.length <= 180 &&
                !detail.contains(RegExp(r'[<>\r\n]'))
            ? detail
            : 'Confira o formato e envie uma cópia íntegra e sem senha.';
        throw FriendlyActionException('Não consegui ler $name. $hint');
      }
      rethrow;
    } finally {
      dio.close();
    }
  }

  /// Corpo de texto da mensagem (docs). Imagens vão em `images` no POST /chat.
  static String buildMessageBody(
    String userText,
    List<ProcessedAttachment> attachments,
  ) {
    final textParts = attachments.where((a) => !a.isNativeImage).toList();
    final images = attachments.where((a) => a.isNativeImage).toList();

    if (textParts.isEmpty && images.isEmpty) return userText;

    final buf = StringBuffer();
    if (userText.trim().isNotEmpty) {
      buf.writeln(userText.trim());
    }

    if (images.isNotEmpty) {
      if (buf.isNotEmpty) buf.writeln();
      buf.writeln(
        images.length == 1
            ? 'Analise a imagem anexada (${images.first.name}).'
            : 'Analise as ${images.length} imagens anexadas: '
                  '${images.map((e) => e.name).join(", ")}.',
      );
    }

    for (final a in textParts) {
      buf.writeln();
      if (a.kind == AttachmentKind.text) {
        final lang = a.ext.replaceFirst('.', '');
        buf.writeln('### ${a.name}');
        buf.writeln('```$lang');
        buf.writeln(a.contentForModel);
        buf.writeln('```');
      } else if (a.contentForModel.isNotEmpty) {
        buf.writeln(a.contentForModel);
      }
    }
    return buf.toString().trim();
  }

  /// Texto curto para a bolha do chat (nunca o ZIP/PDF inteiro).
  static String buildDisplayMessage(
    String userText,
    List<ProcessedAttachment> attachments,
  ) {
    final buf = StringBuffer();
    if (userText.trim().isNotEmpty) {
      buf.writeln(userText.trim());
    }
    if (attachments.isEmpty) return buf.toString().trim();

    if (buf.isNotEmpty) buf.writeln();
    buf.writeln('Anexos para análise:');
    for (final a in attachments) {
      final kind = switch (a.kind) {
        AttachmentKind.zip => 'ZIP',
        AttachmentKind.pdf => 'PDF',
        AttachmentKind.document => 'DOCX',
        AttachmentKind.image => 'imagem',
        AttachmentKind.video => 'vídeo',
        AttachmentKind.audio => 'áudio',
        AttachmentKind.text => 'código',
        AttachmentKind.other => 'arquivo',
      };
      // só metadados — sem contentForModel
      buf.writeln('### ${a.name} ($kind)');
      buf.writeln('[arquivo:${a.ext}|${a.bytes}]');
      // O marcador é pequeno e precisa sobreviver no histórico local para que
      // pedidos posteriores ("altere e me mande em ZIP") encontrem o projeto.
      final projectId = RegExp(r'\[project_id:([A-Za-z0-9_-]{6,128})\]')
          .firstMatch(a.contentForModel);
      if (projectId != null) buf.writeln(projectId.group(0));
      final videoId = RegExp(
        r'\[video_artifact_id:([a-f0-9]{16})\]',
        caseSensitive: false,
      ).firstMatch(a.contentForModel);
      if (videoId != null) buf.writeln(videoId.group(0));
    }
    return buf.toString().trim();
  }

  static List<Map<String, String>> buildImagesPayload(
    List<ProcessedAttachment> attachments,
  ) {
    return attachments
        .where((a) => a.isNativeImage)
        .map(
          (a) => {
            'mime': a.mimeType ?? 'image/jpeg',
            'data': a.imageBase64!,
            'name': a.name,
          },
        )
        .toList();
  }
}
