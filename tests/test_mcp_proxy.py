import io
import json
import sys
import urllib.error
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import rag_mcp_server


class _FakeHTTPResp:
    def __init__(self, payload: dict):
        self._data = json.dumps(payload).encode("utf-8")

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False

    def read(self):
        return self._data


def test_proxy_formats_hits_pages_and_referenced_by(monkeypatch):
    monkeypatch.delenv("RAG_MCP_DIRECT", raising=False)

    def fake_urlopen(req, timeout=60):
        return _FakeHTTPResp({
            "results": [
                {
                    "project_id": "p1",
                    "source": "spec.md",
                    "matched_refs": ["1.2.3"],
                    "headers": "Spec > 1.2.3",
                    "text": "Contractor shall install BMS.",
                }
            ],
            "notes": ["[note 1]"],
            "referenced_by": {"1.2.3": {"tq.md": 2}},
            "pages": [{"source": "spec.pdf", "page_number": 4, "score": 0.875}],
        })

    monkeypatch.setattr("urllib.request.urlopen", fake_urlopen)
    out = rag_mcp_server.search_shared_knowledge("1.2.3", project_id="p1", include_pages=True)
    assert "[note 1]" in out
    assert "[Project: p1 | Source: spec.md | Exact ref match: 1.2.3 | Section: Spec > 1.2.3]" in out
    assert "Contractor shall install BMS." in out
    assert "Page matches (page-image similarity):" in out
    assert "- spec.pdf p.4 (similarity 0.875)" in out
    assert "Referenced by:" in out
    assert "- 1.2.3: tq.md (2)" in out


def test_auto_wake_launches_app_silently_and_retries(monkeypatch, tmp_path):
    monkeypatch.delenv("RAG_MCP_DIRECT", raising=False)
    fake_app = tmp_path / "RAGStudio.app"
    fake_app.mkdir()
    monkeypatch.setenv("APP_BUNDLE_PATH", str(fake_app))

    launched = []

    def fake_run(cmd, **kwargs):
        launched.append(cmd)
        class _R:
            returncode = 0
        return _R()

    monkeypatch.setattr("subprocess.run", fake_run)
    monkeypatch.setattr("time.sleep", lambda _s: None)

    search_calls = 0
    health_calls = 0

    def fake_urlopen(req, timeout=60):
        nonlocal search_calls, health_calls
        url = req.full_url if hasattr(req, "full_url") else str(req)
        if url.endswith("/api/search"):
            search_calls += 1
            if search_calls == 1:
                raise urllib.error.URLError(ConnectionRefusedError(61, "Connection refused"))
            return _FakeHTTPResp({
                "results": [{"project_id": "global", "source": "g.md", "text": "Ready"}],
                "notes": [],
                "referenced_by": {},
                "pages": [],
            })
        if url.endswith("/api/health"):
            health_calls += 1
            if health_calls == 1:
                raise urllib.error.URLError(ConnectionRefusedError(61, "Starting"))
            return _FakeHTTPResp({"qdrant": "ok", "ollama": "ok"})
        raise AssertionError(f"Unexpected URL: {url}")

    monkeypatch.setattr("urllib.request.urlopen", fake_urlopen)
    out = rag_mcp_server.search_shared_knowledge("ready")
    assert launched == [["open", "-g", "-j", "-a", str(fake_app), "--args", "--background"]]
    assert health_calls >= 2
    assert search_calls == 2
    assert "Ready" in out


def test_auto_wake_missing_bundle_returns_friendly_error(monkeypatch, tmp_path):
    monkeypatch.delenv("RAG_MCP_DIRECT", raising=False)
    missing_app = tmp_path / "DoesNotExist.app"
    monkeypatch.setenv("APP_BUNDLE_PATH", str(missing_app))

    def fake_urlopen(req, timeout=60):
        url = req.full_url if hasattr(req, "full_url") else str(req)
        assert url.endswith("/api/search"), f"Expected /api/search only, got {url}"
        raise urllib.error.URLError(ConnectionRefusedError(61, "Connection refused"))

    monkeypatch.setattr("urllib.request.urlopen", fake_urlopen)
    out = rag_mcp_server.search_shared_knowledge("anything")
    assert out.startswith("[Search failed]")
    assert "RAG Studio" in out


def test_direct_mode_escape_hatch(monkeypatch):
    monkeypatch.setenv("RAG_MCP_DIRECT", "1")
    from rag_engine import rag_core
    monkeypatch.setattr(
        rag_core,
        "search_full",
        lambda q, **kw: {
            "hits": [{"project_id": "global", "source": "direct.md", "text": f"direct:{q}"}],
            "notes": [],
            "referenced_by": {},
            "pages": [],
        },
    )
    out = rag_mcp_server.search_shared_knowledge("hello")
    assert "direct:hello" in out
