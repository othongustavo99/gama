import 'package:flutter_test/flutter_test.dart';
import 'package:gama/services/settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('usa o endereço do build até o usuário escolher outro servidor', () async {
    SharedPreferences.setMockInitialValues({});
    final settings = SettingsService.instance;
    await settings.init();

    const expected = String.fromEnvironment(
      'GAMA_API_BASE_URL',
      defaultValue: 'https://gama-production-592b.up.railway.app',
    );
    expect(settings.baseUrl, expected);
    await settings.setBaseUrl('https://outro.example.test/');
    expect(settings.baseUrl, 'https://outro.example.test');
  });
}
