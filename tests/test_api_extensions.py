import io
import json
import sys
import threading
import time
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import api.app as api_app
from rag_engine import rag_core


def _wait_job(client: TestClient, job_id: str, timeout: float = 5.0) -> dict:
    deadline = time.time() + timeout
    while time.time() < deadline:
        res = client.get(f"/api/jobs/{job_id}")
        assert res.status_code == 200
        data = res.json()
        if data["status"] in ("done", "error"):
            return data
        time.sleep(0.05)
    raise TimeoutError(f"Job {job_id} did not finish within {timeout}s")


@pytest.fixture
def isolated_env(tmp_path, monkeypatch):
    inbox = tmp_path / "pdf_inbox"
    review = tmp_path / "md_review"
    docs = tmp_path / "my_shared_docs"
    pages = tmp_path / "pages"
    local_db = tmp_path / "qdrant_local"
    for d in (inbox, review, docs, pages):
        d.mkdir()

    monkeypatch.setattr(rag_core, "BASE_DIR", tmp_path)
    monkeypatch.setattr(rag_core, "DATA_DIR", tmp_path)
    monkeypatch.setattr(rag_core, "PDF_INBOX_DIR", str(inbox))
    monkeypatch.setattr(rag_core, "MD_REVIEW_DIR", str(review))
    monkeypatch.setattr(rag_core, "DOCS_DIR", str(docs))
    monkeypatch.setattr(rag_core, "PAGES_DIR", str(pages))
    monkeypatch.setattr(rag_core, "EMBED_MODEL", "bge-m3")
    monkeypatch.setattr(rag_core, "PAGE_EMBED_MODEL", "embeddinggemma-2")
    monkeypatch.setattr(rag_core, "VL_MODEL", "qwen3.8:27b-mlx")
    monkeypatch.setattr(rag_core, "QDRANT_MODE", "local")
    monkeypatch.setattr(rag_core, "QDRANT_PATH", str(local_db))
    monkeypatch.setattr(rag_core, "qdrant", rag_core.make_qdrant_client("local", str(local_db), "localhost", 6333))
    monkeypatch.setattr(rag_core, "embed_texts", lambda texts: [[0.1, 0.2, 0.3, 0.4] for _ in texts])
    monkeypatch.setattr(rag_core, "embed_page_images", lambda imgs: [[0.5, 0.6, 0.7, 0.8] for _ in imgs])
    monkeypatch.setattr(rag_core, "embed_page_query", lambda q: [0.5, 0.6, 0.7, 0.8])

    monkeypatch.setitem(api_app.STAGE_DIRS, "inbox", str(inbox))
    monkeypatch.setitem(api_app.STAGE_DIRS, "review", str(review))
    monkeypatch.setitem(api_app.STAGE_DIRS, "docs", str(docs))

    with TestClient(api_app.app) as client:
        yield {
            "client": client,
            "tmp_path": tmp_path,
            "inbox": inbox,
            "review": review,
            "docs": docs,
            "pages": pages,
        }


def test_health_reports_workspace_and_needs_initial_rebuild(isolated_env):
    client = isolated_env["client"]
    docs = isolated_env["docs"]
    (docs / "p1").mkdir()
    (docs / "p1" / "a.md").write_text("# A\nhello\n", encoding="utf-8")

    res = client.get("/api/health")
    assert res.status_code == 200
    body = res.json()
    assert body["qdrant_mode"] == "local"
    assert body["workspace_dir"] == str(isolated_env["tmp_path"])
    assert body["approved_docs_count"] == 1
    assert body["text_points_count"] == 0
    assert body["needs_initial_rebuild"] is True


def test_settings_put_updates_and_rejects_active_jobs(isolated_env):
    client = isolated_env["client"]
    res = client.get("/api/settings")
    assert res.status_code == 200
    assert res.json()["qdrant_mode"] == "local"

    res = client.put("/api/settings", json={"embed_model": "bge-m3-custom"})
    assert res.status_code == 200
    assert res.json()["requires_restart"] is False
    assert res.json()["settings"]["embed_model"] == "bge-m3-custom"

    res2 = client.put("/api/settings", json={"api_port": 8105})
    assert res2.status_code == 200
    assert res2.json()["requires_restart"] is True

    started = threading.Event()
    release = threading.Event()

    def blocker(ctx):
        started.set()
        release.wait(timeout=3)

    api_app.job_manager.submit("convert", blocker, target="hold-lock")
    assert started.wait(timeout=2)
    try:
        res_locked = client.put("/api/settings", json={"embed_model": "blocked"})
        assert res_locked.status_code == 409
    finally:
        release.set()


def test_inbox_pdf_serving_and_path_traversal_blocked(isolated_env):
    client = isolated_env["client"]
    inbox = isolated_env["inbox"]
    (inbox / "p1").mkdir()
    (inbox / "p1" / "spec.pdf").write_bytes(b"%PDF-1.4\n%fake\n")

    ok = client.get("/api/projects/p1/inbox/spec.pdf")
    assert ok.status_code == 200
    assert ok.headers["content-type"].startswith("application/pdf")

    bad_ext = client.get("/api/projects/p1/inbox/notes.txt")
    assert bad_ext.status_code == 400

    bad_path = client.get("/api/projects/p1/inbox/..secret.pdf")
    assert bad_path.status_code == 400


def test_flatten_and_rebuild_jobs(isolated_env):
    client = isolated_env["client"]
    inbox = isolated_env["inbox"]
    review = isolated_env["review"]
    docs = isolated_env["docs"]
    (inbox / "p1").mkdir()
    (review / "p1").mkdir()
    (docs / "p1").mkdir()

    # Pipe table in review
    (review / "p1" / "q.md").write_text(
        "# TQ\n\n| Item | Question | Reply |\n| --- | --- | --- |\n| Q1 | Why? | Because. |\n",
        encoding="utf-8",
    )
    job = client.post("/api/jobs", json={"type": "flatten", "project_id": "p1", "name": "q.md"})
    assert job.status_code == 201
    done = _wait_job(client, job.json()["id"])
    assert done["status"] == "done"
    flattened = (review / "p1" / "q.md").read_text(encoding="utf-8")
    assert "### Q1" in flattened

    # Document listing shows has_inbox_pdf / page_count
    from tests.visual_fakes import make_two_page_pdf
    (inbox / "p1" / "doc.pdf").write_bytes(make_two_page_pdf())
    (docs / "p1" / "doc.md").write_text("# Doc\nBody text\n", encoding="utf-8")
    listing = client.get("/api/projects/p1/documents").json()["documents"]
    doc_entry = next(d for d in listing if d["stage"] == "docs" and d["name"] == "doc.md")
    assert doc_entry["has_inbox_pdf"] is True
    assert doc_entry["inbox_pdf_name"] == "doc.pdf"

    # Rebuild text + rebuild pages
    j_text = client.post("/api/jobs", json={"type": "rebuild_text"})
    assert j_text.status_code == 201
    assert _wait_job(client, j_text.json()["id"])["status"] == "done"
    assert rag_core.collection_counts()["text_points_count"] >= 1

    j_pages = client.post("/api/jobs", json={"type": "rebuild_pages"})
    assert j_pages.status_code == 201
    assert _wait_job(client, j_pages.json()["id"])["status"] == "done"
    assert rag_core.collection_counts()["page_points_count"] == 2


def test_ollama_models_and_pull(isolated_env, monkeypatch):
    client = isolated_env["client"]

    class FakeResp:
        def __init__(self, lines):
            self._buf = io.BytesIO(b"\n".join(lines))

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def read(self):
            return self._buf.read()

        def __iter__(self):
            return iter(self._buf.getvalue().splitlines(keepends=True))

    def fake_urlopen(req, timeout=10):
        url = req.full_url if hasattr(req, "full_url") else str(req)
        if url.endswith("/api/tags"):
            return FakeResp([json.dumps({"models": [{"name": "bge-m3:latest", "size": 1234}]}).encode()])
        if url.endswith("/api/pull"):
            return FakeResp([
                json.dumps({"status": "downloading", "completed": 50, "total": 100}).encode(),
                json.dumps({"status": "success"}).encode(),
            ])
        raise AssertionError(f"Unexpected URL: {url}")

    monkeypatch.setattr("urllib.request.urlopen", fake_urlopen)

    models_res = client.get("/api/ollama/models")
    assert models_res.status_code == 200
    data = models_res.json()
    assert data["reachable"] is True
    assert data["configured"]["embed_model"]["installed"] is True
    assert data["configured"]["page_embed_model"]["installed"] is False

    pull_res = client.post("/api/ollama/pull", json={"model": "embeddinggemma-2"})
    assert pull_res.status_code == 201
    done = _wait_job(client, pull_res.json()["id"])
    assert done["status"] == "done"


def test_mcp_config_endpoint(isolated_env):
    client = isolated_env["client"]
    res = client.get("/api/mcp/config")
    assert res.status_code == 200
    body = res.json()
    assert "rag_mcp_server.py" in body["server_path"]
    assert "shared-rag" in body["snippet"]


def test_health_handles_invalid_ollama_host_gracefully(isolated_env, monkeypatch):
    client = isolated_env["client"]
    monkeypatch.setattr(rag_core, "OLLAMA_HOST", "not-a-valid-url")
    res = client.get("/api/health")
    assert res.status_code == 200
    assert res.json()["ollama"].startswith("down:")


def test_ollama_pull_throttles_duplicate_progress_events(isolated_env, monkeypatch):
    client = isolated_env["client"]

    class FakeResp:
        def __init__(self, lines):
            self._lines = lines

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def __iter__(self):
            return iter(self._lines)

    lines = [
        json.dumps({"status": "downloading", "completed": 50, "total": 100}).encode() + b"\n"
        for _ in range(20)
    ] + [json.dumps({"status": "success"}).encode() + b"\n"]

    monkeypatch.setattr("urllib.request.urlopen", lambda req, timeout=10: FakeResp(lines))

    q = api_app.job_manager.subscribe()
    try:
        pull_res = client.post("/api/ollama/pull", json={"model": "bge-m3"})
        assert pull_res.status_code == 201
        done = _wait_job(client, pull_res.json()["id"])
        assert done["status"] == "done"
        events = []
        while not q.empty():
            events.append(q.get_nowait())
        progress_events = [e for e in events if e["id"] == done["id"] and "50%" in e.get("progress", "")]
        assert len(progress_events) == 1
        assert events[-1]["status"] == "done"
    finally:
        api_app.job_manager.unsubscribe(q)
