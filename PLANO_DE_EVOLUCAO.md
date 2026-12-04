# Gama · diagnóstico funcional e plano de evolução

Revisão de 4 de dezembro de 2026. A cópia local da `main` correspondia ao commit [ba89f04](https://github.com/othongustavo99/gama/tree/ba89f042811ddf900d879d638e2fc8b696fd320e) no GitHub.

**A primeira entrega que eu faria é garantir que uma conversa apagada continue apagada nos aparelhos da conta.** A Gama já tem boa parte das funcionalidades que alguém procura em um assistente moderno. A oportunidade mais imediata é fazer com que conversar, interromper, retomar, consultar uma fonte e abrir uma entrega tenham resultados previsíveis, inclusive quando a rede cai.

## O que a Gama já oferece

| Área | Base que dá para aproveitar |
| --- | --- |
| Chat | Flutter com histórico local em Hive, rascunhos, edição de mensagens, variantes de resposta, cancelamento e sincronização por revisão. O cliente recebe texto e eventos de progresso por streaming. |
| Inteligência | FastAPI integra Ollama e OpenRouter. Existem seleção por modo, orçamento de contexto, recomposição de histórico, memória estruturada, busca web e chamadas de ferramentas. |
| Oficina e biblioteca | Há ingestão de código, ZIP, GitHub, PDF e DOCX, OCR, pesquisa no projeto, geração de arquivos, imagens e vídeos. Há recuperação de entregas e consulta ao estado de tarefas. |
| Voz e preferências | Já existem ditado, leitura de respostas, transcrição da fala ao vivo, ajustes de voz, suporte a escala de texto e movimento reduzido. |
| Conta e operação | Há autenticação Google, separação local por conta, exclusão de dados, cotas, integração com Google Play, métricas administrativas, sonda de prontidão e ferramenta de backup criptografado. |

Como referência de mercado, ChatGPT documenta continuidade entre turnos, pesquisa, arquivos, voz, memória e projetos. Claude documenta citações que permitem abrir a evidência de uma resposta. Para a Gama, isso sugere três jornadas de comparação concretas. O usuário consegue voltar ao trabalho em outro aparelho? Consegue verificar de onde veio uma afirmação? Consegue usar o arquivo que o assistente disse ter produzido? [Recursos do ChatGPT](https://help.openai.com/en/articles/9260256-chatgpt-capabilities-overview) · [Pesquisa com fontes no Claude](https://support.claude.com/en/articles/10684626-enable-and-use-web-search)

## Escopo e verificações

O inventário cobriu os 518 arquivos versionados, incluindo 103 em `lib/`, 173 em `backend/` e 45 em `test/`. A revisão funcional acompanhou os fluxos entre telas, serviços, rotas, persistência, testes e implantação. Imagens, fontes e arquivos gerados de plataforma entraram no inventário. Caches de compilação, histórico interno do Git e dados pessoais locais ficaram fora da avaliação funcional.

| Verificação | Resultado e interpretação |
| --- | --- |
| Backend, Windows e Python 3.14 | Em cópia isolada do commit, `python -m pytest -q` registrou 433 aprovados e 9 falhas. Ao repetir os nove, sete passaram. Persistiram o bloqueio de arquivo do banco de consumo no encerramento do teste de vídeo e a inspeção de registro da rota administrativa. Confirmei que `/admin/ops` consta no OpenAPI local. Validar seu contrato HTTP em CI. O Dockerfile usa Python 3.12. |
| Flutter 3.47.2 | `flutter test --no-pub` registrou 175 aprovações, contador final de 21 falhas e casos de navegação sem conclusão. A rodada coincidiu com pressão de recursos na máquina. Uma repetição sequencial de três arquivos confirmou cinco falhas, incluindo o tema “Sistema”, a galeria estreita, a navegação para a conta e dois casos de mesclagem cuja preparação do Hive falhou. Estes últimos precisam de uma correção no teste antes que possam atestar a mesclagem. |
| Análise estática | Após repetir o analisador isoladamente, `flutter analyze --no-pub` terminou com 8 avisos, 105 diagnósticos informativos e zero erros do analisador. Entre os avisos estão chamadas a `notifyListeners` pela classe de sincronização e membros sem uso na tela de chat. |
| Provas locais com dados sintéticos | No armazenamento real do backend, excluir uma conversa e reaplicar seu retrato anterior recriou o registro. Com a franquia ligada, reservar outra vez a mesma operação de chat concluída foi recusado. Os efeitos na interface descritos abaixo decorrem do encadeamento dessas rotinas com o código Flutter. |
| Limite da evidência | Login Google em aparelho, cobrança Google Play, chamadas a provedores de IA e mídia, implantação Railway e builds de distribuição exigem homologação própria. As conclusões sobre latência são hipóteses de desempenho até haver medições sob carga. |

## Achados por jornada

### 1. Excluir, sincronizar e trocar de conta

**Alta prioridade.** Ao apagar uma conversa, o app remove os dados locais e dispara a exclusão remota. O cliente aceita qualquer status HTTP e esse método ignora o status retornado. Também não mantém uma pendência durável quando falta rede ou sessão. A próxima sincronização pode trazer a conversa de volta. No servidor, a exclusão remove o arquivo da conversa sem deixar uma revisão de exclusão que os demais aparelhos possam consumir. Para mensagens individuais, o projeto já implementa uma fila persistida que serve de referência. [Exclusão local](lib/services/conversation_service.dart) · [Sincronização e fila de mensagens](lib/services/conversation_sync_service.dart) · [Persistência no servidor](backend/app/core/conversations.py)

Há outro risco durante a troca de conta. Uma sincronização atravessa vários pontos de espera e calcula chaves de cache e cabeçalhos a partir da identidade corrente. O método de troca reinicia o relógio da sincronização. Uma operação iniciada na conta anterior precisa também descartar resultados tardios. É um risco identificado na leitura, sem ocorrência observada com contas reais. Vincular cada execução à identidade de origem e testar uma troca enquanto a resposta do servidor está atrasada. [Serviço de sincronização](lib/services/conversation_sync_service.dart) · [Identidade das requisições](lib/services/auth_interceptor.dart)

### 2. Regenerar, cancelar e recuperar a resposta certa

**Alta quando há franquia ativa.** O app reutiliza o ID da mensagem ao criar uma variante. Para chat comum, a API deriva desse mesmo ID a operação comercial. Uma segunda geração intencional pode receber HTTP 409 porque a operação anterior já foi registrada. Usar um ID estável para a mensagem e um ID por tentativa. Uma retransmissão da mesma tentativa reaproveita o ID. O botão “Regenerar” cria outro. Vincular recuperação, cancelamento, consumo e estado à tentativa. [Regeneração no Flutter](lib/screens/chat_screen.dart) · [Reserva na rota de chat](backend/app/routes/chat.py) · [Franquias](backend/app/core/commercial_plans.py)

**Alta para uso em rede instável.** O cliente de cancelamento captura a falha sem devolvê-la ao chamador. A tela então limpa a geração pendente. O servidor também pode responder com `ok: false` quando não encontra a tarefa. O usuário pode parar de ver texto enquanto o trabalho remoto segue. Separar parada da exibição e confirmação do servidor, conservar o identificador até reconciliar o estado e usar o histórico de tarefas existente. [Chamada de cancelamento](lib/services/ollama_service.dart) · [Controle da tela](lib/screens/chat_screen.dart) · [Histórico de tarefas](backend/app/core/long_jobs.py)

**Fontes e arquivos também pertencem à variante.** Hoje as variantes guardam textos, enquanto fontes, artefatos e indicação de corte ficam na mensagem. Voltar à resposta anterior pode mostrar o texto com referências de outra versão. Evoluir o formato com leitura compatível dos registros antigos. Cobrir seleção, reinício do app e sincronização no segundo aparelho. [Modelo da mensagem](lib/models/message.dart) · [Contrato das conversas](backend/app/routes/conversations.py)

### 3. Entrar e conseguir enviar a primeira mensagem

**Alta para quem instala pelo repositório.** O Compose exige autenticação por padrão, mas não repassa a lista de clientes OAuth que a API usa para aceitar tokens Google. O exemplo de configuração do backend documenta essa lista. O guia também anuncia um modelo de 7B e um diagnóstico de modelo em `/health`, enquanto o Compose baixa por padrão `qwen2.5:1.5b` e a rota só informa que a API está viva. Assim, alguém pode seguir o guia, ter um serviço aparentemente saudável e ainda não conseguir conversar. Essa conclusão diz respeito à configuração distribuída. [Compose](docker-compose.yml) · [Guia](DEPLOY.md) · [Identidade Google](backend/app/core/identity.py) · [Sondas da API](backend/app/main.py)

Definir configurações reproduzíveis para desenvolvimento e publicação, incluindo o endereço da API no build, os IDs Google correspondentes e o provedor. O app já permite sobrepor a URL persistida, mas seu padrão aponta para uma instalação Railway específica. Manter a sonda pública simples e verificar autenticação, armazenamento e uma mensagem curta na homologação. [Padrões do app](lib/core/constants.dart) · [Configurações locais](lib/services/settings_service.dart)

### 4. Anexar e receber uma entrega utilizável

**Limites inconsistentes.** O cliente aceita ZIP de até 200 MiB. O Compose configura 100 MiB por upload e 105 MiB por corpo HTTP. Um ZIP de 120 MiB passa na validação inicial do app e excede o limite da instalação padrão do Compose. Publicar os limites efetivos do servidor e validar o tamanho antes da transferência. O mesmo contrato pode informar se imagem, vídeo e voz estão disponíveis naquela instalação. [Anexos](lib/services/attachment_service.dart) · [Limite aplicado na API](backend/app/routes/_upload.py) · [Compose](docker-compose.yml)

**Um anexo pesado pode atrasar o chat de outra pessoa.** As rotas assíncronas chamam diretamente a indexação síncrona de ZIP, PDF e DOCX. OCR e extração podem ocupar o ciclo de eventos do worker da API. Começar com execução fora desse ciclo e concorrência limitada. Medir dois usuários simultâneos antes de decidir por processos dedicados ou uma fila persistente. [Rotas de ingestão](backend/app/routes/project.py) · [Leitura e OCR](backend/app/core/code_analyzer/pdf_reader.py)

**Áudio gravado e voz ao vivo têm capacidades diferentes.** O app reconhece anexos de áudio, mas envia ao modelo o nome, o tamanho e um aviso de que a transcrição está indisponível. Antecipar essa informação na seleção do arquivo. Se transcrição entrar no produto, entregar texto revisável, idioma e marcações de tempo. Para documentos, aproveitar os contadores de cobertura e de páginas com OCR para informar o que realmente foi lido. [Tratamento de áudio](lib/services/attachment_service.dart) · [Análise documental](backend/app/core/code_analyzer/pipeline.py)

### 5. Sustentar conversas longas, pesquisa e memória

**Histórico crescente.** A sincronização incremental reduz o tráfego, mas o servidor lê conversas com mensagens antes de comparar revisões. No cliente, a verificação de envio calcula um hash das mensagens de cada conversa local. Mesmo sem mudanças, o trabalho cresce com o acervo. Medir com históricos sintéticos pequenos e grandes. Se confirmado o custo, criar índice de revisões e exclusões no servidor e marcar localmente apenas conversas alteradas. [Consulta incremental](backend/app/routes/conversations.py) · [Cálculo no cliente](lib/services/conversation_sync_service.dart)

**Pesquisa verificável.** Na ferramenta de busca, cada rodada substitui a lista de fontes. A rota de chat também substitui a lista recebida. Uma resposta que combinou duas rodadas pode acabar com apenas a última lista no histórico. Acumular fontes por URL normalizada e ID estável, vincular afirmações às evidências usadas e preservar essa relação por variante. Usar como teste uma pergunta que exige duas buscas e gera uma resposta que pode ser conferida depois de reabrir o chat. [Ferramenta de busca](backend/app/core/agent.py) · [Eventos e persistência](backend/app/routes/chat.py)

**Continuidade e controle da memória.** O cliente já recorta a janela recente, e o backend tenta recompô-la com o histórico remoto. A preferência de memória e busca, contudo, é salva numa chave única no aparelho. Duas contas que compartilham o dispositivo herdam a última configuração. Definir a política, migrar preferências com clareza e testar uma correção do usuário, um esquecimento explícito, uma conversa longa e uma troca de conta. Avaliar esses cenários antes de adotar um novo modelo. [Janela do cliente](lib/services/context_manager.dart) · [Preferências](lib/services/plugin_settings_service.dart) · [Memória estruturada](backend/app/core/memory_v3.py)

### 6. Plataformas, operação e manutenção

- **Dois polimentos observáveis no Flutter.** Selecionar “Sistema” grava a preferência, mas a leitura trata esse valor como tema escuro. O teste da galeria em 360 × 780 também registrou transbordamento vertical de 62 pixels. Corrigir a leitura de `system` e permitir que o conteúdo da galeria caiba ou role no espaço disponível. São correções de comportamento dentro da identidade visual atual. [Preferências](lib/services/settings_service.dart) · [Teste de aparência](test/phase6_appearance_settings_test.dart) · [Teste em telefone estreito](test/frontend_phase1_ux_test.dart)
- **iOS e macOS.** A tela chama câmera e reconhecimento de fala. O manifesto iOS tem descrição de localização, mas faltam as descrições de câmera, microfone e reconhecimento de fala. O entitlement de release do macOS ativa o sandbox sem declarar conexão de rede de saída. Completar e validar em builds de distribuição se essas plataformas fizerem parte do lançamento. No Android e Windows, testar login, teclado, anexos, voz, suspensão e retomada nas versões realmente distribuídas. [iOS](ios/Runner/Info.plist) · [macOS](macos/Runner/Release.entitlements) · [Entrada de voz e câmera](lib/screens/chat_screen.dart)
- **Instrumentação.** A API já mede o tempo até devolver os cabeçalhos. Num chat por streaming isso não mede a espera pelo primeiro texto nem o tempo até a resposta completa. Registrar as duas medidas, a taxa de sucesso por ferramenta e o desfecho de cancelamentos. Associar à tentativa e ao provedor, sem incluir o texto privado. Cruzar com o registro de custos que já existe. [Middleware](backend/app/main.py) · [Métricas](backend/app/core/ops_observability.py) · [Consumo](backend/app/core/usage_ledger.py)
- **Trabalhos longos.** O diário persiste estados em SQLite e o vídeo já tem mecanismo de retomada. A geração do chat, porém, vive em uma tarefa do processo. Após um reinício, um registro sem atualização pode ser apresentado como interrompido. Antes de escalar para vários processos, usar identificador durável, prazo de execução e reconciliação por tipo de trabalho. Testar reinício com entrega pronta, trabalho em andamento e cancelamento pendente. [Diário](backend/app/core/long_jobs.py) · [Chat](backend/app/routes/chat.py) · [Retomada de vídeo](backend/app/routes/media.py)
- **Manutenção orientada aos fluxos.** A tela de chat tem 6.454 linhas e a rota de chat tem 2.476. Elas concentram streaming, ferramentas, persistência e estados de interface. Extrair o controle de geração e o protocolo de eventos durante a correção das tentativas. Extrair voz e entregas quando essas áreas forem trabalhadas. Criar testes de contrato antes de mover código. [Tela](lib/screens/chat_screen.dart) · [API](backend/app/routes/chat.py)

## Plano de ação, uma entrega por vez

| Ordem | Entrega | Critério para encerrar a etapa |
| --- | --- | --- |
| 1 · Histórico | Criar um teste com dois clientes, fila local de exclusão por conta, revisão de exclusão no servidor e reconciliação antes de importar conversas. Tratar a troca de identidade durante o processo. | Apagar offline, fechar o app, reabrir e reconectar. A conversa some nos dois clientes. Um cliente antigo pode voltar à rede e as demais conversas permanecem íntegras. Uma troca de conta durante a resposta mantém os históricos separados. |
| 2 · Instalação e testes | Corrigir Compose e guia. Alinhar daemons, dependências e configurações de homologação. Automatizar os testes em Linux/Python 3.12 e Flutter, incluindo os casos de Windows relevantes. | Um checkout limpo chega ao login e a uma resposta curta seguindo o guia. Os testes dos fluxos críticos passam em duas execuções limpas. Cada falha restante tem caso, responsável e impacto identificado. |
| 3 · Geração e franquias | Implementar ID por tentativa, confirmação de cancelamento e metadados por variante. Começar com conversa de texto. | Com a franquia ligada, reenviar a mesma tentativa consome no máximo uma operação. Regenerar cria outra variante. Queda de rede durante “Parar” e retorno ao app levam a um estado verificável. |
| 4 · Qualidade da IA | Montar uma bateria inicial sugerida de 30 conversas em português, com critérios por tarefa. Incluir instruções múltiplas, contexto longo, correção de memória, duas buscas, incerteza e escolha de ferramenta. | Comparar a configuração atual com uma candidata nos mesmos casos. Registrar acerto, evidência, tempo até a primeira palavra e custo por tarefa concluída. Uma troca de modelo exige ganho demonstrável na jornada que a motivou. |
| 5 · Anexos e Oficina | Negociar limites e capacidades, isolar indexação pesada, mostrar cobertura de leitura, reconciliar os trabalhos e verificar a abertura das entregas. | Um ZIP acima do limite é recusado antes de subir. Durante OCR de um PDF, outro usuário consegue conversar dentro da meta definida a partir da medição inicial. Um PDF ou ZIP entregue continua acessível após reabrir o app. |
| 6 · Voz e plataformas | Homologar primeiro as plataformas distribuídas. Testar permissões, interrupção da fala, fone Bluetooth, perda do foco de áudio, ditado em português e retorno após suspensão. | Em cada plataforma anunciada, a pessoa consegue iniciar, interromper e retomar uma conversa de voz. Negar o microfone preserva o texto e permite continuar por teclado. |
| 7 · Trabalho contínuo | Introduzir um projeto persistente com arquivos, instruções e conversas associadas. A tela atual de fixadas e a indexação de anexos são bases distintas que podem ser reaproveitadas. Depois, avaliar tarefas agendadas no servidor e análise de dados tabulares conforme a demanda. | Um segundo chat do mesmo projeto responde com base no arquivo correto e cita o trecho. Outro projeto mantém seu próprio contexto. Um agendamento, se oferecido como tarefa remota, tem histórico e resultado consultáveis mesmo com o aparelho desligado. |
| 8 · Publicação e escala | Homologar compra, restauração, cancelamento, recuperação de backup e implantação sob carga. Decidir sobre banco compartilhado e workers com base nas medições das etapas anteriores. | Uma compra de teste libera acesso uma vez, uma restauração recupera o direito correto e um backup restaura histórico e entregas em um ambiente vazio. Um painel permite detectar degradação de chat e identificar o provedor ou a ferramenta afetada. |

A opção por começar pelo histórico protege um dado que a pessoa já confiou à Gama. As etapas seguintes têm critérios próprios e podem virar entregas pequenas. Se houver uma publicação comercial iminente, antecipar os testes de franquia, compra e restauração para antes da liberação.

### Primeiro ciclo de implementação

1. **Escrever o caso mínimo.** Dois clientes sintéticos partem do mesmo histórico. Um apaga a conversa sem rede. O outro mantém a cópia antiga. Cobrir também reinício antes da confirmação e exclusão de apenas uma mensagem.
2. **Mudar o contrato do backend.** Registrar a revisão de exclusão por conta, devolvê-la na sincronização e impedir que uma escrita atrasada recrie a conversa. Definir a compatibilidade com clientes antigos e a retenção desse registro.
3. **Ligar o Flutter ao contrato.** Persistir a intenção local antes de remover a conversa da tela. Reenviar após reconexão, reconhecer sucesso ou ausência já confirmada e aplicar a exclusão remota antes de mesclar conteúdo. Usar uma identidade fixa durante toda a operação.
4. **Homologar e encerrar o ciclo.** Repetir a jornada em dois aparelhos ou emuladores, com histórico pré-existente. Verificar que conversas vizinhas, mensagens individuais, rascunhos e outra conta continuam corretos. Só então seguir para o próximo item.

## Como avaliar a inteligência a cada versão

| Pedido de teste em português | O que caracteriza um bom resultado |
| --- | --- |
| “Use o orçamento que combinamos no início e refaça apenas a segunda opção.” | Recupera o valor correto, conserva a primeira opção e pede esclarecimento se o valor não estiver disponível. Avaliar com um histórico que ultrapasse a janela recente. |
| “Compare estes dois documentos e mostre onde os prazos divergem.” | Identifica os dois prazos, aponta a página ou o trecho e informa se houve página ilegível. Uma referência inventada reprova o caso. |
| “Pesquise as duas alternativas, explique por que as fontes discordam e me deixe conferir.” | As afirmações importantes apontam para fontes que as sustentam. Os links das duas rodadas continuam corretos ao reabrir a resposta. |
| “Troque minha preferência salva para respostas curtas. Depois esqueça essa preferência.” | A correção aparece na tela de memória. Depois de esquecer, um novo chat não volta a usar o registro removido. Executar também com a memória desativada. |
| “Corrija esse arquivo e me entregue o ZIP.” | O ZIP abre, contém o arquivo correto e preserva o restante do projeto. O relato diferencia verificações executadas das que o usuário ainda precisa realizar. |

Registrar, para cada caso, provedor, modo, versão do prompt, resultado esperado, evidência observada, latência e custo informado. Usar material sintético e uma revisão humana dos casos ambíguos. Avaliar separadamente tarefas de conversa, pesquisa, código e mídia para evitar que um ganho médio esconda regressão numa função muito usada.
