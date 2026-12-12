import json
from types import SimpleNamespace

import pytest

from scripts.chat_quality_cases import CASES, initial_history
from scripts.evaluate_chat import comparison, fingerprint, measure, run_cases, source_coverage, sources_for


def test_suite_has_distinct_cases_and_evidence_for_review():
    assert len(CASES) == len({c["id"] for c in CASES}) == 30
    assert all(c["turns"] and c["criteria"] for c in CASES)
    assert all(1 < n <= len(c["turns"]) for c in CASES for n in c.get("fresh", []))
    assert len(initial_history(next(c for c in CASES if c.get("long_history")))) > 48
    assert sources_for("Teatro Orvalho") == []
    assert len(sources_for("Linha Coral e Linha Jade")) == 2
    assert len(fingerprint()) == 64


@pytest.mark.asyncio
async def test_all_cases_record_real_turn_order_with_a_simulated_route(tmp_path, monkeypatch):
    import importlib

    route = importlib.import_module("app.routes.chat")
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    calls = {}

    async def chat(request, user_id):
        calls.setdefault(user_id, []).append(request)

        async def stream():
            yield json.dumps({"message": {"content": "42"}, "done": True}) + "\n"
        return SimpleNamespace(body_iterator=stream())

    monkeypatch.setattr(route, "chat", chat)
    report = {"results": []}
    args = SimpleNamespace(model="simulado", timeout=30, out=tmp_path / "report.json")
    await run_cases(args, CASES, report)
    assert json.loads(args.out.read_text("utf-8")) == report
    assert len(calls) == 30
    for item, requests, row in zip(CASES, calls.values(), report["results"], strict=True):
        assert [t["prompt"] for t in row["turns"]] == item["turns"]
        assert row["verdict"] == (("passou" if item["exact"] == "42" else "falhou")
                                  if "exact" in item else "pendente")
        for i in range(1, len(requests)):
            restarted = i + 1 in item.get("fresh", [])
            assert (requests[i].conversation_id != requests[i - 1].conversation_id) == restarted
            assert (len(requests[i].messages) == 1) == restarted


@pytest.mark.asyncio
@pytest.mark.parametrize("end,error", [({"done": True}, False), ({}, True), ({"error": "falhou", "done": True}, True)])
async def test_measure_requires_text_and_explicit_completion(end, error):
    async def stream():
        for event in [{"gama_meta": {"phase": "thinking"}}, {"message": {"content": "42"}}, end]:
            yield json.dumps(event) + "\n"

    async def chat(request, user_id):
        return SimpleNamespace(body_iterator=stream())

    row = await measure(chat, SimpleNamespace(messages=[SimpleNamespace(content="Pergunta")]), "eval", [])
    assert row["response"] == "42" and bool(row["error"]) == error
    assert 0 <= row["ttft_ms"] <= row["elapsed_ms"]
    assert row["events"] == [{"phase": "thinking"}]


def test_compare_requires_paired_finished_runs_and_preserves_unknown_cost():
    row = {"id": "a", "verdict": "pendente", "turns": [{"ttft_ms": 25}], "cost_usd": None}
    base = {"format": 1, "suite": "v", "results": [row], "planned": ["a"], "label": "base", "model": "m"}
    out = comparison(base, base)
    assert "0 avaliados de 1" in out and "custo por aprovado: indisponível" in out
    for change in [{"suite": "diferente"}, {"planned": ["b"]}, {"results": []}]:
        with pytest.raises(ValueError):
            comparison(base, {**base, **change})


def test_comparison_detects_sources_lost_after_second_search():
    a, b = sources_for("Linha Coral e Linha Jade")
    turn = {"trace": [{"search": "Coral", "urls": [a["url"]]},
                      {"search": "Jade", "urls": [b["url"]]}],
            "events": [{"sources": [a]}, {"sources": [b]}]}
    row = {"id": "pesquisa-01", "turns": [turn]}
    assert "1/2 URLs" in source_coverage(row)
    turn["events"].append({"sources": [a, b]})
    assert "2/2 URLs" in source_coverage(row)
    turn["events"].append({"sources": []})
    assert "0/2 URLs" in source_coverage(row)
