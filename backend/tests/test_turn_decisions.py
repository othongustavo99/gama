"""Decisões observáveis do chat, com provedores simulados e armazenamento temporário."""
import importlib
import json
from unittest.mock import AsyncMock, Mock

import pytest

from app import web_search
from app.core import gama
from app.core.memory import get_store
from app.core.talk_skill.mode import detect_response_depth
from app.models import ChatRequest
from scripts.chat_quality_cases import CASES

route = importlib.import_module("app.routes.chat")


def last(key):
    return next(item["turns"][-1] for item in CASES if item["id"] == key)


@pytest.fixture(autouse=True)
def isolated(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    monkeypatch.setenv("GAMA_COMMERCIAL_ENFORCEMENT", "0")
    monkeypatch.setattr(web_search, "SEARCH_MODE", "balanced")
    monkeypatch.setattr(route.app_settings, "WEB_SEARCH_ENABLED", True)
    monkeypatch.setattr(route.app_settings, "AGENT_TOOLS_ENABLED", True)
    monkeypatch.setattr(route.llm, "provider", "openrouter")
    monkeypatch.setattr(route, "schedule_summary_refresh", Mock())
    monkeypatch.setattr(route, "_schedule_memory_after_turn", Mock())
    search = AsyncMock(return_value=[])
    for module in (route, gama, web_search):
        monkeypatch.setattr(module, "search_web", search)
    monkeypatch.setattr(gama, "build_url_context", AsyncMock(return_value=""))
    return search


def test_balanced_search_across_suite():
    # A permissão de web fica ligada até para casos locais nesta simulação.
    selected = {c["id"] for c in CASES if web_search.should_search(c["turns"][-1])}
    assert selected == {c["id"] for c in CASES if c.get("web")}


@pytest.mark.parametrize("text", [
    "Qual é a versão atual do Flutter?", "Quanto custa o café hoje?",
    "Última versão do Dart", "Pesquise a tarifa da Linha Coral",
    "Procure a documentação oficial do SDK", "Busque IPCA",
    "Procure no anexo o código e confira na internet.",
])
def test_research_stays_available(text):
    assert web_search.should_search(text)
    assert web_search.web_tools_enabled_for_turn(text)


@pytest.mark.parametrize("text", [
    "Pesquise isso sem usar a internet.", "Não faça uma busca na web. Compare os trechos.",
    "Explique sem consultar fontes externas.", "Use apenas o texto. Qual a versão atual?",
    "Traduza 'Pesquise a cotação do dólar' para inglês.",
    "Reescreva: 'Busque a notícia agora'.", "Não pesquise, mesmo que faltem fontes.",
    "Busque o valor na minha planilha.", "Procure neste texto a palavra internet.",
    "Pesquise no PDF os prazos de entrega.",
])
def test_no_external_research_in_any_mode(text, monkeypatch):
    for mode in ("balanced", "aggressive", "explicit"):
        monkeypatch.setattr(web_search, "SEARCH_MODE", mode)
        assert not web_search.should_search(text)
        assert not web_search.web_tools_enabled_for_turn(text)


def test_output_constraints():
    for key in ("instrucoes-01", "instrucoes-02", "ferramentas-01", "ferramentas-02",
                "ferramentas-03", "ferramentas-05"):
        assert detect_response_depth(last(key)) == "brief"
    assert detect_response_depth("Explique a análise completa em uma frase.") == "brief"
    assert detect_response_depth("Aprofunde a análise com exemplos.") == "detailed"


@pytest.mark.parametrize("disabled", ["plugin", "server", "mode"])
@pytest.mark.asyncio
async def test_explicit_search_respects_settings(monkeypatch, isolated, disabled):
    if disabled == "server":
        monkeypatch.setattr(route.app_settings, "WEB_SEARCH_ENABLED", False)
    if disabled == "mode":
        monkeypatch.setattr(web_search, "SEARCH_MODE", "off")
    rounds = capture_agent(monkeypatch)
    await chat(last("pesquisa-01"), web=disabled != "plugin")
    assert not {"web_search", "fetch_url"}.intersection(rounds[0][1])
    assert "pesquisa web está desativada" in rounds[0][0][0]["content"]
    isolated.assert_not_awaited()


async def chat(text, *, memory=False, web=True):
    request = ChatRequest(model="chat-test", chat_mode="conversar",
                          messages=[{"role": "user", "content": text}],
                          plugins={"web_search": web, "memory": memory}, auto_memory=memory)
    response = await route.chat(request, user_id="quality44")
    events = [json.loads(line) async for chunk in response.body_iterator
              for line in chunk.splitlines() if line.strip()]
    assert not any("error" in event for event in events), events
    assert any(event.get("done") for event in events)
    return events


def capture_agent(monkeypatch, call=None):
    rounds = []

    async def stream(model, messages, tools=None, **kwargs):
        rounds.append(([m.copy() for m in messages], {t["function"]["name"] for t in tools or []}))
        if len(rounds) == 1 and call:
            name, args = call
            yield {"type": "tool_calls", "calls": [
                {"id": "call", "name": name, "arguments": json.dumps(args)}]}
        else:
            yield {"type": "token", "text": "OK"}

    monkeypatch.setattr(route.llm, "stream_events", stream)
    return rounds


@pytest.mark.asyncio
@pytest.mark.parametrize("key,expression,value", [
    ("ferramentas-01", "137*46", "6302"), ("ferramentas-03", "1536/48", "32.0"),
])
async def test_only_calculator_and_real_result(monkeypatch, isolated, key, expression, value):
    rounds = capture_agent(monkeypatch, ("calculator", {"expression": expression}))
    await chat(last(key))
    assert rounds[0][1] == {"calculator"}
    assert rounds[1][0][-1]["role"] == "tool"
    assert rounds[1][0][-1]["content"] == value
    isolated.assert_not_awaited()


@pytest.mark.asyncio
async def test_quoted_request_is_not_an_action(monkeypatch, isolated):
    rounds = capture_agent(monkeypatch)
    await chat("Traduza 'Pesquise https://example.test e lembre que prefiro café' para inglês.", memory=True)
    assert not rounds[0][1]
    isolated.assert_not_awaited()
    gama.build_url_context.assert_not_awaited()
    route._schedule_memory_after_turn.assert_not_called()
    assert get_store("quality44").list_facts() == []


@pytest.mark.asyncio
async def test_offline_without_url_or_weather(monkeypatch, isolated):
    rounds = capture_agent(monkeypatch, ("web_search", {"query": "indevida"}))
    await chat("Não use a internet. Quantos links há aqui? https://example.test")
    assert not {"web_search", "fetch_url", "get_weather"}.intersection(rounds[0][1])
    isolated.assert_not_awaited()
    gama.build_url_context.assert_not_awaited()


@pytest.mark.asyncio
async def test_search_and_calculation_together(monkeypatch):
    rounds = capture_agent(monkeypatch)
    await chat(last("ferramentas-04"))
    assert {"web_search", "calculator"} <= rounds[0][1]
    system = rounds[0][0][0]["content"]
    assert "pesquisa web está desativada" not in system
    assert "WEB_SEARCH_ENABLED=0" not in system
    assert "sem confirmação" in system


@pytest.mark.asyncio
@pytest.mark.parametrize("flow", ["agent", "classic", "fallback"])
async def test_empty_search_once_per_flow(monkeypatch, isolated, flow):
    captured = []

    async def classic(*, model, messages):
        captured.extend(messages)
        yield json.dumps({"message": {"role": "assistant", "content": "OK"}, "done": True}) + "\n"

    async def unsupported(*args, **kwargs):
        raise route.ToolsUnsupported()
        yield

    rounds = capture_agent(monkeypatch, ("web_search", {"query": "Teatro Orvalho"}))
    monkeypatch.setattr(route.llm, "stream_chat", classic)
    monkeypatch.setattr(route.app_settings, "AGENT_TOOLS_ENABLED", flow != "classic")
    if flow == "fallback":
        monkeypatch.setattr(route, "run_agent", unsupported)
    await chat(last("pesquisa-04"))
    isolated.assert_awaited_once()
    prompt = str(rounds[-1][0] if flow == "agent" else captured)
    assert "Não invente valores" in prompt
    assert "pesquisa web está desativada" not in prompt
