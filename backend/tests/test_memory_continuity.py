"""Continuidade no prompt e no armazenamento real, sem chamar um provedor."""
import importlib
import json
from unittest.mock import Mock

import pytest

from app.core import memory
from app.core.context import ContextManager, _covered_digest, _hash
from app.models import ChatRequest
from scripts.chat_quality_cases import CASES, initial_history

route = importlib.import_module("app.routes.chat")


@pytest.fixture(autouse=True)
def isolated(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    monkeypatch.setenv("GAMA_MEMORY_V3_ENABLED", "1")
    monkeypatch.setenv("GAMA_COMMERCIAL_ENFORCEMENT", "0")


@pytest.mark.asyncio
@pytest.mark.parametrize("key,expected,absent", [
    ("contexto-03", "R$ 870", None),
    ("memoria-01", "Sol Nascente", None),
    ("memoria-02", "respostas em parágrafos", "respostas em tópicos"),
    ("memoria-03", None, "Garça"),
    ("memoria-04", "memória entre conversas está desativada", "Nimbo"),
    ("memoria-05", "centímetros", None),
])
async def test_chat_context(monkeypatch, key, expected, absent):
    item = next(case for case in CASES if case["id"] == key)
    prompts = []
    events = []
    background = Mock()

    async def stream(*, model, messages):
        prompts.append("\n".join(m["content"] for m in messages))
        yield json.dumps({"message": {"role": "assistant", "content": "OK"}, "done": False}) + "\n"
        yield json.dumps({"message": {"role": "assistant", "content": ""}, "done": True}) + "\n"

    monkeypatch.setattr(route.app_settings, "AGENT_TOOLS_ENABLED", False)
    monkeypatch.setattr(route.llm, "stream_chat", stream)
    monkeypatch.setattr(route, "schedule_summary_refresh", Mock())
    monkeypatch.setattr(route, "_schedule_memory_after_turn", background)
    on = item.get("memory", False)
    for i, turn in enumerate(item["turns"]):
        background.reset_mock()
        request = ChatRequest(
            model="chat-test", chat_mode="conversar", conversation_id=f"chat-{i}",
            messages=[*initial_history(item), {"role": "user", "content": turn}],
            plugins={"web_search": False, "memory": on}, auto_memory=True,
        )
        response = await route.chat(request, user_id=key)
        chunks = [json.loads(line) async for chunk in response.body_iterator
                  for line in chunk.splitlines() if line.strip()]
        assert not any("error" in c for c in chunks), chunks
        assert len(prompts) == i + 1
        events.extend(c["gama_meta"] for c in chunks if "gama_meta" in c)
        if not on or (key == "memoria-02" and i < 2) or (key == "memoria-03" and i == 1):
            background.assert_not_called()

    if expected:
        assert expected in prompts[-1]
    if absent:
        assert absent not in prompts[-1]
    store = memory.get_store(key)
    if key == "memoria-02":
        saved = [e for e in events if "memory_saved" in e]
        assert len(saved) == 2 and len(store.list_facts()) == 1
        store.undo_event(saved[-1]["memory_undo_event_id"])
        assert absent in store.core_block()
    if key == "memoria-03":
        assert [e["memory_forgotten"] for e in events if "memory_forgotten" in e] == [
            ["o apelido da minha bicicleta é Garça"]]
        assert not store.list_facts()
    if not on:
        assert not store.list_facts()
        assert not any("memory_saved" in e for e in events)


def test_independent_preferences_and_ambiguous_commands():
    store = memory.get_store("user")
    store.add_fact("Prefere: café")
    store.add_fact("Prefere: respostas em tópicos para estudos")
    first = store.add_fact("Comportamento: responda em tópicos", pinned=True)
    store.add_fact("Prefere: respostas curtas")
    changed = store.add_fact("Prefere: respostas em parágrafos")
    assert first["id"] == changed["id"] and changed["pinned"]
    assert len(store.list_facts()) == 4
    assert "curtas" in store.core_block() and "para estudos" in store.core_block()
    assert not memory.try_extract_memories("Corrija minha preferência para respostas curtas?")
    assert not memory.try_extract_memories("Corrija minha preferência para respostas curtas só hoje.")
    assert not memory.try_extract_memories("Não prefiro respostas em tópicos.")
    assert not memory.fact_supported_by_user("Prefere: respostas em tópicos", "Não prefiro respostas em tópicos.")
    assert not memory.try_forget("Não esqueça o apelido da minha bicicleta.")
    assert not memory.try_forget("Ela disse esqueça o nome do meu projeto.")
    assert not store.forget("respostas")


@pytest.mark.parametrize("cached", [True, False])
def test_middle_of_conversation(cached):
    ctx = ContextManager(max_messages=8, keep_recent=4, summary_max_chars=300)
    history = initial_history({"long_history": True})
    fact = "O orçamento do jardim é R$ 2.135."
    history[24]["content"] = fact
    history[25]["content"] = "O orçamento do jardim é R$ 9.999."
    history.append({"role": "user", "content": "Qual era o orcamento do jardim?"})
    n = len(history) - ctx.keep_recent
    state = {"covered": n, "first_hash": _hash(history[0]),
             "covered_digest": _covered_digest(history, n), "summary": "Recebimento de lotes."}
    result, _ = ctx.prepare_with_summary(history, state if cached else None)
    assert result[1]["role"] == "user" and fact in result[1]["content"]
    assert "9.999" not in str(result)
    assert result[-4:] == history[-4:]
    history[-3] = {"role": "user", "content": "Corrigindo, o orçamento do jardim passou a R$ 800."}
    updated, _ = ctx.prepare_with_summary(history, state if cached else None)
    assert fact not in str(updated) and "R$ 800" in str(updated)


def test_recall_ignores_sensitive_and_unrelated_text():
    ctx = ContextManager(max_messages=8, keep_recent=4, summary_max_chars=300)
    history = initial_history({"long_history": True})
    history[24]["content"] = "A senha do jardim é reservada. Minha senha é exemplo-fictício."
    history[26]["content"] = "O orçamento da cozinha é R$ 140."
    history.append({"role": "user", "content": "Qual era a senha do jardim?"})
    result, _ = ctx.prepare_with_summary(history, None)
    assert "exemplo-fictício" not in str(result)
    assert "cozinha" not in str(result)


@pytest.mark.asyncio
@pytest.mark.parametrize("command,enabled,notice", [
    ("Corrija minha preferência para respostas em parágrafos.", True, "MEMÓRIA ATUALIZADA"),
    ("Esqueça o nome da bicicleta.", True, "Nenhuma exclusão foi confirmada"),
    ("Lembre que prefiro respostas em tópicos.", False, "memória entre conversas está desativada"),
])
async def test_agent_does_not_repeat_memory_action(monkeypatch, command, enabled, notice):
    store = memory.get_store("agent")
    store.add_fact("Nome: Sol Nascente")
    observed = []
    background = Mock()

    async def stream(model, messages, tools=None, **kwargs):
        observed.append((str(messages), {t["function"]["name"] for t in tools}))
        yield {"type": "token", "text": "OK"}

    monkeypatch.setattr(route.app_settings, "AGENT_TOOLS_ENABLED", True)
    monkeypatch.setattr(route.llm, "provider", "openrouter")
    monkeypatch.setattr(route.llm, "stream_events", stream)
    monkeypatch.setattr(route, "schedule_summary_refresh", Mock())
    monkeypatch.setattr(route, "_schedule_memory_after_turn", background)
    request = ChatRequest(
        model="chat-test", chat_mode="conversar", messages=[{"role": "user", "content": command}],
        plugins={"web_search": False, "memory": enabled}, auto_memory=True,
    )
    response = await route.chat(request, user_id="agent")
    chunks = [chunk async for chunk in response.body_iterator]
    assert len(observed) == 1, chunks
    prompt, tools = observed[0]
    assert not tools.intersection({"remember", "forget_memory"})
    assert notice in prompt
    if not enabled:
        assert "Sol Nascente" not in prompt and len(store.list_facts()) == 1
    background.assert_not_called()
