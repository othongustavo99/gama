"""Teste manual do primeiro chat com o Ollama real. Execute a partir de backend."""
import asyncio
import json
import os
import tempfile
from unittest.mock import patch

import httpx


async def check():
    from app.config import settings
    from app.core.identity import current_user_id
    from app.main import app

    assert settings.PROVIDER == "ollama", "Configure LLM_PROVIDER=ollama"
    headers = {"X-API-Key": settings.GAMA_API_KEY} if settings.GAMA_API_KEY else {}
    async with app.router.lifespan_context(app), httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url="http://test", headers=headers
    ) as client:
        assert (await client.get("/ready")).status_code == 200
        assert (await client.get("/models")).status_code == 401
        # A identidade existe somente nesta instância ASGI, em outro processo que o servidor.
        with patch.dict(app.dependency_overrides, {current_user_id: lambda: "smoke-ollama"}):
            model = settings.OLLAMA_DEFAULT_MODEL
            catalog = await client.get("/models")
            catalog.raise_for_status()
            assert model in catalog.json()["models"]
            response = await client.post("/chat", json={
                "model": model, "chat_mode": "conversar", "auto_memory": False,
                "plugins": {"web_search": False, "memory": False},
                "messages": [{"role": "user", "content": "Diga uma saudação curta em português."}],
            })
            response.raise_for_status()
            events = [json.loads(line) for line in response.text.splitlines() if line.strip()]
            assert not any("error" in event for event in events), events
            assert any(event.get("done") is True for event in events), events
            reply = "".join((event.get("message") or {}).get("content", "") for event in events)
            assert reply.strip(), events
            print(f"{model} respondeu a /chat: {reply.strip()}")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as data, patch.dict(os.environ, {"DATA_DIR": data}):
        asyncio.run(check())
