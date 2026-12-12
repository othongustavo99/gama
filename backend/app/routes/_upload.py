"""Leitura de uploads limitada por configuração central do backend."""

from __future__ import annotations

from fastapi import HTTPException, UploadFile

from ..config import settings
from ..core.code_analyzer.extractor import MAX_ZIP_BYTES
from ..core.document_builder.store import artifact_file_limit

MIB = 1024 * 1024
_CHUNK = MIB
VIDEO_EXTENSIONS = (".mp4", ".m4v", ".mov", ".webm", ".mkv")


def upload_limit() -> int:
    # Um arquivo por requisição. Reserva espaço para cabeçalhos e delimitadores.
    return min(settings.MAX_UPLOAD_MB * MIB, settings.MAX_BODY_MB * MIB - 16 * 1024)


def attachment_limits() -> dict:
    limit = upload_limit()
    return {
        "version": 1,
        "max_body_bytes": settings.MAX_BODY_MB * MIB,
        "max_images": max(0, settings.MAX_IMAGES),
        "max_image_b64_chars": max(0, settings.MAX_IMAGE_B64_CHARS),
        "upload_bytes": {
            ".zip": min(limit, MAX_ZIP_BYTES),
            ".pdf": limit,
            ".docx": limit,
            **{ext: min(limit, 50 * MIB, artifact_file_limit()) for ext in VIDEO_EXTENSIONS},
        },
    }


async def read_upload_limited(file: UploadFile, limit: int | None = None) -> bytes:
    """Lê um arquivo em blocos e recusa assim que ultrapassar o limite efetivo."""
    effective_limit = upload_limit()
    if limit is not None:
        effective_limit = min(effective_limit, max(1, int(limit)))
    message = f"Arquivo acima do limite de {effective_limit / MIB:g} MiB."
    # Starlette preenche size após o parsing multipart. Economiza a cópia em
    # memória quando o anexo já excede o máximo permitido.
    if getattr(file, "size", None) is not None and file.size > effective_limit:
        raise HTTPException(413, message)
    buf = bytearray()
    while True:
        chunk = await file.read(_CHUNK)
        if not chunk:
            break
        if len(buf) + len(chunk) > effective_limit:
            raise HTTPException(413, message)
        buf.extend(chunk)
    return bytes(buf)
