import 'package:shared_preferences/shared_preferences.dart';

import 'local_account_scope.dart';
import 'local_notification_service.dart';
import '../utils/error_logger.dart';

/// Preferências opcionais e recursos internos do chat.
/// Memória e pesquisa têm escolhas independentes por conta neste aparelho.
class PluginSettingsService {
  PluginSettingsService._();
  static final PluginSettingsService instance = PluginSettingsService._();

  static const String prefsKey = 'gama_plugin_toggles';
  static const Map<String, bool> defaults = <String, bool>{
    'web_search': true,
    'memory': true,
    'attachments': true,
    'vision': true,
    'code_analyzer': true,
    'tts': true,
    'scheduled': true,
  };

  static const _alwaysEnabled = {'attachments', 'vision', 'code_analyzer'};
  static const _accountFeatures = {'memory', 'web_search'};

  String _key(LocalAccountScope scope, String id) =>
      '${prefsKey}_v2_${scope.key}_$id';

  Future<Map<String, bool>> load() async {
    final scope = LocalAccountScope.current();
    final prefs = await SharedPreferences.getInstance();
    final result = _deviceSettings(prefs);
    for (final id in _accountFeatures) {
      result[id] = prefs.getBool(_key(scope, id)) ?? result[id]!;
    }
    return result;
  }

  // A lista antiga não identifica o dono. Preserva a escolha inicial (em
  // especial o opt-out) até cada conta fazer a sua própria alteração.
  Map<String, bool> _deviceSettings(SharedPreferences prefs) {
    final stored = prefs.getStringList(prefsKey) ?? const <String>[];
    final result = Map<String, bool>.from(defaults);
    for (final entry in stored) {
      final split = entry.split('=');
      if (split.length == 2 &&
          result.containsKey(split[0]) &&
          !_alwaysEnabled.contains(split[0])) {
        result[split[0]] = split[1] == '1';
      }
    }
    return result;
  }

  Future<bool> isEnabled(String id) async {
    final settings = await load();
    return settings[id] ?? true;
  }

  Future<void> setEnabled(String id, bool enabled) async {
    if (!defaults.containsKey(id) || _alwaysEnabled.contains(id)) return;
    final scope = LocalAccountScope.current();
    final prefs = await SharedPreferences.getInstance();
    if (_accountFeatures.contains(id)) {
      if (!await prefs.setBool(_key(scope, id), enabled)) {
        throw StateError('Falha ao persistir a preferência.');
      }
      return;
    }
    final settings = _deviceSettings(prefs);
    settings[id] = enabled;
    final saved = await prefs.setStringList(prefsKey, [
      for (final entry in settings.entries)
        if (!_alwaysEnabled.contains(entry.key))
          '${entry.key}=${entry.value ? '1' : '0'}',
    ]);

    if (!saved) throw StateError('Falha ao persistir a preferência.');

    if (id == 'scheduled') {
      // A desativação cancela notificações pendentes, mas conserva os
      // lembretes locais. Ao reativar, os lembretes futuros são reagendados.
      try {
        if (enabled) {
          await LocalNotificationService.instance.requestPermission();
        }
        await LocalNotificationService.instance.syncSavedReminders(
          enabled: enabled,
        );
      } catch (error, stack) {
        logSwallowed(error, stack);
        // Configuração da tela não pode falhar por incompatibilidade local.
      }
    }
  }
}
