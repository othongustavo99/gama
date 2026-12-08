"""Consulta autenticada ao histórico de gerações de longa duração."""
from fastapi import APIRouter, Depends, HTTPException

from ..core.identity import current_user_id
from ..core.long_jobs import for_attempt, get, list_jobs
from ..core.conversations import get_conversation_store

router = APIRouter(prefix="/jobs", tags=["jobs"])


@router.get("")
async def job_list(user_id: str = Depends(current_user_id)):
    return {"ok": True, "jobs": list_jobs(user_id)}


@router.get("/{job_id}")
async def job_detail(job_id: str, user_id: str = Depends(current_user_id)):
    item = get(user_id, job_id)
    if item is None:
        raise HTTPException(404, "Trabalho não encontrado")
    return {"ok": True, "job": item}


@router.get("/attempts/{attempt_id}")
async def attempt_detail(attempt_id: str, user_id: str = Depends(current_user_id)):
    job = for_attempt(user_id, attempt_id)
    if job is None:
        raise HTTPException(404, "Tentativa não encontrada")
    result = None
    if job["status"] == "completed" and job["conversation_id"]:
        conversation = get_conversation_store(user_id).get(job["conversation_id"])
        if conversation:
            result = next((m for m in conversation.get("messages") or []
                           if isinstance(m, dict) and m.get("id") == job["message_id"] and m.get("role") == "assistant"
                           and m.get("generationAttemptId") == attempt_id), None)
    return {"job": job, "result": result}
