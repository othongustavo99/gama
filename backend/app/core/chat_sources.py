"""Numeração de fontes restrita a uma única resposta, em ordem de descoberta."""
import json
from urllib.parse import urlsplit


def source_key(url: str):
    """Compara destinos sem reescrever o link que o buscador entregou."""
    if not isinstance(url, str) or any(c.isspace() for c in url):
        return None
    try:
        parsed = urlsplit(url)
        port = parsed.port
    except ValueError:
        return None
    if parsed.scheme not in {"http", "https"} or not parsed.hostname or parsed.username is not None:
        return None
    if port == (443 if parsed.scheme == "https" else 80):
        port = None
    query = tuple(part for part in parsed.query.split("&")
                  if part and not part.lower().startswith(("utm_", "fbclid=", "gclid=")))
    return parsed.scheme, parsed.hostname, port, parsed.path or "/", query, parsed.fragment


def add_sources(known: list[dict], results: list[dict]) -> list[dict]:
    """Retorna só a rodada atual para o modelo. O app recebe a lista acumulada."""
    by_url = {source_key(item["url"]): item for item in known}
    seen = set()
    current = []
    # O histórico aceita 100 mil caracteres por sourcesJson. Reserve espaço para
    # separadores e use o mesmo limite para a transmissão e a recuperação.
    remaining = 98_000 - len(json.dumps(known, ensure_ascii=False))
    for result in results:
        if not isinstance(result, dict):
            continue
        url = str(result.get("url") or "").strip()
        key = source_key(url)
        if not key or key in seen:
            continue
        seen.add(key)
        source = by_url.get(key)
        if source is None:
            source = {"source_id": len(known) + 1, "url": url}
            for field, limit in (("title", 240), ("snippet", 500), ("source", 100)):
                if result.get(field):
                    source[field] = str(result[field])[:limit]
            size = len(json.dumps(source, ensure_ascii=False)) + 2
            if size > remaining:
                continue
            remaining -= size
            known.append(source)
            by_url[key] = source
        # A mesma página pode fornecer outro trecho relevante para a nova consulta.
        if result.get("snippet") and result["snippet"] != source.get("snippet"):
            current.append({**source, "snippet": str(result["snippet"])[:500]})
        else:
            current.append(source)
    return current
