from fastapi import FastAPI
from fastapi.testclient import TestClient
import pytest

from app.core.conversations import ConversationStore
from app.core.identity import current_user_id
from app.routes.conversations import router


def test_message_and_bulk_routes_keep_metadata_with_retained_variants(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    app = FastAPI()
    app.include_router(router)
    app.dependency_overrides[current_user_id] = lambda: "variant-test"
    texts = [f"resposta {i}" for i in range(15)]
    snapshots = [{"sourcesJson": f'[{i}]', "isTruncated": i == 2} for i in range(15)]
    msg = {"id": "reply", "role": "assistant", "content": texts[2], "variants": texts,
           "selectedVariantIndex": 2, "variantMetadata": snapshots, **snapshots[2]}
    with TestClient(app) as client:
        assert client.put("/conversations/c/messages/reply", json=msg).status_code == 200
        received = client.get("/conversations/c").json()["messages"][0]
        assert received["variants"] == [texts[2], *texts[-11:]]
        assert received["selectedVariantIndex"] == 0
        assert received["variantMetadata"][0] == snapshots[2]
        assert [v["sourcesJson"] for v in received["variantMetadata"][1:]] == [
            v["sourcesJson"] for v in snapshots[-11:]]
        # Um app legado alterna o texto mas envia as fontes da seleção anterior.
        received.pop("variantMetadata")
        received.update(content=texts[-1], selectedVariantIndex=11)
        response = client.put("/conversations/c", json={"id": "c", "messages": [received]})
        assert response.status_code == 200
        saved = response.json()["conversation"]["messages"][0]
        assert saved["sourcesJson"] == "[14]" and not saved["isTruncated"]
        assert saved["variantMetadata"][0] == snapshots[2]
        response = client.put("/conversations/c/messages/reply", json={
            "id": "reply", "role": "assistant", "content": texts[2]})
        assert response.status_code == 200
        legacy = response.json()["conversation"]["messages"][0]
        assert legacy["variantMetadata"] == saved["variantMetadata"]
        assert legacy["sourcesJson"] == "[2]" and legacy["isTruncated"]


@pytest.mark.parametrize("legacy", [False, True])
def test_separate_attempts_with_identical_text_preserve_different_files(tmp_path, monkeypatch, legacy):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    store = ConversationStore("variant-test")
    msg = {"id": "reply", "role": "assistant", "content": "Seu arquivo está pronto."}
    for attempt in ("first", "second"):
        store.upsert_message("c", {}, {**msg, "artifactsJson": f'[{{"artifact_id":"{attempt}"}}]'},
                             generation_attempt_id=None if legacy and attempt == "first" else attempt)
    saved = store.get("c")["messages"][0]
    assert saved["variants"] == [msg["content"], msg["content"]]
    assert saved["selectedVariantIndex"] == 1
    assert [v["artifactsJson"] for v in saved["variantMetadata"]] == [
        '[{"artifact_id":"first"}]', '[{"artifact_id":"second"}]']
