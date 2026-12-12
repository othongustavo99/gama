import 'package:flutter_test/flutter_test.dart';
import 'package:gama/services/identity_service.dart';
import 'package:gama/services/plugin_settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'memória e pesquisa preservam o legado e isolam contas e convidado',
    () async {
      SharedPreferences.setMockInitialValues({
        PluginSettingsService.prefsKey: ['memory=0', 'web_search=0'],
      });
      final identity = IdentityService.instance;
      await identity.init();
      final settings = PluginSettingsService.instance;

      Future<void> login(String id, {String provider = 'google'}) =>
          identity.setSession(userId: id, displayName: id, provider: provider);

      Future<void> check(bool memory, bool search) async {
        expect(await settings.isEnabled('memory'), memory);
        expect(await settings.isEnabled('web_search'), search);
      }

      await login('conta-a');
      await check(false, false);
      await settings.setEnabled('memory', true);
      await settings.setEnabled('tts', false);
      await login('conta-b');
      await check(false, false);
      await settings.setEnabled('web_search', true);
      await login('conta-a', provider: 'guest');
      await check(false, false);
      await login('conta-a');
      await check(true, false);
      await login('conta-b');
      await check(false, true);
      expect(await settings.isEnabled('tts'), isFalse);
    },
  );
}
