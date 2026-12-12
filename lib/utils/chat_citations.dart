import 'fenced_code.dart';

Uri? chatSourceUri(Map<String, dynamic> source) {
  final value = (source['url'] ?? source['link'] ?? '').toString().trim();
  final uri = Uri.tryParse(value);
  if (uri == null ||
      !{'http', 'https'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  return uri;
}

// Consome também código em linha e links prontos para preservar o Markdown.
final _inlineToken = RegExp(
  r'(`+)[^\n]*?\1|!?\[[^\]\n]*\]\([^\n)]*\)|(?<![!\\\w])\[(\d{1,3})\](?![:(])',
);

String chatCitationMarkdown(String text, List<Map<String, dynamic>> sources) {
  if (sources.isEmpty || !text.contains('[')) return text;
  final urls = <int, Uri>{};
  for (final (index, source) in sources.indexed) {
    // O histórico anterior à fase 4.2 usava a posição, começando em 1.
    final id = source['source_id'] ?? index + 1;
    final uri = chatSourceUri(source);
    if (id is int && id > 0 && uri != null) urls[id] = uri;
  }
  String linkText(String part) => part.replaceAllMapped(_inlineToken, (match) {
    final number = match.group(2);
    final url = number == null ? null : urls[int.parse(number)];
    if (url == null) return match[0]!;
    final target = url.toString().replaceAll('(', '%28').replaceAll(')', '%29');
    return '[$number]($target)';
  });

  final output = StringBuffer();
  var start = 0;
  for (final block in fencedCodeBlocks(text)) {
    final end = block.end ?? text.length;
    output.write(linkText(text.substring(start, block.start)));
    output.write(text.substring(block.start, end));
    start = end;
  }
  output.write(linkText(text.substring(start)));
  return output.toString();
}
