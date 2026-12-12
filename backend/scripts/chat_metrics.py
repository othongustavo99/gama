"""Instrumentação exclusiva do avaliador. Nenhum texto ou segredo entra nos contadores."""
from contextvars import ContextVar
import json
from statistics import median
from unittest.mock import patch


calls = ContextVar("evaluation_calls", default=None)


def _counter(value):
    return value if type(value) is int and value >= 0 else None


def _start(kind, model):
    record = {"kind": kind, "model": model, "input_tokens": None, "output_tokens": None}
    target = calls.get()
    if target is not None:
        target.append(record)
    return record


def _usage(record, usage):
    record.update(input_tokens=_counter(usage.get("prompt_tokens")),
                  output_tokens=_counter(usage.get("completion_tokens")))


def observe_provider(fixtures, llm):
    """Uma observação por chamada, inclusive nas rodadas de ferramentas e nos resumos."""
    once = llm.chat_once_meta

    async def auxiliary(model, *args, **kwargs):
        record = _start("auxiliary", model)
        result = await once(model, *args, **kwargs)
        _usage(record, result.get("usage") or {})
        return result

    fixtures.enter_context(patch.object(llm, "chat_once_meta", auxiliary))
    if llm.provider == "ollama":
        stream = llm.stream_chat

        async def local(model, *args, **kwargs):
            record = _start("stream", model)
            async for chunk in stream(model, *args, **kwargs):
                for line in chunk.splitlines():
                    if not line.strip():
                        continue
                    event = json.loads(line)
                    if event.get("done"):
                        record.update(input_tokens=_counter(event.get("prompt_eval_count")),
                                      output_tokens=_counter(event.get("eval_count")),
                                      eval_ns=_counter(event.get("eval_duration")),
                                      load_ns=_counter(event.get("load_duration")))
                yield chunk

        fixtures.enter_context(patch.object(llm, "stream_chat", local))
    else:
        stream = llm.stream_events

        async def remote(model, *args, **kwargs):
            record = _start("stream", model)
            async for event in stream(model, *args, **kwargs):
                if event.get("type") == "usage":
                    _usage(record, event.get("usage") or {})
                yield event

        fixtures.enter_context(patch.object(llm, "stream_events", remote))


def complete_sum(values):
    values = list(values)
    if not values or any(v is None for v in values):
        return None
    return sum(values)


def metrics(records, turn):
    result = {"calls": records}
    for key in ("input_tokens", "output_tokens"):
        result[key] = complete_sum(record[key] for record in records)
    streams = [record for record in records if record["kind"] == "stream"]
    output = complete_sum(r["output_tokens"] for r in streams)
    duration = complete_sum(r.get("eval_ns") for r in streams)
    valid = not turn.get("error") and output is not None
    # A taxa efetiva inclui espera e ferramentas. A geração nativa exclui a preparação.
    result["effective_tps"] = (round(output * 1000 / turn["elapsed_ms"], 3)
                               if valid and turn.get("elapsed_ms") else None)
    result["generation_tps"] = round(output * 1e9 / duration, 3) if valid and duration else None
    return result


def tool_check(row):
    """Verifica apenas a execução observada. A correção do conteúdo requer revisão."""
    case = row["id"]
    if row["verdict"] == "erro":
        return None
    trace = [event for turn in row["turns"] for event in turn.get("trace", [])]
    if case in {"ferramentas-01", "ferramentas-03"}:
        return any(e.get("tool") == "calculator" and e.get("ok") is True for e in trace)
    if case in {"ferramentas-02", "ferramentas-05"}:
        return not any("search" in e or "fetch" in e or e.get("tool") in {
            "web_search", "fetch_url", "get_weather", "generate_image", "generate_video",
        } for e in trace)
    if case.startswith("pesquisa-") or case == "ferramentas-04":
        queries = {" ".join(e["search"].casefold().split()) for e in trace if e.get("search")}
        return len(queries) >= (2 if case == "pesquisa-01" else 1)
    return None


def _median(values, unit):
    known = [value for value in values if value is not None]
    if not known:
        return "indisponível"
    return f"{median(known):.1f} {unit} (n={len(known)})"


def summary(report, paired):
    rows = report["results"]
    turns = [t for row in rows for t in row["turns"]]
    tools = [result for row in rows if (result := tool_check(row)) is not None]
    errors = sum(row["verdict"] == "erro" for row in rows)
    parts = [
        f"{report['label']} | modo {report['mode']} | {report['provider']} | "
        f"agente {'ativo' if report.get('agent_enabled') else 'inativo'} | "
        f"revisão {report['prompt_version']}",
        f"  Erros de execução {errors} | uso de ferramentas conforme o critério "
        + (f"{sum(tools)}/{len(tools)}" if tools else "sem casos aplicáveis"),
        "  Medianas dos turnos pareados",
        "    Primeiro texto " + _median((t.get("ttft_ms") for t in paired), "ms"),
        "    Duração total " + _median((t.get("elapsed_ms") for t in paired), "ms"),
        "    Vazão efetiva " + _median((t["metrics"]["effective_tps"] for t in paired), "tokens/s"),
        "    Geração nativa " + _median((t["metrics"]["generation_tps"] for t in paired), "tokens/s"),
    ]
    for title, key in (("entrada", "input_tokens"), ("saída", "output_tokens")):
        count = complete_sum(t["metrics"][key] for t in turns)
        parts.append(f"  Tokens de {title} no conjunto (inclui auxiliares) " +
                     (str(count) if count is not None and not errors else "indisponível"))
    total = complete_sum(r.get("cost_usd") for r in rows)
    parts.append("  Custo informado no conjunto " + (f"US$ {total:.6f}" if total is not None else "indisponível"))
    return parts


def paired_turns(first, second):
    left, right = [], []
    for a, b in zip(first["results"], second["results"], strict=True):
        if "erro" in (a["verdict"], b["verdict"]):
            continue
        for x, y in zip(a["turns"], b["turns"], strict=True):
            if not x.get("error") and not y.get("error"):
                left.append(x)
                right.append(y)
    return left, right


def turn_details(turn):
    if turn.get("error"):
        return "erro"
    data = turn["metrics"]

    def value(number):
        return str(number) if number is not None else "n/d"

    return (f"{value(turn['ttft_ms'])} / {value(turn['elapsed_ms'])} ms | "
            f"{value(data['input_tokens'])} / {value(data['output_tokens'])} tokens")
