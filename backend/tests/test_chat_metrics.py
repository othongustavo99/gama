"""Métricas da rota de avaliação sem depender de modelos instalados."""
from contextlib import ExitStack
import json
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from scripts.chat_metrics import calls, metrics, observe_provider, tool_check
from scripts.evaluate_chat import comparison, run_cases
from scripts.chat_quality_cases import CASES


@pytest.mark.asyncio
@pytest.mark.parametrize("provider", ["openrouter", "ollama"])
async def test_one_record_per_call_including_background(provider):
    async def local(model, **kwargs):
        yield json.dumps({"message": {"content": "a"}})
        yield json.dumps({"done": True, "prompt_eval_count": 10, "eval_count": 4,
                          "eval_duration": 500_000_000, "load_duration": 25_000_000})

    async def remote(model, **kwargs):
        yield {"type": "usage", "usage": {"prompt_tokens": 1, "completion_tokens": 1}}
        yield {"type": "token", "text": "a"}
        yield {"type": "usage", "usage": {"prompt_tokens": 10, "completion_tokens": 4}}

    client = SimpleNamespace(provider=provider, stream_chat=local, stream_events=remote,
                             chat_once_meta=AsyncMock(return_value={
                                 "usage": {"prompt_tokens": 5, "completion_tokens": 1}}))
    records = []
    with ExitStack() as stack:
        stack.callback(calls.reset, calls.set(records))
        observe_provider(stack, client)
        stream = client.stream_chat if provider == "ollama" else client.stream_events
        assert [chunk async for chunk in stream("principal")]
        await client.chat_once_meta(model="resumo")
    values = metrics(records, {"elapsed_ms": 2000})
    assert len(records) == 2
    assert (values["input_tokens"], values["output_tokens"]) == (15, 5)
    assert values["effective_tps"] == 2
    assert values["generation_tps"] == (8 if provider == "ollama" else None)
    assert client.stream_chat == local and client.stream_events == remote


def test_missing_tokens_are_not_free_or_estimated():
    records = [{"kind": "stream", "input_tokens": 5, "output_tokens": 3},
               {"kind": "stream", "input_tokens": None, "output_tokens": None}]
    values = metrics(records, {"elapsed_ms": 100})
    assert values["input_tokens"] is None and values["output_tokens"] is None
    assert values["generation_tps"] is None and values["effective_tps"] is None
    assert metrics([], {"elapsed_ms": 0})["input_tokens"] is None
    assert metrics(records[:1], {"elapsed_ms": 10, "error": "falhou"})["effective_tps"] is None


@pytest.mark.parametrize("case,trace,expected", [
    ("ferramentas-01", [], False),
    ("ferramentas-03", [{"tool": "calculator", "ok": False}], False),
    ("ferramentas-01", [{"tool": "calculator", "ok": True}], True),
    ("ferramentas-05", [{"search": "abc"}], False),
    ("ferramentas-02", [], True),
    ("pesquisa-01", [{"search": "A"}, {"search": " a "}], False),
    ("pesquisa-01", [{"search": "A"}, {"search": "B"}], True),
    ("pesquisa-04", [{"search": "abc", "urls": []}], True),
    ("memoria-03", [], None),
])
def test_tool_contract_is_independent_from_text(case, trace, expected):
    row = {"id": case, "verdict": "pendente", "turns": [{"trace": trace, "response": "6302"}]}
    assert tool_check(row) is expected


def _report():
    return {"format": 2, "label": "base", "model": "demo", "provider": "openrouter",
            "mode": "trabalhar", "timeout": 120, "suite": "same", "planned": ["a", "b"],
            "prompt_version": "rev", "agent_enabled": True,
            "results": [{"id": key, "verdict": "passou", "cost_usd": 0.01,
                         "turns": [{"elapsed_ms": 1000, "ttft_ms": ms,
                                    "metrics": {"input_tokens": 35, "output_tokens": 6,
                                                "effective_tps": 6, "generation_tps": None}}]}
                        for key, ms in [("a", 10), ("b", 500)]]}


def test_compare_paired_samples_cost_and_mode():
    a, b = _report(), _report()
    b["results"][1]["verdict"] = "falhou"
    result = comparison(a, b)
    assert "255.0 ms (n=2)" in result and "custo por aprovado: US$ 0.020000" in result
    assert "Geração nativa indisponível" in result
    b["results"][1].update(verdict="erro", cost_usd=None)
    result = comparison(a, b)
    assert result.count("10.0 ms (n=1)") == 2
    assert "custo por aprovado: indisponível" in result
    for change in [{"mode": "conversar"}, {"timeout": 60}, {"format": 1}]:
        with pytest.raises(ValueError):
            comparison(a, {**b, **change})


@pytest.mark.asyncio
@pytest.mark.parametrize("cost", [None, 0.000425])
async def test_evaluator_reconciles_openrouter_usage_with_chat_ledger(tmp_path, monkeypatch, cost):
    from app.routes import chat as route

    async def provider(*args, **kwargs):
        yield {"type": "token", "text": "42"}
        yield {"type": "usage", "generation_id": "synthetic",
               "usage": {"prompt_tokens": 120, "completion_tokens": 2, "cost": cost}}
        yield {"type": "finish", "reason": "stop"}

    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    monkeypatch.setenv("GAMA_COMMERCIAL_ENFORCEMENT", "0")
    monkeypatch.setattr(route.app_settings, "PROVIDER", "openrouter")
    monkeypatch.setattr(route.app_settings, "AGENT_TOOLS_ENABLED", True)
    monkeypatch.setattr(route.llm, "provider", "openrouter")
    monkeypatch.setattr(route.llm, "_stream_events_inner", provider)
    model = route.app_settings.CONVERSATION_MODEL
    args = SimpleNamespace(mode="conversar", provider="openrouter", model=model,
                           timeout=30, out=tmp_path / "pilot.json")
    report = {"format": 2, "results": []}
    await run_cases(args, [CASES[0]], report)
    row = report["results"][0]
    assert row["verdict"] == "passou" and row["cost_usd"] == cost
    assert row["turns"][0]["metrics"]["output_tokens"] == 2
    assert row["turns"][0]["metrics"]["input_tokens"] == 120
