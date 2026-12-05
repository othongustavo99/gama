/// Nome exibido na interface do aplicativo.
const String kAppName = 'Gamma';

/// Constantes centrais do app.
class AppConstants {
  /// URL base da API (HTTPS obrigatório para APK release).
  static const String officialApiBaseUrl =
      'https://gama-production-592b.up.railway.app';
  static const String apiBaseUrl = String.fromEnvironment(
    'GAMA_API_BASE_URL',
    defaultValue: officialApiBaseUrl,
  );

  /// Chave de API do app (enviada em X-API-Key). Defina no build/run:
  ///   `flutter run --dart-define=GAMA_API_KEY=<mesma chave do servidor>`
  /// Não escreva a chave direto no código nem commite.
  static const String apiKey = String.fromEnvironment(
    'GAMA_API_KEY',
    defaultValue: '',
  );

  /// Cabeçalhos de autenticação comuns a todas as chamadas ao backend.
  static Map<String, String> get authHeaders =>
      apiKey.isEmpty ? const <String, String>{} : {'X-API-Key': apiKey};

  /// Modo Programar — código, debug, arquitetura, análise de ZIP/PDF.
  static const String modelProgramar = 'z-ai/glm-5.3-flash';

  /// Modo Conversar — diálogo rápido, voz, memória leve.
  static const String modelConversar = 'openai/gpt-5.4-mini';

  /// Oficina · Programar — GLM Flash via OpenRouter.
  /// Modelo usado pela Oficina para tarefas de programação.
  static const String modelOficinaProgramar = 'z-ai/glm-5.3-flash';

  static const String defaultModel = modelConversar;

  // Modelos conhecidos no app; o catálogo remoto continua disponível em /models.
  static const List<String> availableModels = [modelConversar, modelProgramar];

  static const Map<String, String> modelLabels = {
    'openai/gpt-5.4-mini': 'GPT-5.4 Mini',
    'openai/gpt-4o': 'GPT-4o',
    'google/gemini-2.0-flash-001': 'Gemini 2.0 Flash',
    'deepseek/deepseek-chat': 'DeepSeek Chat',
    'qwen/qwen-2.5-coder-32b-instruct': 'Qwen 2.5 Coder',
    'z-ai/glm-5.3-flash': 'GLM 5.3 Flash',
    'z-ai/glm-4.5-air': 'GLM 4.5 Air',
  };

  static String labelFor(String modelId) {
    return modelLabels[modelId] ?? modelId.split('/').last;
  }
}
