import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from uuid import uuid4

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from app.core.conversations import ConversationDeleted, ConversationStore
from app.core.identity import current_user_id
from app.routes.conversations import router


def test_two_clients_old_snapshots_and_late_messages(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    owner = uuid4().hex
    app = FastAPI()
    app.include_router(router)
    app.dependency_overrides[current_user_id] = lambda: owner
    message = {"id": "m", "role": "user", "content": "Texto antigo"}
    snapshot = {"id": "a", "messages": [message]}
    with TestClient(app) as first, TestClient(app) as second:
        assert first.put("/conversations/a", json=snapshot).status_code == 200
        assert first.put("/conversations/b", json={"id": "b"}).status_code == 200
        known = second.post("/conversations/sync/pull", json={}).json()["revisions"]
        for _ in range(2):
            assert first.delete("/conversations/a").json()["deletedConversationId"] == "a"
        delta = second.post("/conversations/sync/pull", json={"known": known}).json()
        assert delta["deletedConversationIds"] == ["a"]
        assert delta["conversations"] == []
        assert second.put("/conversations/a", json=snapshot).status_code == 410
        assert second.put("/conversations/a/messages/m", json=message).status_code == 410
        assert second.get("/conversations/a").status_code == 404
        assert second.get("/conversations/b").status_code == 200
        assert ConversationStore(owner).deleted_ids() == {"a"}
        owner = uuid4().hex
        assert second.get("/conversations/sync/deletions").json()["deletedConversationIds"] == []
        assert second.put("/conversations/a", json=snapshot).status_code == 200


def test_delete_before_first_upload_and_bulk_clear(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    store = ConversationStore("offline")
    store.delete("never-uploaded")
    store.upsert({"id": "visible"})
    store.clear()
    # Uma migração parcial também não pode trazer conteúdo excluído de volta.
    store.path.write_text(json.dumps({"conversations": {"visible": {"id": "visible"}}}))
    recovered = ConversationStore("offline")
    assert recovered.list_conversations() == []
    for cid in ("never-uploaded", "visible"):
        with pytest.raises(ConversationDeleted):
            recovered.upsert({"id": cid})


def test_delete_wins_over_concurrent_writes(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    store = ConversationStore("race")
    def send(_):
        try:
            store.upsert({"id": "a"})
        except ConversationDeleted:
            pass
    with ThreadPoolExecutor(max_workers=4) as pool:
        writes = [pool.submit(send, i) for i in range(10)]
        store.delete("a")
        for job in writes:
            job.result()
    assert store.get("a") is None
    assert not store._conversation_path("a").exists()


def test_interrupted_cleanup_is_hidden_and_can_be_retried(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    store = ConversationStore("retry")
    store.upsert({"id": "target", "messages": []})
    with monkeypatch.context() as failures:
        def fail_unlink(*args, **kwargs):
            raise OSError("unavailable")
        failures.setattr(Path, "unlink", fail_unlink)
        with pytest.raises(OSError):
            store.delete("target")
    assert store.get("target") is None
    assert store.list_conversations() == []
    assert store._conversation_path("target").exists()
    assert store.delete("target")
    assert not store._conversation_path("target").exists()
