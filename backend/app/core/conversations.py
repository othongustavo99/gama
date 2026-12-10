"""
Conversas sincronizadas por usuário (Android / Windows / etc.).

Arquivos: data/conversations/{user_id}/{conversation_id}.json
O arquivo único legado é migrado sem ser descartado até a cópia atômica concluir.
"""

from __future__ import annotations

import json
import os
import re
import sqlite3
import tempfile
import threading
import uuid
from contextlib import closing, contextmanager
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional


def _data_dir() -> Path:
    env = os.getenv("DATA_DIR", "").strip()
    if env:
        return Path(env)
    return Path(__file__).resolve().parents[2] / "data"


_lock = threading.Lock()


class ConversationDeleted(ValueError):
    """Uma cópia antiga tentou gravar um ID definitivamente excluído."""


def _utc_now() -> str:
    return datetime.now(timezone.utc).isoformat()


def _metadata(message: dict) -> dict:
    result = {key: value for key in ("sourcesJson", "artifactsJson")
              if isinstance(value := message.get(key), str) and 0 < len(value) <= 100_000}
    if message.get("isTruncated") is True:
        result["isTruncated"] = True
    return result


def _saved_variants(message: dict) -> tuple[list, list]:
    texts = list(message.get("variants") or [message["content"]])
    metadata = list(message.get("variantMetadata") or [{} for _ in texts])
    selected = message.get("selectedVariantIndex", 0)
    if 0 <= selected < len(metadata):
        metadata[selected] = _metadata(message)
    return texts, metadata


def _merge_legacy_variants(previous: dict, incoming: dict) -> None:
    old, saved = _saved_variants(previous)
    old_selection = previous.get("selectedVariantIndex", 0)
    texts = incoming.get("variants")
    if not texts:
        text = incoming["content"]
        if text == previous["content"]:
            texts, selected = old, old_selection
        elif old.count(text) == 1:
            texts, selected = old, old.index(text)
        else:
            texts = [*old[-11:], text]
            selected = len(texts) - 1
        incoming.update(variants=texts, selectedVariantIndex=selected)
    selected = incoming["selectedVariantIndex"]
    same_order = old == texts
    metadata = []
    for i, text in enumerate(texts):
        if same_order:
            slot = i
        elif old.count(text) == texts.count(text) == 1:
            slot = old.index(text)
        else:
            slot = None
        value = saved[slot] if slot is not None else {}
        if i == selected:
            if slot is not None and slot != old_selection:
                incoming.update(sourcesJson=value.get("sourcesJson", ""), artifactsJson=value.get("artifactsJson", ""),
                                isTruncated=value.get("isTruncated", False))
            else:
                value = _metadata(incoming)
        metadata.append(value)
    incoming["variantMetadata"] = metadata


def _same_delivery(previous: dict, incoming: dict) -> bool:
    if any(previous.get(key) != incoming.get(key) for key in ("role", "content")):
        return False
    if bool(previous.get("isTruncated")) != bool(incoming.get("isTruncated")):
        return False
    for key in ("sourcesJson", "artifactsJson"):
        old, new = previous.get(key) or "[]", incoming.get(key) or "[]"
        if old != new:
            try:
                if json.loads(old) != json.loads(new):
                    return False
            except (TypeError, ValueError):
                return False
    return True


def _merge_client_message(previous: dict, incoming: dict) -> None:
    if previous.get("variantMetadata") and "variantMetadata" not in incoming and incoming["role"] == "assistant":
        _merge_legacy_variants(previous, incoming)
    attempt = previous.get("generationAttemptId")
    if (attempt and previous.get("selectedVariantIndex", 0) == incoming.get("selectedVariantIndex", 0)
            and _same_delivery(previous, incoming)):
        incoming["generationAttemptId"] = attempt


def _safe_user_id(user_id: Optional[str]) -> str:
    uid = (user_id or "default").strip() or "default"
    uid = re.sub(r"[^\w\-\.@]+", "_", uid)[:120]
    return uid or "default"


def _parse_ts(value: Any) -> datetime:
    if value is None:
        return datetime.min.replace(tzinfo=timezone.utc)
    if isinstance(value, (int, float)):
        # epoch ms or s
        ts = float(value)
        if ts > 1e12:
            ts = ts / 1000.0
        try:
            return datetime.fromtimestamp(ts, tz=timezone.utc)
        except (OverflowError, OSError, ValueError):
            return datetime.min.replace(tzinfo=timezone.utc)
    s = str(value).strip()
    if not s:
        return datetime.min.replace(tzinfo=timezone.utc)
    try:
        if s.endswith("Z"):
            s = s[:-1] + "+00:00"
        dt = datetime.fromisoformat(s)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt
    except Exception:
        return datetime.min.replace(tzinfo=timezone.utc)


class ConversationStore:
    # Nenhuma conversa é descartada automaticamente durante um upsert.
    # Não corte mensagens antigas: o cliente pode sincronizar conversas extensas.
    # O controle de tráfego/paginação deve acontecer na API, não apagando dados.

    def __init__(self, user_id: Optional[str] = None):
        self.user_id = _safe_user_id(user_id)
        self.path = _data_dir() / "conversations" / f"{self.user_id}.json"
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.conversations_dir = self.path.with_suffix("")
        self.conversations_dir.mkdir(parents=True, exist_ok=True)
        with _lock:
            self._migrate_legacy_file()

    def _conversation_path(self, conversation_id: str) -> Path:
        safe_id = re.sub(r"[^\w.-]+", "_", str(conversation_id))[:180]
        if not safe_id or safe_id in {".", ".."}:
            raise ValueError("id de conversa inválido")
        return self.conversations_dir / f"{safe_id}.json"

    @contextmanager
    def _deletions(self, *, write: bool = False):
        # O registro e os arquivos são da mesma conta e do mesmo volume.
        # O lock SQLite ordena DELETE e PUT mesmo em processos diferentes.
        with closing(sqlite3.connect(self.conversations_dir / "deletions.sqlite3",
                                     timeout=15)) as db, db:
            db.execute("CREATE TABLE IF NOT EXISTS deleted (id TEXT PRIMARY KEY)")
            if write:
                db.execute("BEGIN IMMEDIATE")
            yield db

    def deleted_ids(self) -> set[str]:
        with self._deletions() as db:
            return {row[0] for row in db.execute("SELECT id FROM deleted")}

    @staticmethod
    def _atomic_json_write(path: Path, data: dict) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp_name = tempfile.mkstemp(
            prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent)
        )
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(data, f, ensure_ascii=False, indent=2)
                f.flush()
                try:
                    os.fsync(f.fileno())
                except OSError:
                    pass
            os.replace(tmp_name, path)
        finally:
            try:
                os.unlink(tmp_name)
            except FileNotFoundError:
                pass

    def _migrate_legacy_file(self) -> None:
        """Migra o arquivo antigo sem removê-lo até gravar cada conversa."""
        if not self.path.exists():
            return
        try:
            with open(self.path, "r", encoding="utf-8") as f:
                data = json.load(f)
            conversations = data.get("conversations", {}) if isinstance(data, dict) else {}
            if not isinstance(conversations, dict):
                return
            for item in conversations.values():
                if isinstance(item, dict) and item.get("id"):
                    target = self._conversation_path(str(item["id"]))
                    with self._deletions(write=True) as db:
                        if (not target.exists() and not db.execute(
                            "SELECT 1 FROM deleted WHERE id=?", (item["id"],)
                        ).fetchone()):
                            self._atomic_json_write(target, item)
            # Todas as conversas já estão gravadas atomicamente em seus arquivos.
            self.path.unlink(missing_ok=True)
        except (OSError, ValueError, TypeError, json.JSONDecodeError):
            # Mantém o original intacto se a migração estiver incompleta.
            return

    def _read(self) -> dict:
        data = {"user_id": self.user_id, "conversations": {}}
        try:
            with open(self.path, "r", encoding="utf-8") as f:
                legacy = json.load(f)
            if isinstance(legacy, dict) and isinstance(legacy.get("conversations"), dict):
                data["conversations"].update(legacy["conversations"])
        except (OSError, ValueError, TypeError):
            pass
        try:
            for path in self.conversations_dir.glob("*.json"):
                try:
                    with open(path, "r", encoding="utf-8") as f:
                        item = json.load(f)
                    if isinstance(item, dict) and item.get("id"):
                        data["conversations"][str(item["id"])] = item
                except (OSError, ValueError, TypeError):
                    # Uma conversa danificada não apaga as outras.
                    continue
        except OSError:
            pass
        for cid in self.deleted_ids():
            data["conversations"].pop(cid, None)
        return data

    def _read_conversation(self, conversation_id: str) -> Optional[dict]:
        with self._deletions() as db:
            if db.execute("SELECT 1 FROM deleted WHERE id=?", (conversation_id,)).fetchone():
                return None
        try:
            with open(self._conversation_path(conversation_id), "r", encoding="utf-8") as f:
                item = json.load(f)
            return item if isinstance(item, dict) else None
        except FileNotFoundError:
            pass
        except (OSError, ValueError, TypeError):
            return None
        # Fallback during a partial legacy migration; never rewrites the source.
        try:
            with open(self.path, "r", encoding="utf-8") as f:
                legacy = json.load(f)
            item = (legacy.get("conversations") or {}).get(conversation_id)
            return item if isinstance(item, dict) else None
        except (OSError, ValueError, TypeError):
            return None

    def _write(self, data: dict) -> None:
        from .account_privacy import deletion_status
        if deletion_status(self.user_id) != "active":
            raise PermissionError("Conta excluída: não é permitido salvar conversas")
        self.path.parent.mkdir(parents=True, exist_ok=True)
        data["user_id"] = self.user_id
        data["updated_at"] = _utc_now()
        self._atomic_json_write(self.path, data)

    def _write_conversation(self, item: dict) -> None:
        # Uma geração iniciada antes da exclusão nunca pode recriar uma conversa
        # após a lápide ter sido gravada pela Fase 1B.
        from .account_privacy import deletion_status
        if deletion_status(self.user_id) != "active":
            raise PermissionError("Conta excluída: não é permitido salvar conversas")
        # Versão opaca que muda a cada gravação confirmada. Diferente de
        # updatedAt, não depende do relógio do telefone e inclui tombstones,
        # edições de mensagem e alterações de metadados.
        item["user_id"] = self.user_id
        item["syncRevision"] = uuid.uuid4().hex
        with self._deletions(write=True) as db:
            if db.execute("SELECT 1 FROM deleted WHERE id=?", (item["id"],)).fetchone():
                raise ConversationDeleted("Esta conversa foi excluída")
            self._atomic_json_write(self._conversation_path(item["id"]), item)

    def list_conversations(self, include_messages: bool = True) -> List[dict]:
        with _lock:
            convs = self._read().get("conversations", {})
            items = list(convs.values())
            items.sort(
                key=lambda c: _parse_ts(c.get("updatedAt") or c.get("updated_at")),
                reverse=True,
            )
            if not include_messages:
                out = []
                for c in items:
                    copy = dict(c)
                    msgs = copy.get("messages") or []
                    copy["messageCount"] = len(msgs)
                    copy.pop("messages", None)
                    out.append(copy)
                return out
            return items

    def get(self, conversation_id: str) -> Optional[dict]:
        with _lock:
            return self._read_conversation(conversation_id)

    def upsert(self, payload: dict) -> dict:
        """
        Cria ou atualiza uma conversa com mensagens.
        payload: id, title, isPinned, createdAt, updatedAt, messages[]
        """
        cid = str(payload.get("id") or "").strip()
        if not cid:
            raise ValueError("id obrigatório")

        title = (payload.get("title") or "Nova conversa").strip() or "Nova conversa"
        is_pinned = bool(payload.get("isPinned", payload.get("is_pinned", False)))
        created_at = payload.get("createdAt") or payload.get("created_at") or _utc_now()
        updated_at = payload.get("updatedAt") or payload.get("updated_at") or _utc_now()

        raw_msgs = payload.get("messages") or []
        messages: List[dict] = []
        if isinstance(raw_msgs, list):
            for m in raw_msgs:
                if not isinstance(m, dict):
                    continue
                mid = str(m.get("id") or "").strip()
                role = str(m.get("role") or "").strip()
                content = str(m.get("content") or "")
                if not mid or role not in {"user", "assistant", "system"}:
                    continue
                if not content.strip():
                    continue
                messages.append(self._normalize_message(cid, m))

        item = {
            "id": cid,
            "title": title[:200],
            "isPinned": is_pinned,
            "createdAt": created_at
            if isinstance(created_at, str)
            else _utc_now(),
            "updatedAt": updated_at
            if isinstance(updated_at, str)
            else _utc_now(),
            "messages": messages,
            "mode": payload.get("mode"),
        }

        with _lock:
            existing = self._read_conversation(cid)
            if existing:
                deleted = set(existing.get("deletedMessageIds") or [])
                deleted.update(item.get("deletedMessageIds") or [])
                merged = {
                    str(message.get("id")): message
                    for message in existing.get("messages", [])
                    if str(message.get("id")) not in deleted
                }
                for message in messages:
                    mid = str(message.get("id"))
                    if mid in deleted:
                        continue
                    previous = merged.get(mid)
                    if previous is None or _parse_ts(previous.get("timestamp")) <= _parse_ts(message.get("timestamp")):
                        if previous:
                            _merge_client_message(previous, message)
                        merged[mid] = message
                item["messages"] = sorted(
                    merged.values(), key=lambda message: (_parse_ts(message.get("timestamp")), str(message.get("id")))
                )
                # Tombstones não devem expirar: um aparelho offline pode voltar
                # após meses e não pode ressuscitar mensagens excluídas.
                item["deletedMessageIds"] = sorted(deleted)
                incoming_is_current = (
                    _parse_ts(item.get("updatedAt")) >= _parse_ts(existing.get("updatedAt"))
                )
                if not incoming_is_current:
                    for key in ("title", "isPinned", "createdAt", "updatedAt"):
                        item[key] = existing.get(key, item[key])
                    item["mode"] = existing.get("mode")
                elif item["mode"] is None:
                    # Clientes antigos não conhecem 'mode'; não apague Oficina.
                    item["mode"] = existing.get("mode")

            self._write_conversation(item)
            return item

    def update_metadata(self, conversation_id: str, updates: dict) -> bool:
        """Altera apenas os metadados, sem reserializar/truncar as mensagens."""
        with _lock:
            item = self._read_conversation(conversation_id)
            if item is None:
                return False
            incoming_updated_at = updates.get("updatedAt")
            if incoming_updated_at is not None and (
                _parse_ts(incoming_updated_at) < _parse_ts(item.get("updatedAt"))
            ):
                # Protege título/pin/modo alterados em outro dispositivo.
                return True
            for key in ("title", "isPinned", "mode"):
                if key in updates:
                    value = updates[key]
                    if key == "title":
                        value = str(value or "Nova conversa").strip()[:200] or "Nova conversa"
                    elif key == "isPinned":
                        value = bool(value)
                    item[key] = value
            item["updatedAt"] = incoming_updated_at or _utc_now()
            self._write_conversation(item)
            return True

    def upsert_message(self, conversation_id: str, payload: dict, message: dict,
                       *, generation_attempt_id: str | None = None) -> dict:
        """Mescla uma mensagem por ID e grava só o arquivo desta conversa."""
        with _lock:
            existing = self._read_conversation(conversation_id) or {
                "id": conversation_id,
                "title": payload.get("title") or "Nova conversa",
                "isPinned": bool(payload.get("isPinned", False)),
                "createdAt": payload.get("createdAt") or _utc_now(),
                "updatedAt": payload.get("updatedAt") or _utc_now(),
                "messages": [],
                "deletedMessageIds": [],
            }
            normalized = self._normalize_message(conversation_id, message)
            if generation_attempt_id:
                normalized["generationAttemptId"] = generation_attempt_id
            deleted = set(existing.get("deletedMessageIds") or [])
            if normalized["id"] not in deleted:
                messages = list(existing.get("messages") or [])
                by_id = {str(m.get("id")): i for i, m in enumerate(messages)}
                old_index = by_id.get(normalized["id"])
                if old_index is None:
                    messages.append(normalized)
                elif generation_attempt_id:
                    previous = messages[old_index]
                    variants, metadata = _saved_variants(previous)
                    prior_attempt = previous.get("generationAttemptId")
                    if not _same_delivery(previous, normalized) or (prior_attempt and prior_attempt != generation_attempt_id):
                        variants.append(normalized["content"])
                        metadata.append(_metadata(normalized))
                        selected = len(variants) - 1
                    else:
                        selected = previous.get("selectedVariantIndex", 0)
                        metadata[selected] = _metadata(normalized)
                    normalized.update(timestamp=previous["timestamp"], variants=variants[-12:],
                                      variantMetadata=metadata[-12:],
                                      selectedVariantIndex=max(0, selected - max(0, len(variants) - 12)))
                    messages[old_index] = normalized
                elif _parse_ts(messages[old_index].get("timestamp")) <= _parse_ts(normalized.get("timestamp")):
                    _merge_client_message(messages[old_index], normalized)
                    messages[old_index] = normalized
                existing["messages"] = messages
            for key in ("title", "isPinned", "createdAt", "updatedAt"):
                if key in payload and payload[key] is not None:
                    existing[key] = payload[key]
            existing["updatedAt"] = max(
                str(existing.get("updatedAt") or ""),
                str(payload.get("updatedAt") or _utc_now()),
            )
            self._write_conversation(existing)
            return existing

    def delete_messages(self, conversation_id: str, message_ids: List[str]) -> Optional[dict]:
        with _lock:
            item = self._read_conversation(conversation_id)
            if item is None:
                return None
            deleted = set(item.get("deletedMessageIds") or [])
            deleted.update(str(message_id) for message_id in message_ids if message_id)
            item["deletedMessageIds"] = sorted(deleted)
            item["messages"] = [
                m for m in item.get("messages", []) if str(m.get("id")) not in deleted
            ]
            item["updatedAt"] = _utc_now()
            self._write_conversation(item)
            return item

    def _normalize_message(self, cid: str, m: dict) -> dict:
        mid = str(m.get("id") or "").strip()
        role = str(m.get("role") or "").strip()
        content = str(m.get("content") or "")
        if not mid or role not in {"user", "assistant", "system"}:
            raise ValueError("mensagem inválida")
        normalized = {
            "id": mid,
            "role": role,
            "content": content,
            "conversationId": cid,
            "timestamp": m.get("timestamp") or m.get("createdAt") or _utc_now(),
        }
        metadata = m.get("attachmentMetadataJson")
        if isinstance(metadata, str) and len(metadata) <= 100_000:
            normalized["attachmentMetadataJson"] = metadata
        raw_variants = m.get("variants")
        if isinstance(raw_variants, list):
            try:
                selected = int(m.get("selectedVariantIndex") or 0)
            except (TypeError, ValueError):
                selected = 0
            selected = max(0, min(selected, len(raw_variants) - 1))
            indices = list(range(max(0, len(raw_variants) - 12), len(raw_variants)))
            if indices and selected < indices[0]:
                indices[0] = selected
            normalized["variants"] = [str(raw_variants[i])[:250_000] for i in indices]
            normalized["selectedVariantIndex"] = indices.index(selected) if indices else 0
            snapshots = m.get("variantMetadata")
            if role == "assistant" and isinstance(snapshots, list) and indices:
                normalized["variantMetadata"] = [
                    _metadata(m) if i == selected else
                    _metadata(snapshots[i]) if i < len(snapshots) and isinstance(snapshots[i], dict) else {}
                    for i in indices
                ]
        normalized["isTruncated"] = bool(m.get("isTruncated", False))
        sources_json = m.get("sourcesJson")
        if isinstance(sources_json, str) and len(sources_json) <= 100_000:
            normalized["sourcesJson"] = sources_json
        artifacts_json = m.get("artifactsJson")
        if isinstance(artifacts_json, str) and len(artifacts_json) <= 100_000:
            normalized["artifactsJson"] = artifacts_json
        return normalized

    def delete(self, conversation_id: str) -> bool:
        with _lock:
            self._mark_deleted(conversation_id)
            return True

    def _mark_deleted(self, conversation_id: str) -> None:
        path = self._conversation_path(conversation_id)
        # Confirmar o marcador antes de apagar o conteúdo. Um retry termina
        # a limpeza se o processo cair entre as duas operações.
        with self._deletions(write=True) as db:
            db.execute("INSERT OR IGNORE INTO deleted(id) VALUES (?)", (conversation_id,))
        path.unlink(missing_ok=True)

    def clear(self) -> None:
        with _lock:
            for cid in self._read()["conversations"]:
                self._mark_deleted(cid)
            for path in self.conversations_dir.glob("*.json"):
                path.unlink(missing_ok=True)
            self.path.unlink(missing_ok=True)
            self.path.with_suffix(".json.migrated").unlink(missing_ok=True)


_stores: Dict[str, ConversationStore] = {}
_stores_lock = threading.Lock()


def get_conversation_store(user_id: Optional[str] = None) -> ConversationStore:
    uid = _safe_user_id(user_id)
    with _stores_lock:
        store = _stores.get(uid)
        # O volume pode ter mudado ou a conta pode ter sido apagada e reaberta.
        expected = _data_dir() / "conversations" / uid
        if store is None or store.conversations_dir != expected or not expected.is_dir():
            _stores[uid] = ConversationStore(uid)
        return _stores[uid]
