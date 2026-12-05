# Gama · instalar e testar

O app Flutter se conecta à API FastAPI. A instalação Docker padrão executa a API e o Ollama em serviços separados e baixa `qwen2.5:1.5b`. O Ollama só fica acessível na rede do Compose. Os volumes `gama_data` e `ollama_data` guardam os dados da API e os modelos entre reinícios.

## 1. Configurar o servidor

Use Docker com o plugin Compose e execute os comandos na pasta que contém `pubspec.yaml`. Em uma instalação nova, copie o exemplo para `.env`. Se já existe um `.env`, incorpore nele apenas as variáveis necessárias.

```powershell
Copy-Item .env.example .env
```

No Linux, use `cp .env.example .env`. Edite o arquivo da raiz. O arquivo `backend/.env.example` documenta opções adicionais da API executada fora do Compose. O Compose repassa as variáveis declaradas em `services.api.environment`. [Documentação de interpolação do Compose](https://docs.docker.com/compose/how-tos/environment-variables/variable-interpolation/)

| Instalação | O que preencher |
| --- | --- |
| Windows | No projeto do Google Cloud, crie um cliente OAuth do tipo aplicativo para computador. Copie seu ID para `GOOGLE_DESKTOP_CLIENT_ID` e `GOOGLE_OAUTH_CLIENT_IDS`. Coloque o segredo em `GOOGLE_DESKTOP_CLIENT_SECRET` somente no servidor. |
| Android | Configure o cliente Android com o pacote `com.example.gama` e o SHA-1 do certificado que assina o app testado. Crie um cliente OAuth do tipo Web no mesmo projeto. Coloque o ID **Web** em `GOOGLE_OAUTH_CLIENT_IDS` e o ID **Android** em `GOOGLE_OAUTH_AUTHORIZED_PARTY_IDS`. Para instalação pela loja, use o certificado de assinatura do app do Google Play. |
| Windows e Android | Liste os IDs Web e Desktop em `GOOGLE_OAUTH_CLIENT_IDS`, separados por vírgula. Inclua os clientes nativos autorizados em `GOOGLE_OAUTH_AUTHORIZED_PARTY_IDS`. Se a tela de consentimento estiver em modo de teste, habilite a conta Google que fará a homologação. |

Use `GAMA_REQUIRE_AUTH=1`. O exemplo ativa `GAMA_PRODUCTION_MODE=1` para que a API indique logo na inicialização quando faltam os IDs. Em homologação com domínio, configure `APP_URL` com a origem HTTPS pública da API e encaminhe o tráfego do proxy para a porta 8000. Restrinja o acesso direto à porta 8000 ao proxy ou à rede de teste. Guarde o `.env` fora do controle de versão.

## 2. Subir o serviço e conferir o modelo

```sh
docker compose config --quiet
docker compose up -d --build
docker compose ps -a
docker compose logs --tail=40 model-init api
docker compose exec ollama ollama list
```

Na primeira execução, aguarde o download do modelo. O estado esperado é `model-init` encerrado com código 0, a API saudável e o modelo configurado na lista. Para usar outro modelo local, defina `OLLAMA_DEFAULT_MODEL` no `.env` e repita `docker compose up -d`. O servidor e o inicializador usam a mesma versão do Ollama, 0.40.21. Se a sua instalação usa outra versão homologada, informe a tag em `OLLAMA_VERSION` antes de recriar os serviços.

```sh
curl http://127.0.0.1:8000/health
curl http://127.0.0.1:8000/ready
```

No Windows PowerShell, use `curl.exe`. A primeira rota retorna `{"status":"ok"}` quando a API atende. A segunda retorna `{"status":"ready"}` quando o armazenamento está pronto. A mensagem no passo 4 confirma a inferência. O primeiro pedido pode demorar enquanto o Ollama carrega o modelo.

**Se você usa OpenRouter**, defina `LLM_PROVIDER=openrouter` e `OPENROUTER_API_KEY` no ambiente da API. Em uma instalação Compose nova, execute `docker compose up -d --no-deps --build api` para subir apenas a API. Em Railway, as variáveis são definidas no serviço do backend. Mantenha o volume de dados já usado por essa instalação.

## 3. Conectar o app

Use Flutter 3.47.2 e execute `flutter pub get --enforce-lockfile` na raiz. Substitua os IDs dos exemplos pelos IDs públicos do seu projeto Google.

**Windows, com o servidor no mesmo PC**

```powershell
flutter run -d windows --dart-define=GAMA_API_BASE_URL=http://127.0.0.1:8000 --dart-define=GOOGLE_DESKTOP_CLIENT_ID=SEU_ID_DESKTOP
```

**Android, usando uma API de homologação com HTTPS**

```powershell
flutter devices
flutter run -d ID_DO_DISPOSITIVO --dart-define=GAMA_API_BASE_URL=https://api.seudominio.com --dart-define=GOOGLE_SERVER_CLIENT_ID=SEU_ID_WEB
```

Para gerar o APK assinado, prepare `android/key.properties` e o keystore conforme `android/key.properties.example`, depois execute:

```powershell
flutter build apk --release --dart-define=GAMA_API_BASE_URL=https://api.seudominio.com --dart-define=GOOGLE_SERVER_CLIENT_ID=SEU_ID_WEB
```

Informe a URL sem barra final. Em uma instalação nova, omitir `GAMA_API_BASE_URL` usa o servidor oficial já configurado no projeto. Se o app já tem outro endereço salvo, a preferência local tem prioridade. Em Ajustes → Aparência, ative **Mostrar detalhes técnicos**, abra **Conexão com a API** e salve o endereço desejado. Se o seu backend usa `GAMA_API_KEY`, passe também `--dart-define=GAMA_API_KEY=VALOR_CONFIGURADO` no build ou no run. O segredo OAuth Desktop fica no backend.

## 4. Homologar login e primeira resposta

1. Abra o app e entre com uma conta Google de teste. Confira a conta exibida.
2. Inicie uma conversa no modo **Conversar** e envie “Responda em português: quanto é dois mais dois?”.
3. Confira que o texto chega, a geração termina e a resposta informa quatro. Reabra a conversa pelo histórico.
4. Se o login falhar, confira os tipos dos IDs, o certificado Android ou o segredo Desktop e a URL da instância. Se a API estiver pronta e o chat falhar, confira `docker compose logs --tail=60 api` e `docker compose exec ollama ollama list`.

## 5. Repetir as verificações automatizadas

**Flutter**, na raiz do projeto:

```powershell
flutter pub get --enforce-lockfile
flutter analyze --no-pub
flutter test --no-pub
```

**Backend no Windows.** Na raiz do projeto, execute `py -3.12 --version` no PowerShell. Se aparecer `No suitable Python runtime found`, instale a versão com `pymanager install 3.12` e repita a verificação. Se o comando `pymanager` estiver ausente, instale o Python Install Manager pelo [site do Python](https://www.python.org/downloads/windows/).

Quando o terminal mostrar `Python 3.12.x`, execute uma linha por vez. Se já estiver na pasta `backend`, comece pela segunda linha.

```powershell
cd backend
py -3.12 -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements-dev.txt
.\.venv\Scripts\python.exe -m compileall -q app scripts
.\.venv\Scripts\python.exe -m pytest -q
```

No Linux, crie o ambiente com `python3.12 -m venv .venv` e use `.venv/bin/python` nos três comandos seguintes.

O workflow **Validação da Gama** roda o backend com Linux/Python 3.12, o Flutter em Linux e Windows e a inicialização da API em Compose. Ao executá-lo manualmente pelo GitHub Actions, ele também baixa o modelo e envia uma mensagem a `/chat` em um processo de teste separado, com dados temporários e identidade simulada. O passo 4 verifica a entrada pelo Google com uma conta real.
