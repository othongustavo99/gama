import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../utils/friendly_error.dart';

const _mib = 1024 * 1024;

class AttachmentLimits {
  final Map<String, int> uploads;
  final int maxImages;
  final int imageChars;
  final int bodyBytes;

  const AttachmentLimits._(
    this.uploads,
    this.maxImages,
    this.imageChars,
    this.bodyBytes,
  );

  factory AttachmentLimits.parse(Object? data) {
    const invalid = FriendlyActionException(
      'Não foi possível confirmar os limites de anexos. Tente novamente.',
    );
    if (data is! Map || data['version'] != 1 || data['upload_bytes'] is! Map) {
      throw invalid;
    }
    int number(Object? value) {
      if (value is! int || value < 0) throw invalid;
      return value;
    }

    final uploads = <String, int>{};
    for (final entry in (data['upload_bytes'] as Map).entries) {
      if (entry.key is! String) throw invalid;
      uploads[entry.key as String] = number(entry.value);
    }
    return AttachmentLimits._(
      uploads,
      number(data['max_images']),
      number(data['max_image_b64_chars']),
      number(data['max_body_bytes']),
    );
  }

  void checkUpload(String ext, int bytes, String name) {
    final limit = uploads[ext];
    if (limit == null || limit == 0) {
      throw FriendlyActionException('Este servidor não aceita arquivos $ext.');
    }
    if (bytes > limit) {
      final size = (limit / _mib).toStringAsFixed(2);
      final tip = ext == '.zip'
          ? 'Remova caches, build e dependências antes de compactar novamente.'
          : 'Reduza o arquivo antes de tentar novamente.';
      throw FriendlyActionException(
        '$name excede o limite do servidor de $size MiB. $tip',
      );
    }
  }

  void checkImages(Iterable<int> lengths) {
    final sizes = lengths.toList();
    if (sizes.length > maxImages || imageChars == 0) {
      throw FriendlyActionException(
        maxImages == 0 || imageChars == 0
            ? 'Este servidor não aceita imagens.'
            : 'Envie no máximo $maxImages imagens por mensagem.',
      );
    }
    if (sizes.any((n) => n > imageChars) ||
        sizes.fold<int>(0, (sum, n) => sum + n) >= bodyBytes) {
      throw const FriendlyActionException(
        'As imagens excedem o limite do servidor. Comprima ou envie menos imagens.',
      );
    }
  }
}

/// Examina as extremidades do arquivo sem descompactar ou carregar o projeto.
Future<void> validateContainer(
  File file,
  String name,
  String ext,
  int size,
) async {
  final reader = await file.open();
  try {
    final head = await reader.read(math.min(1024, size));
    final header = latin1.decode(head);
    Future<String> tail(int count) async {
      final length = math.min(count, size);
      await reader.setPosition(size - length);
      return latin1.decode(await reader.read(length));
    }

    Future<bool> validArchive() async {
      if (size < 64 || !header.startsWith('PK\x03\x04')) return false;
      // Registro final ZIP de 22 bytes e comentário de até 65535 bytes.
      final end = await tail(65557);
      final offset = end.lastIndexOf('PK\x05\x06');
      if (offset < 0 || offset + 22 > end.length) return false;
      int little16(int i) => end.codeUnitAt(i) + (end.codeUnitAt(i + 1) << 8);
      if (offset + 22 + little16(offset + 20) > end.length ||
          little16(offset + 10) == 0) {
        return false;
      }
      final directorySize =
          little16(offset + 12) + (little16(offset + 14) << 16);
      // Se o diretório não cabe na amostra, o leitor do servidor faz a verificação.
      if (ext == '.docx' && directorySize <= offset) {
        return end
            .substring(offset - directorySize, offset)
            .contains('word/document.xml');
      }
      return true;
    }

    final valid = switch (ext) {
      '.zip' || '.docx' => await validArchive(),
      '.pdf' =>
        size >= 64 &&
            header.contains('%PDF-') &&
            (await tail(4096)).contains('%%EOF'),
      '.mkv' || '.webm' => size >= 128 && header.startsWith('\x1a\x45\xdf\xa3'),
      '.mp4' || '.m4v' || '.mov' =>
        size >= 128 &&
            header.length >= 8 &&
            const {
              'ftyp',
              'moov',
              'mdat',
              'wide',
              'free',
              'skip',
            }.contains(header.substring(4, 8)),
      '.png' => header.startsWith('\x89PNG\r\n\x1a\n'),
      '.jpeg' || '.jpg' => header.startsWith('\xff\xd8\xff'),
      '.gif' => header.startsWith('GIF87a') || header.startsWith('GIF89a'),
      '.webp' => header.startsWith('RIFF') && header.startsWith('WEBP', 8),
      '.bmp' => header.startsWith('BM'),
      _ => true,
    };
    if (!valid) {
      throw FriendlyActionException(
        '$name está incompleto ou não corresponde ao formato $ext. '
        'Abra o original e exporte uma nova cópia.',
      );
    }
  } finally {
    await reader.close();
  }
}
