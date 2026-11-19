# Correções da criação de imagens — Gama

Entrega de 19/11/2026, aplicada sobre o `gama.zip` fornecido.

## O que mudou

- Intenção de criação/edição: a Oficina usa detecção estrita. Pronomes soltos e verbos dentro de briefings novos não anexam a imagem anterior. Os cinco exemplos do diagnóstico são tratados como criação; follow-ups reais continuam funcionando. Sem imagem anterior, o frontend permite enviar o pedido. Edições que explicitamente exigem um arquivo ainda pedem a referência no backend.
- O backend ancora ações de follow-up no começo da frase e reconhece “mais escuro” e “mais claro”. Um briefing novo não herda o briefing anterior por conter um verbo de alteração.
- Proporção: Auto é o padrão e não envia uma proporção fixa à API. A prioridade é seleção explícita nos ajustes, formato escrito no pedido, proporção da primeira referência e, por último, 1:1. “Retrato de uma mulher” deixou de forçar 9:16. A referência usa a proporção suportada mais próxima.
- Ajustes: cartões visuais para Auto, 1:1, 16:9, 9:16, 4:3 e 3:4; resumo clicável; proporção e estilo persistidos em SharedPreferences.
- Estilos: diretivas visuais para Foto, Ilustração, 3D, Anime, Aquarela, Pixel art, Minimalista e Neon/Cyberpunk. Melhorar preserva o estilo original, mesmo se outro estilo estiver selecionado nos ajustes.
- Referências: preparo próprio de edição, orientação EXIF corrigida, até 2048 px no maior lado, PNG com transparência preservada (inclusive paleta com transparência) ou JPEG qualidade 94. Mantidos limites de 12 MB na entrada e 4 MB por imagem preparada; o tamanho é reduzido se necessário para cumprir o limite de saída. O arquivo original não é alterado.
- Duas e três referências são enviadas integralmente em `input_references`. O limite de três é uma política do aplicativo, informada na interface e validada no backend; a quarta imagem não é ignorada silenciosamente.
- Diretor de prompt: executado apenas em criação sem imagens anexadas, após o evento de geração. O texto final não contém os rótulos do diagnóstico. Consumo registrado no livro de custos, com reserva/liberação de orçamento.
- Melhorar: instruções reforçadas para preservar rostos, texto, assunto, composição e cores. Editar inclui a restrição de não alterar nada que não tenha sido solicitado. São instruções ao modelo generativo, não uma garantia matemática de identidade dos pixels.
- Editar agora anexa a imagem, limpa o campo e coloca o foco no composer, aguardando a alteração desejada. Melhorar é uma ação de um toque. Variar e Editar verificam geração em andamento antes de preparar anexos.
- Regenerar usa as variantes da resposta, reaproveitando a mensagem original e seus anexos, sem duplicar a mensagem do usuário nem anexar automaticamente a própria imagem regenerada. Segue a regra existente de regeneração da última resposta; respostas antigas exibem a ação desabilitada.
- Antes/depois: referência associada à mensagem e ao arquivo gerado, incluindo fotos anexadas pelo usuário. Metadados locais persistidos no histórico. Comparação usa contain, cache de decodificação, rótulos Antes/Depois e recorte sem redimensionar um dos lados durante o movimento do slider.
- Geração: placeholder na proporção resolvida, contador de tempo e botão Cancelar; indicador animado suprimido quando disableAnimations está ativo.
- Prompt: backend envia o prompt final completo efetivamente usado (até o limite já existente de 8000 caracteres); frontend recebe, persiste e apresenta o texto com ação Copiar. Para imagens antigas sem esse metadado, exibe o pedido original disponível.
- Renderização: cacheWidth no thumbnail e nas duas imagens de comparação, regex de caminhos estática, ações para todos os blocos de imagem (incluindo o fallback inline) e transição Hero para a visualização com zoom.
- API: uma nova tentativa com espera curta para 429, 502, 503 e 504, além do caso transitório 401 já existente. Timeouts não são repetidos. O fallback /images/generations respeita dimensões adequadas ao modelo e à proporção, em vez de sempre usar 1024x1024.

## Arquivos alterados

- lib/core/image_reference_intent.dart
- lib/screens/chat_screen.dart
- lib/widgets/chat_composer.dart
- lib/widgets/message_content.dart
- lib/services/ollama_service.dart
- backend/app/core/image_gen.py
- backend/app/core/image_analyzer/preprocessor.py
- backend/app/routes/chat.py
- backend/app/core/media_prompt_director.py
- test/image_reference_intent_test.dart

Testes novos: test/image_workshop_ui_test.dart e backend/tests/test_image_workshop_fixes.py.

## Validação

- Python: compilação sintática do backend concluída.
- Bateria focada de backend: 81 testes passaram, além de 48 subtestes da suíte existente.
- Flutter: 49 testes passaram, abrangendo intenção, seleção de ajustes, estilos, renderização e abertura/fechamento da imagem com Hero e zoom.
- Compilação Windows debug concluída com sucesso (`flutter build windows --debug --no-pub`). O executável de validação não faz parte da entrega-fonte.
- Análise Flutter: sem erros de compilação; permanecem avisos e informações de lint do projeto. A análise foi executada com --no-fatal-infos --no-fatal-warnings.
- Não foram feitas chamadas pagas de geração. Requisições ao provedor foram simuladas com httpx.MockTransport, incluindo 2/3 referências, proporção, transparência, retries, timeout e fallback.
- Comparação com o código original confirmou falhas preexistentes fora da bateria aprovada: dois testes de disponibilidade assíncrona de arquivo, um teste da tela de configurações que procura Conta sem tornar o item visível, e um teste de vídeo que falha ao limpar um SQLite temporário bloqueado no Windows/Python 3.14. Essas falhas também ocorreram ao restaurar os arquivos originais para a comparação.

Comandos utilizados na raiz do projeto:

```text
flutter pub get
flutter build windows --debug --no-pub
flutter analyze --no-pub --no-fatal-infos --no-fatal-warnings
flutter test --no-pub test/image_workshop_ui_test.dart test/image_reference_intent_test.dart test/message_render_safety_test.dart
```

No diretório backend, instalar requirements-dev.txt e pytest-asyncio antes de reproduzir a bateria ampliada:

```text
python -m compileall -q app
python -m pytest tests/test_image_workshop_fixes.py tests/test_image_creation_regression.py tests/test_media_intents_weather.py tests/test_media_routing_simple_complex.py tests/test_phase5_workshop.py tests/test_phase3b_usage_budget.py tests/test_chat_mode_stream_regression.py -q
```

## Como usar a entrega

O ZIP contém o projeto-fonte completo, com seus recursos e configurações originais. Atualize frontend e backend juntos e gere uma nova compilação do aplicativo; executáveis antigos não incorporam as mudanças.

Caches, histórico .git, builds antigos, dependências efêmeras geradas pelo Flutter/Gradle e logs de falha foram excluídos do pacote. Esses arquivos eram locais da máquina de origem e são recriados pelas ferramentas. Arquivos originais que não fazem parte das correções foram preservados a partir do ZIP de entrada, evitando incluir dados produzidos pelos testes.

Dimensões de fallback verificadas na documentação oficial:
https://developers.openai.com/api/reference/resources/images/methods/generate
