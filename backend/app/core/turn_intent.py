"""Sinais do pedido atual que independem do provedor e do modo do chat."""
import re


_QUOTED = re.compile(r'''```[\s\S]*?```|“[^“”\n]*”|"[^"\n]*"|'[^'\n]*'|`[^`\n]*`''')
_NO_WEB = re.compile(
    r"\b(?:(?:sem|n[aã]o)\s+(?:pesquis(?:as?|ar|e)|bus(?:cas?|car|que)|procur(?:e|ar)|"
    r"(?:usar?|use|consult[ea]|consultar|acess[ea]|acessar|abrir|abra|fa[cç]a|fazer)\s+"
    r"(?:(?:a|os?|uma)\s+)?(?:internet|web|google|links?|sites?|fontes externas|busca|pesquisa)|"
    r"internet|web|fontes externas)|"
    r"(?:use|considere|com base)\s+(?:s[oó]|apenas|somente|exclusivamente)\s+"
    r"(?:(?:n?[oa]s?|n?est[ea]s?|n?ess[ea]s?)\s+)?(?:texto|dados|anexo|trecho|documento|contexto|material)|"
    r"offline)\b", re.I,
)
_IN_DOCUMENT = re.compile(
    r"\b(?:procure|busque|pesquise)\b[^.!?\n]{0,100}?\b"
    r"(?:n[oa]s?|nest[ea]s?|ness[ea]s?)\s+(?:(?:meu|minha|seu|sua)\s+)?"
    r"(?:texto|trecho|anexo|arquivo|documento|pdf|planilha|conversa|hist[oó]rico)s?\b",
    re.I,
)
_SEARCH = re.compile(
    r"\b(?:pesquise|busque|procure|pesquisa na internet|busca na web|"
    r"pesquisar (?:na |no )?(?:internet|web|google)|na internet|web search|"
    r"com fontes|cite (?:as? |duas |ambas as )?fontes?|consulte (?:a web|o google)|atualize[- ]?me)\b"
    r"|^\s*(?:por favor,?\s+)?(?:pesquisa|pesquisar|busca|buscar|google)\s+\S", re.I,
)
_TRANSFORM = re.compile(
    r"^(?:por favor,?\s+)?(?:traduza|traduzir|reescreva|resuma|extraia|"
    r"converta para json|corrija a gram[aá]tica|ordene|parafraseie)\b", re.I,
)
_CALCULATE = re.compile(
    r"^(?:por favor,?\s+)?(?:use (?:a |uma )?calculadora|calcule|some|divida|multiplique|subtraia)\b",
    re.I,
)
_EXTRA_TASK = re.compile(
    r"\b(?:crie|gere|fa[cç]a|exporte|baixe|salve|lembre|envie|abra|consulte|"
    r"pdf|zip|planilha|imagem|v[ií]deo|previs[aã]o|cota[cç][aã]o|"
    r"pre[cç]o atual|hoje|agora)\b|https?://", re.I,
)


def request_text(text: str) -> str:
    """Palavras dentro de citações e blocos de código são conteúdo da tarefa."""
    return _QUOTED.sub(" ", text or "").strip()


def forbids_web(text: str) -> bool:
    request = request_text(text)
    if _NO_WEB.search(request):
        return True
    # Uma segunda instrução pode pedir comparação com uma fonte externa.
    return bool(_IN_DOCUMENT.search(request) and not re.search(
        r"\b(?:na (?:internet|web)|no (?:google|site)|em sites|fontes externas|online)\b", request, re.I
    ))


def requests_search(text: str) -> bool:
    return bool(_SEARCH.search(request_text(text)))


def local_tools(text: str) -> frozenset[str] | None:
    """Restringe apenas tarefas claras. Pedidos mistos mantêm o roteamento normal."""
    request = request_text(text)
    if _SEARCH.search(request) or _EXTRA_TASK.search(request):
        return None
    if _CALCULATE.match(request) and re.search(r"\d", request):
        return frozenset({"calculator"})
    if _TRANSFORM.match(request) and (":" in request or request != text.strip()):
        return frozenset()
    return None
