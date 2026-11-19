"""Geração e edição de imagens via OpenRouter Image API — GPT Image 2.5 Sunburst."""

from __future__ import annotations

import asyncio
import base64
import logging
import re
import sqlite3
from dataclasses import dataclass
from enum import Enum
from typing import Any, Optional

import httpx

from ..config import settings
from .usage_ledger import BudgetExceeded, owner as usage_owner, record_usage, reserve_budget, release_budget

logger = logging.getLogger(__name__)

DEFAULT_IMAGE_MODEL = "openai/gpt-image-2.5-sunburst"


class ImageIntent(str, Enum):
    GENERATE = "generate"   # criar imagem do zero (text-to-image)
    EDIT = "edit"           # editar/modificar imagem anexada
    IMPROVE = "improve"     # melhorar qualidade / upscale / enhance
    ANALYZE = "analyze"     # só analisar (não gerar)
    NONE = "none"           # sem intenção de imagem


@dataclass
class ImageRequest:
    intent: ImageIntent
    prompt: str
    confidence: float  # 0.0 a 1.0


# ── Regexes de intenção ──────────────────────────────────────────────────────

_GENERATE = re.compile(
    r"(?i)("
    r"\b(cria|crie|gere|gera|gerar|criar|desenhe|desenha|imagine|imagina|faz|faça|faz uma)\b"
    r".{0,50}\b(imagem|img|figura|ilustra\w*|foto|picture|image|arte|desenho)\b"
    r"|"
    r"\b(imagem|ilustra\w*|figura|foto|picture)\b.{0,25}\b(de|do|da|com|sobre|mostrando)\b"
    r"|"
    r"\b(generate|create|draw|imagine|make|paint)\b.{0,50}\b(image|picture|illustration|art|photo|drawing)\b"
    r"|"
    r"\b(text[\s-]?to[\s-]?image|txt2img|text2img)\b"
    r"|"
    r"\b(quero uma imagem|quero uma foto|quero uma ilustração|quero um desenho)\b"
    r")",
)

_EDIT = re.compile(
    r"(?i)("
    r"\b(edita|edite|editar|modifica|modifique|modificar|altera|altere|alterar|"
    r"muda|mude|mudar|troca|troque|trocar|remove|remova|remover|"
    r"adiciona|adicione|adicionar|coloca|coloque|colocar|"
    r"substitui|substitua|substituir|apaga|apague|apagar)\b"
    r".{0,40}\b(imagem|img|foto|picture|image|nessa|nessa imagem|dessa imagem|da imagem)\b"
    r"|"
    r"\b(nessa imagem|nessa foto|dessa imagem|da imagem|na imagem|na foto)\b"
    r".{0,40}\b(muda|mude|troca|troque|remove|remova|adiciona|adicione|coloca|coloque|"
    r"edita|edite|modifica|modifique|altera|altere|substitui)\b"
    r"|"
    r"\b(edit|modify|change|replace|remove|add|put)\b.{0,40}\b(image|photo|picture|this image)\b"
    r"|"
    r"\b(this image|the image|the photo)\b.{0,40}\b(edit|modify|change|replace|remove|add)\b"
    r"|"
    r"\b(image[\s-]?to[\s-]?image|img2img)\b"
    r")",
)

_ATTACHED_IMAGE_EDIT = re.compile(
    r"(?i)\b(edite|edita|modifique|modifica|altere|altera|mude|muda|troque|troca|"
    r"substitua|substitui|remova|remove|retire|retira|adicione|adiciona|inclua|inclui|"
    r"recorte|corte|apague|apaga|limpe|limpa|recolor(?:ir|a)|deixe|deixa)\b"
)

_IMPROVE = re.compile(
    r"(?i)("
    r"\b(melhora|melhore|melhorar|aprimora|aprimore|aprimorar|"
    r"aumenta a qualidade|aumente a qualidade|melhora a qualidade|"
    r"upscale|enhance|refina|refine|refinar|"
    r"deixa mais nítida|deixe mais nítida|mais nitidez|"
    r"melhora a resolução|aumenta a resolução|melhor resolução|"
    r"deixa melhor|deixe melhor|fica melhor)\b"
    r".{0,30}\b(imagem|img|foto|picture|image|photo)\b"
    r"|"
    r"\b(imagem|foto|picture|image)\b.{0,20}\b(melhor|mais nítida|com mais qualidade|em alta resolução)\b"
    r"|"
    r"\b(improve|enhance|upscale|sharpen|refine|make better|higher quality|higher resolution)\b"
    r".{0,30}\b(image|photo|picture)\b"
    r")",
)

_IMPROVE_ACTION = re.compile(
    r"(?i)\b(melhora|melhore|melhorar|aprimora|aprimore|aprimorar|"
    r"upscale|enhance|refina|refine|refinar|deixa mais n[ií]tida|"
    r"deixe mais n[ií]tida|mais nitidez|aumenta a qualidade|"
    r"aumente a qualidade|melhora a qualidade|improve|sharpen)\b"
)
_CODE_TASK = re.compile(
    r"(?i)\b(c[oó]digo|projeto|arquivo|reposit[oó]rio|fun[cç][aã]o|"
    r"classe|bug|endpoint|widget|aplicativo|programa|script)\b"
)

_ANALYZE = re.compile(
    r"(?i)\b("
    r"analise|analisa|analyze|descreva|descreve|describe|"
    r"o que (tem|há|aparece) (na|nessa|dessa) (imagem|foto)|"
    r"what('s| is) in (the|this) (image|photo)|"
    r"explique (a|essa|desta) (imagem|foto)|"
    r"me diga o que (tem|há) (na|nessa) (imagem|foto)"
    r")\b",
)

_INFO_REQUEST = re.compile(r"(?i)^\s*(?:como|de que forma|qual a melhor forma|me ensine|me ensina|explique|explique-me|passo a passo|quais ferramentas|qual ferramenta|o que [eé])\b")

_ASK_ADVICE = re.compile(
    r"(?i)\b(como\s+(?:eu\s+)?(?:posso|poderia|devo|deveria)\s+melhorar|"
    r"o\s+que\s+(?:(?:voc[eê]\s+)?(?:acha|mudaria|poderia\s+melhorar)|(?:eu\s+)?(?:posso|poderia|devo|deveria)\s+(?:melhorar|mudar))|"
    r"quais\s+(?:s[aã]o\s+)?(?:os\s+)?melhorias|sugest[oõ]es\s+de\s+melhoria|"
    r"avalie\s+(?:a\s+)?qualidade|aponte\s+(?:os\s+)?problemas)\b",
)

# Uma variação *da imagem anterior* precisa da referência, mesmo quando
# a frase começa com "crie". "Versão humana da Gamma" não se enquadra aqui.
_REFERENCED_VARIANT = re.compile(
    r"(?i)\b(?:vers[aã]o|varia[cç][aã]o|edi[cç][aã]o|c[oó]pia)\s+"
    r"(?:nova\s+)?(?:dessa|desta|daquela|da|d[ae]\s+esta|d[ae]\s+essa)\s+"
    r"(?:imagem|foto|ilustra[cç][aã]o|figura|arte|desenho)\b"
)

# Pedidos curtos de continuidade visual como "faz mais simples" ou
# "troca a cor" devem reutilizar a última imagem/briefing, não virar
# uma criação totalmente nova e desconectada.
_FOLLOWUP_VARIATION = re.compile(
    r"(?is)^\s*(?:por\s+favor[,:!\s]*)?(?:"
    r"(?:faz|fa[cç]a|deixa|deixe|torna|torne|quero|prefiro)\b[\s\S]{0,120}?\b(?:mais|menos)\s+"
    r"(?:simples?|minimalista|clean|esc(?:ur|ur[ao])|clar(?:o|a)|vibrante|"
    r"suave|forte|detalhad[oa]|realista|cartunesc[oa]|futurista|moderno|"
    r"elegante|colorid[oa]|s[oó]brio|dram[aá]tic[oa])\b"
    r"|(?:troca|troque|muda|mude|altera|altere|ajusta|ajuste|simplifica|"
    r"simplifique|refa[cç]a|recrie)\b[\s\S]{0,80}?\b(?:cor(?:es)?|paleta|"
    r"fundo|estilo|luz|ilumina[cç][aã]o|contraste|satura[cç][aã]o|"
    r"composi[cç][aã]o|visual|detalhes?)\b"
    r"|(?:outra|nova)\s+vers[aã]o\b"
    r"|\bvaria[cç][aã]o\b"
    r")\s*$"
)

_FOLLOWUP_START = re.compile(
    r"(?i)^\s*(?:por\s+favor[,:!\s]*)?(?:faz|fa[cç]a|deixa|deixe|torna|torne|troca|troque|muda|mude|"
    r"altera|altere|ajusta|ajuste|simplifica|simplifique|refa[cç]a|recrie)\b"
)
_FOLLOWUP_TRAIT = re.compile(
    r"(?i)\b(mais|menos|simples?|minimalista|clean|escur[oa]?|clar[oa]?|"
    r"vibrante|suave|forte|detalhad[oa]|realista|cartunesc[oa]|futurista|"
    r"moderno|elegante|colorid[oa]|s[oó]brio|dram[aá]tic[oa]|cor(?:es)?|"
    r"paleta|fundo|estilo|luz|ilumina[cç][aã]o|contraste|satura[cç][aã]o|"
    r"composi[cç][aã]o|visual|detalhes?)\b"
)
_MEDIA_NOUN = re.compile(
    r"(?i)\b(imagem|foto|ilustra[cç][aã]o|desenho|arte|logo|logotipo|"
    r"[ií]cone|avatar|capa|p[oô]ster|banner|wallpaper|retrato)\b"
)

# Criar uma foto "em versão humana" é criação nova. Descritores como
# "modifique o cabelo" dentro de um briefing novo não exigem imagem prévia.
_CREATE_REQUEST = re.compile(
    r"(?i)^\s*(?:(?:por favor|faz assim)[,.:!\s]*)*"
    r"(?:(?:cria|crie|criar|gera|gere|gerar|desenha|desenhe|imagine|"
    r"imagina|produza|create|generate|draw)\b|"
    r"(?:fa[cç]a|faz)\s+(?:uma?\s+)?(?:imagem|foto|ilustra[cç][aã]o|"
    r"desenho|arte|vers[aã]o)\b)"
)

_WEAK_GENERATE = re.compile(
    r"(?i)\b(imagem de|foto de|ilustração de|desenho de|picture of|image of)\b",
)

# Verbos visuais que já são, por si, um pedido de imagem. Não exigem a
# palavra "imagem", por exemplo "desenhe Saturno" ou "renderize este ícone".
_VISUAL_IMPERATIVE = re.compile(
    r"(?i)\b(desenh[ea]|desenhe|desenhar|ilustr[ea]|ilustre|ilustrar|"
    r"pint[ea]|pinte|pintar|renderiz[ea]|renderize|renderizar|"
    r"draw|paint|illustrate|render)\b"
)
_VISUAL_OBJECT = re.compile(
    r"(?i)\b(logos?|logotipos?|[ií]cones?|avatares?|capas?|p[oô]ster(?:es)?|"
    r"banners?|wallpapers?|papel\s+de\s+parede|retratos?|"
    r"artes?\s+(?:visuais?|digitais?)|mockups?)\b"
)
_EXPLICIT_VISUAL_CREATION = re.compile(
    r"(?is)\b(?:cria|crie|criar|gera|gere|gerar|fa[cç]a|faz|produza|"
    r"quero|gostaria\s+de|preciso\s+de|create|generate|make)\b"
    r"[\s\S]{0,12000}?\b(?:imagem|imagens|foto|fotografia|ilustra[cç][aã]o|"
    r"arte\s+digital|desenho|picture|image|photo|illustration|"
    r"logo|logotipo|[ií]cone|avatar|capa|p[oô]ster|banner|wallpaper|retrato)\b"
)
_IMAGE_NOMINAL_PROMPT = re.compile(
    r"(?i)^\s*(?:uma?|a|one|an?)\s+"
    r"(?:imagem|foto|fotografia|ilustra[cç][aã]o|desenho|retrato|"
    r"logo|logotipo|[ií]cone|avatar|capa|p[oô]ster|banner|wallpaper)\b"
)
_NON_EXECUTION = re.compile(
    r"(?i)^\s*(?:n[aã]o\s+(?:crie|cria|gere|gera|fa[cç]a|desenhe|edite|"
    r"melhore)|(?:me\s+)?(?:d[eê]\s+)?(?:ideias?|sugest[oõ]es)\s+(?:de|para)|"
    r"o\s+que\s+(?:voc[eê]\s+)?acha\s+de|"
    r"voc[eê]\s+(?:consegue|sabe|pode)\s+(?:criar|gerar|desenhar)\s+"
    r"(?:uma?s?\s+)?(?:imagens?|fotos?|ilustra[cç][oõ]es?)\s*[?.!]?$)"
)
_SOFTWARE_DELIVERABLE = re.compile(
    r"(?i)^\s*(?:por\s+favor[,\s]+)?(?:cria|crie|criar|gera|gere|fa[cç]a|faz|"
    r"quero|desenvolva|implemente|construa|create|build)\s+"
    r"(?:um|uma|o|a)?\s*(?:app|aplicativo|programa|software|site|"
    r"webapp|projeto|sistema|c[oó]digo|script|fun[cç][aã]o|endpoint)\b"
)
_PROGRAMMING_INSTRUCTION = re.compile(
    r"(?i)\b(?:c[oó]digo|script|fun[cç][aã]o|endpoint|api|flutter|dart|"
    r"python|javascript|tutorial|passo\s+a\s+passo)\b"
    r"[\s\S]{0,100}?\b(?:gerar|criar|renderizar|processar)\s+"
    r"(?:uma?s?\s+)?(?:imagens?|fotos?|v[ií]deos?)\b"
)


def _new_creation_with_media(text: str) -> bool:
    return bool(_CREATE_REQUEST.search(text) and _MEDIA_NOUN.search(text))


def is_contextual_image_followup(user_text: str) -> bool:
    """True quando o texto parece um refinamento/variação da imagem anterior."""
    text = (user_text or "").strip()
    if not text or len(text) < 4:
        return False
    if _INFO_REQUEST.search(text) or _NON_EXECUTION.search(text):
        return False
    if _REFERENCED_VARIANT.search(text):
        return True
    if _FOLLOWUP_VARIATION.search(text):
        return True

    has_explicit_new_creation = bool(_new_creation_with_media(text))
    if has_explicit_new_creation:
        return False

    if re.search(r"(?i)^\s*(?:por\s+favor[,:!\s]*)?(?:(?:outra|nova)\s+vers[aã]o|varia[cç][aã]o)\b", text):
        return True
    if _FOLLOWUP_START.search(text) and _FOLLOWUP_TRAIT.search(text):
        return True
    if re.search(
        r"(?i)^\s*(?:por\s+favor[,:!\s]*)?(?:um\s+pouco\s+)?(?:mais|menos)(?:\s+um\s+pouco)?\s+"
        r"(?:simples?|minimalista|clean|escur[oa]|clar[oa]|vibrante|suave|forte|"
        r"detalhad[oa]|realista|cartunesc[oa]|futurista|moderno|elegante|"
        r"s[oó]brio|dram[aá]tic[oa])\b",
        text,
    ):
        return True
    return False


def detect_image_intent(
    user_text: str,
    has_attached_images: bool = False,
) -> ImageRequest:
    """
    Detecta a intenção do usuário em relação a imagens.
    Retorna ImageRequest com intent, prompt limpo e confidence.
    """
    text = (user_text or "").strip()
    if _NON_EXECUTION.search(text) or _PROGRAMMING_INSTRUCTION.search(text) or _SOFTWARE_DELIVERABLE.search(text):
        return ImageRequest(intent=ImageIntent.NONE, prompt="", confidence=0.0)
    if len(text) < 4:
        return ImageRequest(intent=ImageIntent.NONE, prompt="", confidence=0.0)

    if re.search(
        r"(?i)\b(?:fa[cç]a|faz)\s+(?:uma?\s+)?"
        r"(?:an[aá]lise|avalia[cç][aã]o|descri[cç][aã]o)\b",
        text,
    ):
        return ImageRequest(
            intent=ImageIntent.ANALYZE if has_attached_images else ImageIntent.NONE,
            prompt=text if has_attached_images else "",
            confidence=0.94 if has_attached_images else 0.0,
        )

    # Perguntas conceituais sobre edição/geração ficam no chat normal; com imagem
    # anexada, a imagem pode ser analisada para orientar a resposta.
    if _INFO_REQUEST.search(text):
        if has_attached_images:
            return ImageRequest(intent=ImageIntent.ANALYZE, prompt=text, confidence=0.88)
        return ImageRequest(intent=ImageIntent.NONE, prompt="", confidence=0.0)

    # "Desenhe X", "quero um logotipo" e briefings longos que só mencionam
    # a mídia no fim também são pedidos reais. Analisar/editar um anexo e
    # referências explícitas têm precedência abaixo, por isso só adiantamos
    # comandos visuais sem imagem de entrada.
    if not has_attached_images and (
        _VISUAL_IMPERATIVE.search(text)
        or (_EXPLICIT_VISUAL_CREATION.search(text) and not _ASK_ADVICE.search(text))
        or _IMAGE_NOMINAL_PROMPT.search(text)
    ) and not _REFERENCED_VARIANT.search(text) and not _EDIT.search(text):
        return ImageRequest(ImageIntent.GENERATE, _clean_prompt(text), 0.91)

    explicit_image_improvement = bool(_IMPROVE.search(text))
    shorthand_image_improvement = bool(
        has_attached_images
        and _IMPROVE_ACTION.search(text)
        and not _CODE_TASK.search(text)
    )

    # Perguntas sobre como melhorar pedem avaliação, não edição automática.
    if has_attached_images and _ASK_ADVICE.search(text) and not re.search(
        r"(?i)\b(melhore|melhora|melhorar|aprimora|aprimore|edite|edita|modifique|mude|troque)\s+(?:a\s+|essa\s+|esta\s+|desta\s+)?(?:imagem|foto|ilustra[cç][aã]o)\b",
        text,
    ):
        return ImageRequest(intent=ImageIntent.ANALYZE, prompt=text, confidence=0.91)

    # Referência explícita para variação anterior tem precedência mesmo se
    # a pessoa disser "crie outra versão dessa imagem".
    if _REFERENCED_VARIANT.search(text):
        return ImageRequest(intent=ImageIntent.EDIT, prompt=text, confidence=0.94)

    # Uma criação nova não pode virar edição porque o briefing contém termos
    # como "mude", "adicione" ou "versão". Preserva referências explícitas.
    if _CREATE_REQUEST.search(text) and not explicit_image_improvement:
        return ImageRequest(
            intent=ImageIntent.GENERATE,
            prompt=_clean_prompt(text, mode="generate"),
            confidence=0.90,
        )

    # Follow-ups curtos como "faz mais simples" ou "troca a cor"
    # devem continuar a última imagem quando houver referência visual
    # disponível na mensagem atual (geralmente anexada automaticamente pelo app).
    if is_contextual_image_followup(text):
        return ImageRequest(
            intent=ImageIntent.EDIT,
            prompt=_clean_prompt(text, mode="edit"),
            confidence=0.90 if has_attached_images else 0.74,
        )

    # 1. Análise pura (só se tiver imagem anexada e não pedir edição/geração)
    if has_attached_images and _ANALYZE.search(text):
        if not (
            _EDIT.search(text)
            or explicit_image_improvement
            or shorthand_image_improvement
            or _GENERATE.search(text)
        ):
            return ImageRequest(
                intent=ImageIntent.ANALYZE,
                prompt=text,
                confidence=0.95,
            )

    # 2. Melhorar qualidade (prioridade alta se tiver imagem anexada)
    if explicit_image_improvement or shorthand_image_improvement:
        conf = 0.92 if has_attached_images else 0.75
        return ImageRequest(
            intent=ImageIntent.IMPROVE,
            prompt=_clean_prompt(text, mode="improve"),
            confidence=conf,
        )

    # Com imagem anexada, instruções imperativas costumam omitir "na imagem"
    # (por exemplo, "remova o fundo"). Perguntas conceituais já foram filtradas.
    if has_attached_images and _ATTACHED_IMAGE_EDIT.search(text) and not _CODE_TASK.search(text):
        return ImageRequest(
            intent=ImageIntent.EDIT,
            prompt=_clean_prompt(text, mode="edit"),
            confidence=0.82,
        )

    # 3. Editar
    if _EDIT.search(text):
        conf = 0.90 if has_attached_images else 0.70
        return ImageRequest(
            intent=ImageIntent.EDIT,
            prompt=_clean_prompt(text, mode="edit"),
            confidence=conf,
        )

    # 4. Gerar do zero
    if _GENERATE.search(text):
        return ImageRequest(
            intent=ImageIntent.GENERATE,
            prompt=_clean_prompt(text, mode="generate"),
            confidence=0.88,
        )

    # "Desenhe o retrato" e pedidos de uma peça visual ainda são criação
    # mesmo sem citar o substantivo imagem ou quando há referência anexada.
    if _VISUAL_IMPERATIVE.search(text) and not _ASK_ADVICE.search(text):
        return ImageRequest(ImageIntent.GENERATE, _clean_prompt(text), 0.91)
    if _EXPLICIT_VISUAL_CREATION.search(text) and not _ASK_ADVICE.search(text):
        return ImageRequest(ImageIntent.GENERATE, _clean_prompt(text), 0.89)
    if _IMAGE_NOMINAL_PROMPT.search(text):
        return ImageRequest(ImageIntent.GENERATE, text, 0.81)

    # 5. Sinal fraco + sem imagem anexada → provavelmente gerar
    if not has_attached_images and _WEAK_GENERATE.search(text):
        return ImageRequest(
            intent=ImageIntent.GENERATE,
            prompt=_clean_prompt(text, mode="generate"),
            confidence=0.65,
        )

    return ImageRequest(intent=ImageIntent.NONE, prompt="", confidence=0.0)


def wants_image_generation(user_text: str, has_attached_images: bool = False) -> bool:
    """Compatibilidade: True se for GENERATE, EDIT ou IMPROVE."""
    req = detect_image_intent(user_text, has_attached_images)
    return req.intent in (ImageIntent.GENERATE, ImageIntent.EDIT, ImageIntent.IMPROVE)


def build_image_prompt(user_text: str, intent: Optional[ImageIntent] = None) -> str:
    """Monta o prompt final conforme a intenção."""
    if intent is None:
        intent = detect_image_intent(user_text).intent

    cleaned = _clean_prompt(user_text, mode=intent.value if intent != ImageIntent.NONE else "generate")

    if intent == ImageIntent.IMPROVE:
        return (
            f"Enhance this exact image: {cleaned}. Keep the same subject, faces, text, composition and colors. "
            "Only improve sharpness, noise, lighting and fine detail. Do not add or remove elements."
        )

    if intent == ImageIntent.EDIT:
        return (
            f"{cleaned}. "
            f"Edit the provided image accordingly. Keep the original composition and style "
            f"unless the user asked to change them. Do not change anything that was not requested. "
            "High quality, coherent result."
        )

    # GENERATE: não imponha iluminação natural, realismo ou ausência de texto.
    # Um diretor opcional refina briefings curtos sem modificar o pedido original.
    return cleaned


def _clean_prompt(text: str, mode: str = "generate") -> str:
    """Remove verbos de comando e deixa o prompt descritivo."""
    base = (text or "").strip()

    patterns = {
        "generate": (
            r"(?i)^(por\s+favor\s+)?"
            r"(cria|crie|gere|gera|gerar|criar|desenhe|desenha|imagine|imagina|"
            r"faz|faça|generate|create|draw|make|paint)\s+"
            r"((uma?|an?)\s+)?"
            r"(imagem|image|picture|illustration|foto|desenho|arte)?\s*"
            r"(de|do|da|of|with|showing)?\s*"
        ),
        "edit": (
            r"(?i)^(por\s+favor\s+)?"
            r"(edita|edite|editar|modifica|modifique|modificar|altera|altere|"
            r"muda|mude|troca|troque|remove|remova|adiciona|adicione|"
            r"edit|modify|change|replace|remove|add)\s+"
            r"((a|essa|desta|nessa|the|this)\s+)?"
            r"(imagem|image|foto|picture|photo)?\s*"
            r"(e\s+)?(para\s+)?"
        ),
        "improve": (
            r"(?i)^(por\s+favor\s+)?"
            r"(melhora|melhore|melhorar|aprimora|aprimore|upscale|enhance|"
            r"improve|refine)\s+"
            r"((a|essa|desta|nessa|the|this)\s+)?"
            r"(imagem|image|foto|picture|photo|qualidade|qualidade da imagem)?\s*"
        ),
    }

    pattern = patterns.get(mode, patterns["generate"])
    cleaned = re.sub(pattern, "", base).strip()

    cleaned = re.sub(
        r"(?i)^(a|uma|an|the)\s+(imagem|image|foto|picture)\s+(de|of|com|with)\s+",
        "",
        cleaned,
    ).strip()

    if len(cleaned) < 3:
        cleaned = base

    return cleaned


def parse_image_aspect_ratio(text: str) -> str:
    """Respeita dimensões em pedidos conversacionais; a Oficina sobrepõe."""
    content = (text or "").lower()
    match = re.search(r"(?<!\d)(1:1|16:9|9:16|4:3|3:4|3:2|2:3)(?!\d)", content)
    if match:
        return match.group(1)
    if re.search(r"\b(vertical|stories?|reels?|tiktok|shorts?)\b", content):
        return "9:16"
    if re.search(r"\b(horizontal|paisagem|widescreen|panor[aâ]mic[oa])\b", content):
        return "16:9"
    if re.search(r"\b(quadrad[oa]|square)\b", content):
        return "1:1"
    return "1:1"


SUPPORTED_ASPECT_RATIOS = ("1:1", "16:9", "9:16", "4:3", "3:4", "3:2", "2:3")
# Gama caps references at three to bound uploads and preprocessing work.
MAX_IMAGE_REFERENCES = 3
STYLE_DIRECTIVES = {
    "foto": "Fotografia realista, profundidade de campo natural, texturas nítidas.",
    "ilustração": "Ilustração autoral, formas expressivas, traços e cores coerentes.",
    "3d": "Render 3D, materiais bem definidos, iluminação de estúdio.",
    "anime": "Arte anime, desenho expressivo, linhas limpas e sombreamento em células.",
    "aquarela": "Pintura em aquarela, pigmentos translúcidos, bordas suaves.",
    "pixel art": "Pixel art, grade de pixels nítida, paleta limitada, sem suavização.",
    "minimalista": "Composição minimalista, poucos elementos, formas simples, espaço negativo.",
    "neon/cyberpunk": "Neon/Cyberpunk, luzes neon, atmosfera tecnológica, contrastes cromáticos.",
    "neon": "Neon, luzes coloridas, atmosfera tecnológica e contraste cromático.",
}


def closest_aspect_ratio(w: int, h: int) -> str:
    if w <= 0 or h <= 0:
        return "1:1"
    return min(SUPPORTED_ASPECT_RATIOS,
               key=lambda ratio: abs(int(ratio.split(":")[0]) / int(ratio.split(":")[1]) - w / h))


def requested_image_aspect_ratio(text: str) -> str | None:
    """None means no explicit dimension (a portrait subject is not a dimension)."""
    if re.search(r"(?i)(?<!\d)(?:1:1|16:9|9:16|4:3|3:4|3:2|2:3)(?!\d)|"
                 r"\b(?:vertical|stories?|reels?|tiktok|shorts?|horizontal|paisagem|"
                 r"widescreen|panor[aâ]mic[oa]|quadrad[oa]|square)\b", text or ""):
        return parse_image_aspect_ratio(text)
    return None


def select_image_aspect_ratio(ui_ratio: str | None, text: str, has_reference: bool) -> str:
    return (ui_ratio if ui_ratio in SUPPORTED_ASPECT_RATIOS else None) or requested_image_aspect_ratio(text) or ("auto_ref" if has_reference else "1:1")


def fallback_image_size(model: str, ratio: str) -> str:
    """Documented GPT Image 2 sizes, with standard-size support for older models."""
    w, h = map(int, ratio.split(":"))
    if "gpt-image-2" in model:
        return {"1:1": "1024x1024", "16:9": "1536x864", "9:16": "864x1536",
                "4:3": "1536x1152", "3:4": "1152x1536", "3:2": "1536x1024",
                "2:3": "1024x1536"}[ratio]
    if "dall-e-3" in model:
        return "1792x1024" if w > h else "1024x1792" if h > w else "1024x1024"
    return "1536x1024" if w > h else "1024x1536" if h > w else "1024x1024"


async def _post_image_with_retry(client, url, *, headers, payload):
    response = await client.post(url, headers=headers, json=payload)
    if response.status_code in {429, 502, 503, 504} or (
        response.status_code == 401 and "user not found" in response.text.casefold()
    ):
        await asyncio.sleep(0.6)
        response = await client.post(url, headers=headers, json=payload)
    # Transport timeouts propagate: a request may already have been billed.
    return response


async def generate_image(
    prompt: str,
    *,
    model: Optional[str] = None,
    aspect_ratio: str = "1:1",
    reference_images: Optional[list[dict[str, str]]] = None,
    timeout: float = 120.0,
) -> dict[str, Any]:
    """
    Chama OpenRouter POST /api/v1/images
    Retorno: { ok, mime, base64, model, error? }
    """
    if settings.PROVIDER != "openrouter":
        return {
            "ok": False,
            "error": "Geração de imagem requer LLM_PROVIDER=openrouter",
        }
    if not settings.OPENROUTER_API_KEY:
        return {"ok": False, "error": "OPENROUTER_API_KEY não configurada"}

    model_id = (model or getattr(settings, "IMAGE_GEN_MODEL", None) or DEFAULT_IMAGE_MODEL).strip()
    url = f"{settings.OPENROUTER_BASE_URL}/images"
    headers = {
        "Authorization": f"Bearer {settings.OPENROUTER_API_KEY}",
        "Content-Type": "application/json",
        "HTTP-Referer": settings.OPENROUTER_HTTP_REFERER or settings.APP_URL or "https://gama.app",
        "X-Title": settings.OPENROUTER_APP_TITLE or "Gama",
    }
    payload = {
        "model": model_id,
        "prompt": prompt[:8000],
        "aspect_ratio": aspect_ratio,
    }

    if len(reference_images or []) > MAX_IMAGE_REFERENCES:
        return {"ok": False, "error": "Use no máximo 3 imagens de referência.", "model": model_id}
    if reference_images:
        from .image_analyzer.preprocessor import prepare_for_edit
        try:
            prepared = [prepare_for_edit(base64.b64decode(image.get("data") or "", validate=True),
                                         str(image.get("name") or "imagem"))
                        for image in reference_images]
        except (ValueError, OSError) as exc:
            return {"ok": False, "error": f"Não foi possível preparar a referência: {exc}", "model": model_id}
        reference = prepared[0]
        if aspect_ratio == "auto_ref":
            aspect_ratio = closest_aspect_ratio(reference.width, reference.height)
        payload["input_references"] = [
            {"type": "image_url", "image_url": {"url": f"data:{image.mime};base64,{image.data}"}}
            for image in prepared
        ]
    if aspect_ratio not in SUPPORTED_ASPECT_RATIOS:
        aspect_ratio = "1:1"
    payload["aspect_ratio"] = aspect_ratio

    _usage_owner = usage_owner()
    try:
        _budget_hold = reserve_budget(_usage_owner, category="image")
    except BudgetExceeded as exc:
        return {"ok": False, "error": str(exc), "model": model_id, "budget_blocked": True}
    try:
        async with httpx.AsyncClient(timeout=timeout) as client:
            r = await _post_image_with_retry(client, url, headers=headers, payload=payload)
            if r.status_code == 404 and not reference_images:
                r = await _post_image_with_retry(
                    client, f"{settings.OPENROUTER_BASE_URL}/images/generations",
                    headers=headers,
                    payload={"model": model_id, "prompt": prompt[:8000], "n": 1,
                             "size": fallback_image_size(model_id, aspect_ratio)},
                )
            if not r.is_success:
                logger.warning("image gen fail %s: %s", r.status_code, r.text[:400])
                if r.status_code == 401:
                    detail = r.text.casefold()
                    if "user not found" in detail:
                        error = (
                            "O OpenRouter recusou a autenticação da geração de imagem "
                            "(HTTP 401: User not found). Confira se OPENROUTER_API_KEY "
                            "no servidor é uma chave ativa da conta OpenRouter; se a "
                            "chave estiver correta, tente novamente mais tarde."
                        )
                    else:
                        error = (
                            "O OpenRouter recusou a autenticação da geração de imagem "
                            "(HTTP 401). Confira se OPENROUTER_API_KEY no servidor é "
                            "uma chave ativa da conta OpenRouter."
                        )
                else:
                    error = f"OpenRouter imagem HTTP {r.status_code}: {r.text[:240]}"
                return {
                    "ok": False,
                    "error": error,
                    "model": model_id,
                }
            data = r.json()
            if _usage_owner:
                try:
                    record_usage(_usage_owner, provider="openrouter", category="image",
                                 model=model_id, usage=data.get("usage") or {},
                                 generation_id=data.get("id"))
                except (OSError, sqlite3.Error, ValueError, RuntimeError) as exc:
                    logger.warning("Falha ao registrar custo da imagem: %s", type(exc).__name__)
    except Exception as e:
        logger.exception("image gen network")
        return {"ok": False, "error": str(e), "model": model_id}
    finally:
        try:
            release_budget(_budget_hold)
        except (OSError, sqlite3.Error, ValueError):
            logger.warning("Reserva de imagem não pôde ser liberada")

    b64 = None
    mime = "image/png"
    items = data.get("data") or data.get("images") or []
    if isinstance(items, list) and items:
        item = items[0] if isinstance(items[0], dict) else {}
        b64 = item.get("b64_json") or item.get("b64") or item.get("base64")
        if not b64 and item.get("url") and str(item["url"]).startswith("data:"):
            m = re.match(r"data:([^;]+);base64,(.+)", str(item["url"]), re.S)
            if m:
                mime = m.group(1)
                b64 = m.group(2)
        if item.get("mime") or item.get("media_type"):
            mime = str(item.get("mime") or item.get("media_type"))
    if not b64 and isinstance(data.get("b64_json"), str):
        b64 = data["b64_json"]

    if not b64:
        return {
            "ok": False,
            "error": "Resposta sem imagem em base64",
            "model": model_id,
            "raw_keys": list(data.keys()) if isinstance(data, dict) else [],
        }

    return {
        "ok": True,
        "mime": mime,
        "base64": b64,
        "model": model_id,
        "prompt": prompt[:8000],
        "aspect_ratio": aspect_ratio,
    }
