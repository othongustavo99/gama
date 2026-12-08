import asyncio
import importlib
import json
from unittest.mock import AsyncMock

import pytest
from fastapi import HTTPException

from app.core import commercial_plans
from app.models import ChatMessage, ChatRequest
from app.routes.jobs import attempt_detail

route = importlib.import_module("app.routes.chat")
owner = "google_email_generation@example.test"


@pytest.mark.asyncio
@pytest.mark.parametrize("first_attempt", [None, "attempt-one"])
async def test_replay_and_regeneration_share_a_message_but_only_charge_new_attempts(
    monkeypatch, tmp_path, first_attempt
):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    monkeypatch.setenv("GAMA_REQUIRE_AUTH", "1")
    monkeypatch.setenv("GAMA_COMMERCIAL_ENFORCEMENT", "1")
    monkeypatch.setattr(route.app_settings, "AGENT_TOOLS_ENABLED", False)
    monkeypatch.setattr(route.gama, "build_messages", AsyncMock(return_value=(
        [{"role": "user", "content": "Oi"}], None, None, []
    )))
    monkeypatch.setattr(route, "schedule_summary_refresh", lambda *a, **kw: None)
    calls = []

    async def stream(*, model, messages):
        calls.append(model)
        yield json.dumps({"message": {"role": "assistant", "content": f"Versão {len(calls)}"}, "done": True}) + "\n"

    monkeypatch.setattr(route.llm, "stream_chat", stream)
    first = ChatRequest(model="chat-test", chat_mode="conversar", assistant_message_id="reply-id",
                        generation_attempt_id=first_attempt, conversation_id="conversation",
                        assistant_created_at="2026-01-01T10:00:00Z", messages=[ChatMessage(role="user", content="Oi")],
                        auto_memory=False, plugins={"web_search": False, "memory": False})
    response = await route.chat(first, user_id=owner)
    with pytest.raises(HTTPException) as simultaneous:
        await route.chat(first, user_id=owner)
    assert simultaneous.value.status_code == 409
    chunks = [chunk async for chunk in response.body_iterator]
    assert any(json.loads(line).get("done") for chunk in chunks for line in chunk.splitlines())
    with pytest.raises(HTTPException) as replay:
        await route.chat(first, user_id=owner)
    assert replay.value.status_code == 409
    assert len(calls) == commercial_plans.account_snapshot(owner)["usage_today"]["chat"] == 1
    if first_attempt:
        first_result = await attempt_detail(first_attempt, owner)
        assert first_result["job"]["status"] == "completed"
        assert first_result["result"]["content"] == "Versão 1"

    next_request = first.model_copy(update={"generation_attempt_id": "attempt-two"})
    next_response = await route.chat(next_request, user_id=owner)
    chunks = [chunk async for chunk in next_response.body_iterator]
    assert any(json.loads(line).get("done") for chunk in chunks for line in chunk.splitlines())
    latest = await attempt_detail("attempt-two", owner)
    assert latest["result"]["content"] == "Versão 2"
    assert latest["result"]["generationAttemptId"] == "attempt-two"
    if first_attempt:
        assert latest["result"]["variants"] == ["Versão 1", "Versão 2"]
        assert (await attempt_detail(first_attempt, owner))["result"] is None
    with pytest.raises(HTTPException) as other:
        await attempt_detail("attempt-two", "another-account")
    assert other.value.status_code == 404
    assert len(calls) == commercial_plans.account_snapshot(owner)["usage_today"]["chat"] == 2


@pytest.mark.asyncio
async def test_late_cancel_cannot_stop_new_attempt(monkeypatch, tmp_path):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    monkeypatch.setenv("GAMA_REQUIRE_AUTH", "1")
    monkeypatch.setenv("GAMA_COMMERCIAL_ENFORCEMENT", "1")
    monkeypatch.setattr(route.app_settings, "AGENT_TOOLS_ENABLED", False)
    monkeypatch.setattr(route.gama, "build_messages", AsyncMock(return_value=(
        [{"role": "user", "content": "Oi"}], None, None, []
    )))
    started = asyncio.Event()
    stopped = asyncio.Event()

    async def stream(*, model, messages):
        started.set()
        try:
            yield json.dumps({"message": {"role": "assistant", "content": "Oi"}, "done": False}) + "\n"
            await asyncio.Event().wait()
        finally:
            stopped.set()

    monkeypatch.setattr(route.llm, "stream_chat", stream)
    request = ChatRequest(model="chat-test", assistant_message_id="reply", generation_attempt_id="new",
                          messages=[ChatMessage(role="user", content="Oi")], auto_memory=False,
                          plugins={"web_search": False, "memory": False})
    response = await route.chat(request, user_id=owner)

    async def consume():
        return [chunk async for chunk in response.body_iterator]

    consumer = asyncio.create_task(consume())
    try:
        await asyncio.wait_for(started.wait(), 5)
        assert (await attempt_detail("new", owner))["job"]["status"] == "running"
        assert await route.cancel_chat_generation("reply", owner, "old") == {"ok": False}
        assert await route.cancel_chat_generation("reply", "other", "new") == {"ok": False}
        assert not stopped.is_set()
        assert await route.cancel_chat_generation("reply", owner, "new") == {"ok": True}
        await asyncio.wait_for(consumer, 5)
        assert stopped.is_set()
        assert route.long_jobs.list_jobs(owner)[0]["status"] == "cancelled"
        cancelled = await attempt_detail("new", owner)
        assert cancelled["job"]["status"] == "cancelled"
        assert cancelled["result"] is None
        assert commercial_plans.account_snapshot(owner)["usage_today"]["chat"] == 1
    finally:
        if not consumer.done():
            await route.cancel_chat_generation("reply", owner, "new")
            consumer.cancel()
        await asyncio.gather(consumer, return_exceptions=True)
