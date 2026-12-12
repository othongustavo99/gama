import importlib
import json
from unittest.mock import AsyncMock

import pytest

from app.core.chat_sources import add_sources
from app.models import ChatRequest
from app.routes.jobs import attempt_detail
from scripts.chat_quality_cases import CASES
from scripts.evaluate_chat import sources_for

route = importlib.import_module("app.routes.chat")


def test_normalization_preserves_distinct_documents_and_the_first_link():
    links = ["https://EXAMPLE.test:443/A?utm_source=teste&id=1",
             "https://example.test/A?id=1", "https://example.test/a?id=1",
             "https://example.test/A?id=2", "https://example.test/A?id=1#detalhes",
             "https://[malformada", "file:///arquivo"]
    known = []
    current = add_sources(known, [{"url": url} for url in links])
    assert [r["url"] for r in current] == [links[i] for i in (0, 2, 3, 4)]
    assert add_sources(known, [{"url": links[1]}])[0]["source_id"] == 1
    repeated = add_sources(known, [{"url": links[1], "snippet": "nova evidência"}])
    assert repeated[0]["source_id"] == 1 and repeated[0]["snippet"] == "nova evidência"
    assert add_sources(known, []) == []
    assert len(known) == 4


def test_large_sources_fit_history_without_partial_urls():
    known = []
    links = [f"https://example.test/{i}?" + "q" * 3000 for i in range(120)]
    add_sources(known, [{"url": url, "snippet": "a" * 900} for url in links])
    assert 0 < len(known) < len(links)
    assert [s["url"] for s in known] == links[:len(known)]
    assert len(json.dumps(known, ensure_ascii=False)) <= 100_000


@pytest.mark.asyncio
async def test_two_searches_from_evaluation_survive_stream_and_recovery(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    monkeypatch.setenv("GAMA_COMMERCIAL_ENFORCEMENT", "0")
    monkeypatch.setattr(route.app_settings, "AGENT_TOOLS_ENABLED", True)
    monkeypatch.setattr(route.app_settings, "MAX_TOOL_ROUNDS", 4)
    monkeypatch.setattr(route.app_settings, "MAX_TOOL_CALLS", 4)
    monkeypatch.setattr(route.llm, "provider", "openrouter")
    monkeypatch.setattr(route, "web_tools_enabled_for_turn", lambda text: True)
    monkeypatch.setattr(route, "schedule_summary_refresh", lambda *args, **kwargs: None)
    question = next(c for c in CASES if c["id"] == "pesquisa-01")["turns"][0]
    messages = [{"role": "user", "content": question}]
    monkeypatch.setattr(route.gama, "build_messages", AsyncMock(return_value=(messages, None, None, [])))
    queries = ["Linha Coral", "Linha Jade", "Sem resultado"]
    tool_messages = []

    async def search(query, *, max_results):
        return sources_for(query)

    async def stream(model, msgs, **kwargs):
        tools = [m["content"] for m in msgs if m["role"] == "tool"]
        if len(tools) < len(queries):
            yield {"type": "tool_calls", "calls": [{
                "id": str(len(tools)), "name": "web_search",
                "arguments": json.dumps({"query": queries[len(tools)]}),
            }]}
        else:
            tool_messages.extend(tools)
            yield {"type": "token", "text": "Coral R$ 8 [1], Jade R$ 11 [2]."}

    monkeypatch.setattr(importlib.import_module("app.web_search"), "search_web", search)
    monkeypatch.setattr(route.llm, "stream_events", stream)
    request = ChatRequest(model="chat-test", chat_mode="conversar", messages=messages,
                          assistant_message_id="reply", generation_attempt_id="attempt",
                          assistant_created_at="2026-12-12T12:00:00Z", conversation_id="chat",
                          auto_memory=False, plugins={"web_search": True})
    response = await route.chat(request, user_id="eval_sources")
    events = [json.loads(line) async for chunk in response.body_iterator for line in chunk.splitlines()]
    snapshots = [e["gama_meta"]["sources"] for e in events if "sources" in e.get("gama_meta", {})]
    assert [len(s) for s in snapshots] == [1, 2, 2]
    assert "[1] Linha Coral" in tool_messages[0] and "[2] Linha Jade" in tool_messages[1]
    assert "Linha Coral" not in tool_messages[1]
    assert [s["source_id"] for s in snapshots[-1]] == [1, 2]
    assert [s["url"] for s in snapshots[-1]] == [s["url"] for s in sources_for(question)]
    result = await attempt_detail("attempt", "eval_sources")
    assert json.loads(result["result"]["sourcesJson"]) == snapshots[-1]
    assert result["result"]["content"] == "Coral R$ 8 [1], Jade R$ 11 [2]."


@pytest.mark.asyncio
async def test_model_without_tools_also_delivers_numbered_sources(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    monkeypatch.setenv("GAMA_COMMERCIAL_ENFORCEMENT", "0")
    monkeypatch.setattr(route.app_settings, "AGENT_TOOLS_ENABLED", True)
    monkeypatch.setattr(route.llm, "provider", "openrouter")
    monkeypatch.setattr(route, "schedule_summary_refresh", lambda *args, **kwargs: None)
    monkeypatch.setattr(route, "should_search", lambda text: True)
    monkeypatch.setattr(route, "search_web", AsyncMock(return_value=sources_for("Linha Jade")))
    monkeypatch.setattr(importlib.import_module("app.web_search"), "_format_results",
                        lambda sources, query: sources[0]["url"])
    messages = [{"role": "user", "content": "Pesquise a tarifa da Linha Jade."}]
    monkeypatch.setattr(route.gama, "build_messages", AsyncMock(return_value=(messages, None, None, [])))

    async def unsupported(*args, **kwargs):
        raise route.ToolsUnsupported()
        yield

    async def classic(*, model, messages):
        yield json.dumps({"message": {"role": "assistant", "content": "R$ 11 [1]"}, "done": True}) + "\n"

    monkeypatch.setattr(route, "run_agent", unsupported)
    monkeypatch.setattr(route.llm, "stream_chat", classic)
    response = await route.chat(ChatRequest(model="chat-test", messages=messages, auto_memory=False),
                                user_id="eval_fallback")
    events = [json.loads(line) async for chunk in response.body_iterator for line in chunk.splitlines()]
    snapshots = [e["gama_meta"]["sources"] for e in events if "sources" in e.get("gama_meta", {})]
    assert snapshots == [[{**sources_for("Linha Jade")[0], "source_id": 1}]]
