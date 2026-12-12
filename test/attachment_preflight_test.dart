import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gama/services/attachment_policy.dart';
import 'package:gama/services/attachment_service.dart';
import 'package:gama/services/settings_service.dart';
import 'package:gama/utils/friendly_error.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Loopback extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final service = AttachmentService();
  late Directory dir;
  late HttpServer server;
  final requests = <String>[];
  final limits = <String, dynamic>{
    'version': 1,
    'max_body_bytes': 1024 * 1024,
    'max_images': 2,
    'max_image_b64_chars': 20,
    'upload_bytes': {'.zip': 100, '.pdf': 5000, '.docx': 5000, '.mp4': 5000},
  };
  const get = 'GET /project/attachments/capabilities';
  late int capabilitiesStatus;
  late int postStatus;
  late Map<String, dynamic> response;

  Future<String> save(String name, List<int> bytes) async {
    final f = File.fromUri(dir.uri.resolve(name));
    await f.writeAsBytes(bytes);
    return f.path;
  }

  Future<ProcessedAttachment> attach(String path) =>
      HttpOverrides.runWithHttpOverrides(
        () => service.processFile(path),
        _Loopback(),
      );

  List<int> zip([String entry = 'a.txt']) {
    final data = utf8.encode('um arquivo de texto');
    return ZipEncoder().encode(
      Archive()..addFile(ArchiveFile(entry, data.length, data)),
    );
  }

  final pdf = ascii.encode('%PDF-1.7\n${List.filled(80, 'a').join()}\n%%EOF');
  final rejected = throwsA(isA<FriendlyActionException>());

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsService.instance.init();
    dir = await Directory.systemTemp.createTemp('gama-attachments-');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    await SettingsService.instance.setBaseUrl(
      'http://127.0.0.1:${server.port}',
    );
    server.listen((req) async {
      requests.add('${req.method} ${req.uri.path}');
      await req.drain<void>();
      req.response.headers.contentType = ContentType.json;
      if (req.method == 'GET') {
        req.response.statusCode = capabilitiesStatus;
        req.response.write(jsonEncode(limits));
      } else if (req.uri.path == '/extract') {
        req.response.write(jsonEncode({'ok': true, 'text': 'legado'}));
      } else {
        req.response.statusCode = postStatus;
        req.response.write(jsonEncode(response));
      }
      await req.response.close();
    });
  });
  tearDownAll(() async {
    await server.close(force: true);
    await dir.delete(recursive: true);
  });
  setUp(() {
    requests.clear();
    capabilitiesStatus = 200;
    postStatus = 200;
    response = {'ok': true, 'project_id': 'project123'};
  });

  test('ZIP acima do teto do servidor não inicia multipart', () async {
    final bytes = zip();
    expect(bytes.length, greaterThan(100));
    await expectLater(attach(await save('projeto.ZIP', bytes)), rejected);
    expect(requests, [get]);
  });

  test(
    'arquivo no limite é permitido e não há suposição sobre formatos ausentes',
    () {
      final policy = AttachmentLimits.parse(limits);
      policy.checkUpload('.zip', 100, 'a.zip');
      expect(() => policy.checkUpload('.mov', 20, 'x.mov'), rejected);
      expect(() => AttachmentLimits.parse({'version': 1}), rejected);
      policy.checkImages([20, 20]);
      expect(() => policy.checkImages([21]), rejected);
      expect(() => policy.checkImages([1, 2, 3]), rejected);
      final small = AttachmentLimits.parse({...limits, 'max_body_bytes': 30});
      expect(() => small.checkImages([16, 16]), rejected);
    },
  );

  test(
    'vazios, formatos incompatíveis e conteúdo truncado param no aparelho',
    () async {
      for (final name in [
        'x.pdf',
        'x.zip',
        'x.docx',
        'x.mp4',
        'x.xlsx',
        'x.mp3',
        'x.bin',
        'x.png',
      ]) {
        await expectLater(
          attach(await save(name, List.filled(150, 42))),
          rejected,
        );
      }
      await expectLater(attach(await save('vazio.txt', [])), rejected);
      await expectLater(attach(await save('renomeado.docx', zip())), rejected);
      await expectLater(
        attach(await save('corte.pdf', pdf.sublist(0, 80))),
        rejected,
      );
      await expectLater(
        attach(await save('dados.csv', [255, 254, 33])),
        rejected,
      );
      final csv = await attach(
        await save('aba.csv', utf8.encode('nome,valor\nchá,3')),
      );
      expect(csv.contentForModel, contains('chá,3'));
      expect(requests, isEmpty);
    },
  );

  test('PDF recusado não é reenviado, mesmo com erro de hospedagem', () async {
    final path = await save('teste.pdf', pdf);
    for (final code in [400, 413, 415, 422]) {
      requests.clear();
      postStatus = code;
      response = {'detail': 'Arquivo recusado'};
      await expectLater(attach(path), rejected);
      expect(requests, [get, 'POST /project/ingest/pdf']);
    }
  });

  test('DOCX sem confirmação não vira mensagem de sucesso', () async {
    response = {'ok': true};
    await expectLater(
      attach(await save('teste.docx', zip('word/document.xml'))),
      rejected,
    );
    expect(requests, [get, 'POST /project/ingest/docx']);
  });

  test('PDF indexado preserva o ID e faz somente um upload', () async {
    final doc = await attach(await save('teste.pdf', pdf));
    expect(doc.contentForModel, contains('[project_id:project123]'));
    expect(requests, [get, 'POST /project/ingest/pdf']);
  });

  test('servidor antigo sem os dois endpoints ainda extrai PDF', () async {
    capabilitiesStatus = 404;
    postStatus = 404;
    final doc = await attach(await save('antigo.pdf', pdf));
    expect(doc.contentForModel, 'legado');
    expect(requests, [get, 'POST /project/ingest/pdf', 'POST /extract']);
  });
}
