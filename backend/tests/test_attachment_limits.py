"""Contrato de seleção e leitura de anexos usados pelo chat."""
import io
from zipfile import ZipFile

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from app.config import settings
from app.core.document_builder import store
from app.core.identity import current_user_id
from app.routes import extract, media, project
from app.routes._upload import MIB, attachment_limits


@pytest.fixture
def client(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    monkeypatch.setattr(settings, "MAX_UPLOAD_MB", 100)
    monkeypatch.setattr(settings, "MAX_BODY_MB", 105)
    monkeypatch.setattr(store, "_MAX_FILE_BYTES", 100 * MIB)
    monkeypatch.setattr(store, "_MAX_TOTAL_BYTES", 1024 * MIB)
    app = FastAPI()
    for router in (project.router, media.router, extract.router):
        app.include_router(router)
    app.dependency_overrides[current_user_id] = lambda: "attachment_test"
    with TestClient(app) as session:
        yield session


def test_capabilities_match_compose_and_analyzer(client, monkeypatch):
    response = client.get("/project/attachments/capabilities")
    assert response.status_code == 200
    policy = response.json()
    assert policy["version"] == 1
    assert policy["upload_bytes"][".zip"] == 100 * MIB
    assert policy["upload_bytes"][".pdf"] == 100 * MIB
    assert policy["upload_bytes"][".mp4"] == 50 * MIB
    assert policy["max_body_bytes"] == 105 * MIB
    assert policy["max_images"] == settings.MAX_IMAGES
    assert policy["max_image_b64_chars"] == settings.MAX_IMAGE_B64_CHARS
    monkeypatch.setattr(settings, "MAX_UPLOAD_MB", 300)
    monkeypatch.setattr(settings, "MAX_BODY_MB", 305)
    assert attachment_limits()["upload_bytes"][".zip"] == 200 * MIB
    monkeypatch.setattr(store, "_MAX_FILE_BYTES", 8 * MIB)
    assert attachment_limits()["upload_bytes"][".webm"] == 8 * MIB


@pytest.mark.parametrize("url,ext", [
    ("/project/ingest", ".zip"), ("/project/ingest/pdf", ".pdf"),
    ("/project/ingest/docx", ".docx"), ("/media/videos", ".mov"),
])
def test_file_over_body_budget_rejected_even_without_app(client, monkeypatch, url, ext):
    monkeypatch.setattr(settings, "MAX_BODY_MB", 1)
    limit = attachment_limits()["upload_bytes"][ext]
    assert 0 < limit < MIB
    response = client.post(url, files={"file": ("x" + ext, b"x" * (limit + 1))})
    assert response.status_code == 413


def test_video_limit_cannot_override_installation_limit(client, monkeypatch):
    monkeypatch.setattr(settings, "MAX_UPLOAD_MB", 1)
    raw = b"\x00\x00\x00\x18ftyp" + bytes(MIB - 8)
    url = "/media/videos"
    assert client.post(url, files={"file": ("x.mp4", raw + b"x")}).status_code == 413
    assert client.post(url, files={"file": ("x.mp4", raw)}).status_code == 200
    assert client.post(url, files={"file": ("x.webm", raw)}).status_code == 400
    assert client.post(url, files={"file": ("x.avi", raw)}).status_code == 415


@pytest.mark.parametrize("url,name", [
    ("/project/ingest", "x.zip"), ("/project/ingest/pdf", "x.pdf"),
    ("/project/ingest/docx", "x.docx"), ("/extract", "x.pdf"), ("/extract", "x.zip"),
])
def test_corrupted_upload_is_a_client_error(client, url, name):
    response = client.post(url, files={"file": (name, b"not a file" * 15)})
    assert response.status_code == 400
    assert "project_id" not in response.json()


def test_real_zip_and_docx_are_indexed(client):
    for url, name, entry, content in [
        ("/project/ingest", "x.zip", "main.py", "print('hello')"),
        ("/project/ingest/docx", "x.docx", "word/document.xml",
         '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
         '<w:body><w:p><w:r><w:t>Exemplo</w:t></w:r></w:p></w:body></w:document>'),
    ]:
        buffer = io.BytesIO()
        with ZipFile(buffer, "w") as archive:
            archive.writestr(entry, content)
        response = client.post(url, files={"file": (name, buffer.getvalue())})
        assert response.status_code == 200, response.text
        assert response.json()["project_id"]


def test_password_protected_pdf_is_a_client_error(client):
    from pypdf import PdfWriter

    buffer = io.BytesIO()
    writer = PdfWriter()
    writer.add_blank_page(width=200, height=200)
    writer.encrypt("teste")
    writer.write(buffer)
    for url in ("/project/ingest/pdf", "/extract"):
        response = client.post(url, files={"file": ("protegido.pdf", buffer.getvalue())})
        assert response.status_code == 400
        assert "senha" in response.json()["detail"]
