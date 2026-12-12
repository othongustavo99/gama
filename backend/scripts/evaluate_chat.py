"""Avaliação local da rota de chat. Execute a partir de backend com -m scripts.evaluate_chat."""
import argparse
import asyncio
from contextlib import ExitStack
from datetime import datetime, timezone
from hashlib import sha256
import json
import os
from pathlib import Path
from statistics import median
import sys
from tempfile import TemporaryDirectory
from time import perf_counter
from unittest.mock import patch
from uuid import uuid4

from .chat_quality_cases import CASES, SOURCES, initial_history


def fingerprint():
    data = [CASES, SOURCES, [initial_history(item) for item in CASES]]
    return sha256(json.dumps(data, sort_keys=True, ensure_ascii=False).encode()).hexdigest()


def write_report(path, report):
    tmp = path.with_name(f".{path.name}.{uuid4().hex}.tmp")
    try:
        tmp.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")
        tmp.replace(path)
    finally:
        tmp.unlink(missing_ok=True)


def sources_for(query):
    return [{"title": title, "url": f"https://acervo.example.test/{key}", "snippet": snippet}
            for key, title, snippet in SOURCES if key in query.casefold()]


async def measure(chat, request, owner, trace):
    start = perf_counter()
    turn = {"prompt": request.messages[-1].content, "response": "", "ttft_ms": None,
            "events": [], "trace": trace, "error": None}
    done = False
    try:
        response = await chat(request, user_id=owner)
        async for chunk in response.body_iterator:
            for line in chunk.splitlines():
                event = json.loads(line)
                if event.get("error"):
                    turn["error"] = str(event["error"])
                if "gama_meta" in event:
                    turn["events"].append(event["gama_meta"])
                token = (event.get("message") or {}).get("content", "")
                if token and not event.get("error"):
                    if turn["ttft_ms"] is None and token.strip():
                        turn["ttft_ms"] = round(1000 * (perf_counter() - start), 1)
                    turn["response"] += token
                done |= event.get("done") is True
        if not turn["error"] and (not done or turn["ttft_ms"] is None):
            turn["error"] = "Sem conclusão ou sem texto."
    except Exception as exc:
        turn["error"] = f"{type(exc).__name__}: {exc}"
    turn["elapsed_ms"] = round(1000 * (perf_counter() - start), 1)
    return turn


async def run_cases(args, items, report):
    # Importe a aplicação somente após configurar o diretório descartável.
    from app.core import agent, context, usage_ledger
    from app.core.memory import get_store
    from app.models import ChatRequest
    from app.routes.chat import cancel_chat_generation, chat, llm

    execute_tool = agent.execute_tool
    trace = []

    async def search(query, *, max_results=8):
        results = sources_for(query)[:max_results]
        trace.append({"search": query, "urls": [r["url"] for r in results]})
        return results

    async def fetch(url, **kwargs):
        trace.append({"fetch": url})
        for key, title, snippet in SOURCES:
            if url == f"https://acervo.example.test/{key}":
                return title, snippet
        return "", "Fonte ausente no acervo de avaliação."

    async def observed_tool(name, arguments, ctx):
        trace.append({"tool": name})
        return await execute_tool(name, arguments, ctx)

    with ExitStack() as fixtures:
        for module in ("app.routes.chat", "app.core.gama", "app.web_search"):
            fixtures.enter_context(patch(module + ".search_web", search))
        fixtures.enter_context(patch("app.core.url_fetch.fetch_url_text", fetch))
        fixtures.enter_context(patch.object(agent, "execute_tool", observed_tool))
        try:
            for item in items:
                owner = f"eval_{uuid4().hex}"
                history = initial_history(item)
                conversation = uuid4().hex
                row = {"id": item["id"], "criteria": item["criteria"], "turns": [],
                       "verdict": "pendente", "evidence": "", "cost_usd": None}
                for n, prompt in enumerate(item["turns"], 1):
                    if n in item.get("fresh", []):
                        history = []
                        conversation = uuid4().hex
                    history.append({"role": "user", "content": prompt})
                    request = ChatRequest(model=args.model, messages=history, conversation_id=conversation,
                                          generation_attempt_id=uuid4().hex, assistant_message_id=uuid4().hex,
                                          chat_mode="conversar", auto_memory=item.get("memory", False),
                                          plugins={"memory": item.get("memory", False), "web_search": item.get("web", False)})
                    trace = []
                    try:
                        async with asyncio.timeout(args.timeout):
                            turn = await measure(chat, request, owner, trace)
                    except TimeoutError:
                        await cancel_chat_generation(request.assistant_message_id, owner, request.generation_attempt_id)
                        turn = {"prompt": prompt, "response": "", "ttft_ms": None, "events": [], "trace": trace,
                                "error": f"Tempo limite de {args.timeout}s excedido.", "elapsed_ms": args.timeout * 1000}
                    if item["id"].startswith("memoria-"):
                        turn["stored_facts"] = [f["text"] for f in get_store(owner).list_facts()]
                    row["turns"].append(turn)
                    if turn["error"]:
                        row.update(verdict="erro", evidence=f"Turno {n}: {turn['error']}")
                        break
                    history.append({"role": "assistant", "content": turn["response"]})
                if context._background:
                    await asyncio.gather(*list(context._background), return_exceptions=True)
                usage = usage_ledger.owner_overview(owner, 1)
                if row["verdict"] != "erro" and usage["categories"] and not usage["unknown_cost_calls"]:
                    row["cost_usd"] = usage["reported_cost_usd"]
                if row["verdict"] == "pendente" and "exact" in item:
                    answer = row["turns"][-1]["response"].strip()
                    row.update(verdict="passou" if answer == item["exact"] else "falhou",
                               evidence=f"Comparação literal com {item['exact']!r}.")
                report["results"].append(row)
                write_report(args.out, report)
                print(f"{row['id']}  {row['verdict']}", flush=True)
        finally:
            await llm.aclose()


def run(args):
    if args.timeout <= 0:
        raise ValueError("O tempo limite deve ser positivo.")
    requested = set(args.case or [c["id"] for c in CASES])
    items = [c for c in CASES if c["id"] in requested]
    if len(items) != len(requested):
        raise ValueError("Identificador de caso desconhecido.")
    report = {"format": 1, "suite": fingerprint(), "label": args.label, "provider": args.provider,
              "model": args.model, "prompt_version": args.revision,
              "started": datetime.now(timezone.utc).isoformat(),
              "planned": [c["id"] for c in items], "results": []}
    args.out.parent.mkdir(parents=True, exist_ok=True)
    # Reserva exclusiva: uma segunda execução nunca sobrescreve o relatório anterior.
    args.out.touch(exist_ok=False)
    write_report(args.out, report)
    with TemporaryDirectory(prefix="gama-avaliacao-") as tmp:
        os.environ.pop("RAILWAY_VOLUME_MOUNT_PATH", None)
        os.environ.update(DATA_DIR=tmp, LLM_PROVIDER=args.provider, CONVERSATION_MODEL=args.model,
                          GAMA_COMMERCIAL_ENFORCEMENT="0",
                          OLLAMA_DEFAULT_MODEL=args.model, OPENROUTER_DEFAULT_MODEL=args.model)
        asyncio.run(run_cases(args, items, report))
    return int(any(r["verdict"] == "erro" for r in report["results"]))


def source_coverage(row):
    """Conta resultados que chegaram à última lista de fontes em cada turno."""
    from app.core.chat_sources import source_key

    searches = total = retained = 0
    for turn in row["turns"]:
        rounds = [e for e in turn.get("trace", []) if "search" in e]
        searches += len(rounds)
        expected = {source_key(url) for event in rounds for url in event["urls"]}
        expected.discard(None)
        last = next((e["sources"] for e in reversed(turn.get("events", []))
                     if isinstance(e.get("sources"), list)), [])
        delivered = {source_key(s.get("url", "")) for s in last if isinstance(s, dict)}
        total += len(expected)
        retained += len(expected & delivered)
    if not searches:
        return "sem consultas"
    if not total:
        return f"{searches} busca(s) sem resultados"
    return f"{searches} busca(s), {retained}/{total} URLs preservadas"


def comparison(first, second):
    if (first["format"] != 1 or second["format"] != 1 or first["suite"] != second["suite"] or
            first["planned"] != second["planned"]):
        raise ValueError("Os relatórios precisam usar os mesmos casos e a mesma bateria.")
    for report in (first, second):
        if [r["id"] for r in report["results"]] != report["planned"]:
            raise ValueError("Execução incompleta. Confira os casos ausentes.")
    lines = [f"{first['label']} ({first['model']})  /  {second['label']} ({second['model']})"]
    for a, b in zip(first["results"], second["results"]):
        lines.append(f"{a['id']:<20} {a['verdict']:<10} {b['verdict']:<10}")
        if a["id"].startswith("pesquisa-") or a["id"] == "ferramentas-04":
            lines.append(f"  Fontes | {source_coverage(a)} / {source_coverage(b)}")
    for report in (first, second):
        rows = report["results"]
        known = [r for r in rows if r["verdict"] != "pendente"]
        passed = sum(r["verdict"] == "passou" for r in known)
        times = [t["ttft_ms"] for r in rows for t in r["turns"] if t["ttft_ms"] is not None]
        price = "indisponível"
        if passed and len(known) == len(rows) and all(r["cost_usd"] is not None for r in rows):
            price = f"US$ {sum(r['cost_usd'] for r in rows) / passed:.6f}"
        timing = f"{median(times):.1f} ms" if times else "indisponível"
        lines.append(f"{report['label']} | {passed} aprovados, {len(known)} avaliados de {len(rows)}"
                     f" | primeiro texto (mediana de {len(times)} turnos): {timing} | custo por aprovado: {price}")
    return "\n".join(lines)


def load(path):
    return json.loads(path.read_text(encoding="utf-8"))


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cmd = cli.add_subparsers(dest="command", required=True)
    cmd.add_parser("list")
    runner = cmd.add_parser("run")
    runner.add_argument("--provider", choices=["ollama", "openrouter"], default="ollama")
    for name in ("label", "model", "revision"):
        runner.add_argument("--" + name, required=True)
    runner.add_argument("--out", type=Path, required=True)
    runner.add_argument("--case", action="append")
    runner.add_argument("--timeout", type=int, default=300, help="Tempo máximo por turno em segundos")
    review = cmd.add_parser("review")
    review.add_argument("report", type=Path)
    review.add_argument("case")
    review.add_argument("verdict", choices=["passou", "falhou"])
    review.add_argument("--evidence", required=True)
    compare = cmd.add_parser("compare")
    compare.add_argument("base", type=Path)
    compare.add_argument("candidate", type=Path)
    args = cli.parse_args()
    try:
        if args.command == "run":
            return run(args)
        if args.command == "list":
            for c in CASES:
                print(c["id"], " · ".join(c["criteria"]))
        elif args.command == "compare":
            print(comparison(load(args.base), load(args.candidate)))
        else:
            report = load(args.report)
            row = next((r for r in report["results"] if r["id"] == args.case), None)
            if not row or row["verdict"] == "erro" or not args.evidence.strip():
                raise ValueError("Caso ausente, com erro de execução ou sem evidência.")
            if report["suite"] != fingerprint() or any(c["id"] == args.case and "exact" in c for c in CASES):
                raise ValueError("A revisão manual exige a bateria atual e um caso com critérios qualitativos.")
            row.update(verdict=args.verdict, evidence=args.evidence.strip())
            write_report(args.report, report)
        return 0
    except (OSError, ValueError, KeyError) as exc:
        cli.exit(2, f"{exc}\n")


if __name__ == "__main__":
    sys.exit(main())
