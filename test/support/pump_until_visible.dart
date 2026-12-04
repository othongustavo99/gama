import 'package:flutter_test/flutter_test.dart';

/// Deixa operações reais de arquivo terminarem entre frames do relógio de teste.
Future<void> pumpUntilVisible(WidgetTester tester, Finder target) async {
  final elapsed = Stopwatch()..start();
  while (target.evaluate().isEmpty && elapsed.elapsed < const Duration(seconds: 10)) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }
  expect(target, findsWidgets);
}
