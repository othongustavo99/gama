"""
Extração de texto de arquivos (PDF, ZIP, texto) e descrição de imagens.
"""

from __future__ import annotations

import io
import logging
import zipfile

from fastapi import APIRouter, File, HTTPException, UploadFile
from ..core.code_analyzer.cleaner import is_sensitive_file
from ._upload import read_upload_limited

logger = logging.getLogger(__name__)
router = APIRouter(tags=["extract"])

MAX_BYTES = 50 * 1024 * 1024
MAX_CHARS = 120_000
IMAGE_EXTS = (".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".heic")


def _clip(text: str) -> str:
    text = text.strip()
    if len(text) <= MAX_CHARS:
        return text
    return text[:MAX_CHARS] + "\n\n…[texto cortado por tamanho]"


@router.post("/extract")
async def extract_file(file: UploadFile = File(...)):
    raw = await read_upload_limited(file, MAX_BYTES)
    if not raw:
        raise HTTPException(400, "O arquivo está vazio.")

    name = file.filename or "arquivo"
    lower = name.lower()

    try:
        if lower.endswith(".pdf"):
            text = _extract_pdf(raw)
            if not text.strip():
                raise HTTPException(400, "PDF sem texto extraível. Envie uma versão com texto selecionável.")
            return {"ok": True, "kind": "pdf", "name": name, "text": _clip(text)}

        if lower.endswith(".zip"):
            text = _extract_zip(raw)
            return {"ok": True, "kind": "zip", "name": name, "text": _clip(text)}

        if any(lower.endswith(ext) for ext in IMAGE_EXTS):
            text = await _describe_image(raw, name)
            return {"ok": True, "kind": "image", "name": name, "text": _clip(text)}

        if any(
            lower.endswith(ext)
            for ext in (
                ".txt",
                ".md",
                ".dart",
                ".py",
                ".json",
                ".yaml",
                ".yml",
                ".csv",
                ".js",
                ".ts",
                ".html",
                ".css",
                ".xml",
                ".sql",
            )
        ):
            text = raw.decode("utf-8", errors="replace")
            return {"ok": True, "kind": "text", "name": name, "text": _clip(text)}

        raise HTTPException(
            status_code=400,
            detail="Tipo não suportado. Use PDF, ZIP, imagem ou texto.",
        )
    except HTTPException:
        raise
    except zipfile.BadZipFile as exc:
        raise HTTPException(400, "ZIP inválido ou incompleto.") from exc
    except Exception as e:
        logger.exception("extract failed")
        raise HTTPException(status_code=500, detail="Falha na extração do arquivo.") from e


async def _describe_image(raw: bytes, name: str) -> str:
    """
    Descrição de imagem simplificada (sem OpenRouter).
    Retorna apenas metadados + orientação para o usuário descrever.
    """
    meta = _image_meta(raw, name)
    return (
        f"{meta}\n\n"
        "Descrição automática de imagem desativada (OpenRouter removido). "
        "Peça ao usuário para descrever o que vê na imagem."
    )



def _image_meta(raw: bytes, name: str) -> str:
    w = h = None
    try:
        # PNG
        if raw[:8] == b"\x89PNG\r\n\x1a\n" and len(raw) >= 24:
            w = int.from_bytes(raw[16:20], "big")
            h = int.from_bytes(raw[20:24], "big")
        # JPEG SOF
        elif raw[:2] == b"\xff\xd8":
            i = 2
            while i < len(raw) - 8:
                if raw[i] != 0xFF:
                    i += 1
                    continue
                marker = raw[i + 1]
                if marker in (0xC0, 0xC1, 0xC2):
                    h = int.from_bytes(raw[i + 5 : i + 7], "big")
                    w = int.from_bytes(raw[i + 7 : i + 9], "big")
                    break
                length = int.from_bytes(raw[i + 2 : i + 4], "big")
                i += 2 + length
    except Exception:
        pass
    size = f"{len(raw)} bytes"
    dim = f"{w}x{h}px" if w and h else "dimensão desconhecida"
    return f"[Imagem: {name} · {dim} · {size}]"


def _extract_pdf(raw: bytes) -> str:
    try:
        from pypdf import PdfReader
    except ImportError as e:
        raise RuntimeError("pypdf não instalado. Rode: pip install pypdf") from e

    try:
        reader = PdfReader(io.BytesIO(raw))
        if reader.is_encrypted and not reader.decrypt(""):
            raise ValueError("PDF protegido")
    except Exception as exc:
        raise HTTPException(400, "PDF inválido, incompleto ou protegido por senha.") from exc
    parts = []
    for i, page in enumerate(reader.pages):
        try:
            t = page.extract_text() or ""
        except Exception:
            t = ""
        if t.strip():
            parts.append(f"--- Página {i + 1} ---\n{t}")
    return "\n\n".join(parts) if parts else ""


def _extract_zip(raw: bytes) -> str:
    """Extrai conteúdo textual de um ZIP (fallback / endpoint /extract).

    Prioriza arquivos de código e configs; respeita limite de caracteres.
    """
    text_exts = {
        ".dart", ".py", ".js", ".ts", ".tsx", ".jsx",
        ".java", ".kt", ".kts", ".go", ".rs", ".swift", ".cs",
        ".rb", ".php", ".c", ".cpp", ".h", ".hpp",
        ".json", ".md", ".txt", ".yaml", ".yml", ".toml",
        ".html", ".css", ".xml", ".sql", ".sh", ".gradle",
        ".properties", ".ini", ".cfg", ".env",
    }
    skip_parts = ("__macosx", ".git/", ".venv/", "node_modules/", "__pycache__/",
                  ".dart_tool/", ".gradle/", "build/", "dist/")
    parts: list[str] = []
    total = 0
    file_count = 0
    with zipfile.ZipFile(io.BytesIO(raw)) as zf:
        # primeiro: lista de paths (árvore)
        all_names = []
        for info in zf.infolist():
            if info.is_dir():
                continue
            name = info.filename.replace("\\", "/")
            low = name.lower()
            if any(s in low for s in skip_parts) or is_sensitive_file(name):
                continue
            all_names.append(name)
        if all_names:
            sample = "\n".join(f"- {n}" for n in all_names[:80])
            header = f"[ZIP: {len(all_names)} arquivos]\nPaths (amostra):\n{sample}\n"
            parts.append(header)
            total += len(header)

        for info in zf.infolist():
            if info.is_dir():
                continue
            name = info.filename.replace("\\", "/")
            low = name.lower()
            if any(s in low for s in skip_parts) or is_sensitive_file(name):
                continue
            if not any(low.endswith(ext) for ext in text_exts):
                continue
            if info.file_size > 2_000_000:
                continue
            try:
                data = zf.read(info)
                text = data.decode("utf-8", errors="replace")
            except Exception:
                continue
            if not text.strip():
                continue
            block = f"### {name}\n```\n{text}\n```"
            if total + len(block) > MAX_CHARS:
                parts.append("…[limite do ZIP — peça um arquivo específico pelo path]")
                break
            parts.append(block)
            total += len(block)
            file_count += 1
            if file_count >= 40:
                parts.append("…[limite de arquivos no extract rápido]")
                break
    return "\n\n".join(parts) if parts else "(ZIP sem arquivos de texto legíveis)"
