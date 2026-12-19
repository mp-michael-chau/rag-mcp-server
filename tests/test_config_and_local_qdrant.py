import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from rag_engine import rag_config, rag_core


def test_config_precedence_env_over_file_over_defaults(tmp_path, monkeypatch):
    cfg_file = tmp_path / "rag_config.json"
    cfg_file.write_text(json.dumps({"embed_model": "from-file", "api_port": 8200}), encoding="utf-8")
    monkeypatch.setenv("EMBED_MODEL", "from-env")
    monkeypatch.delenv("API_PORT", raising=False)

    cfg = rag_config.load_config(tmp_path)
    assert cfg["embed_model"] == "from-env"
    assert cfg["api_port"] == 8200
    assert cfg["qdrant_mode"] == "local"
    assert cfg["docling_pipeline"] == "standard"


def test_save_config_validates_and_persists_atomically(tmp_path):
    saved = rag_config.save_config({"embed_model": "custom-embed", "enable_visual": False}, tmp_path)
    assert saved["embed_model"] == "custom-embed"
    assert saved["enable_visual"] is False
    on_disk = json.loads((tmp_path / "rag_config.json").read_text(encoding="utf-8"))
    assert on_disk["embed_model"] == "custom-embed"


def test_qdrant_local_mode_roundtrip(tmp_path, monkeypatch):
    docs_dir = tmp_path / "my_shared_docs"
    (docs_dir / "proj1").mkdir(parents=True)
    (docs_dir / "proj1" / "spec.md").write_text("# Spec\n### 1.2.3 Scope\nThe contractor shall provide BMS.\n")
    local_db = tmp_path / "qdrant_local"

    monkeypatch.setattr(rag_core, "BASE_DIR", tmp_path)
    monkeypatch.setattr(rag_core, "DOCS_DIR", str(docs_dir))
    monkeypatch.setattr(rag_core, "QDRANT_MODE", "local")
    monkeypatch.setattr(rag_core, "QDRANT_PATH", str(local_db))
    monkeypatch.setattr(rag_core, "qdrant", rag_core.make_qdrant_client("local", str(local_db), "localhost", 6333))
    monkeypatch.setattr(rag_core, "embed_texts", lambda texts: [[0.1, 0.2, 0.3, 0.4] for _ in texts])

    rag_core.ensure_collection()
    res = rag_core.ingest_file("proj1", "spec.md")
    assert res["status"] == "ingested" and res["chunks"] >= 1
    counts = rag_core.collection_counts()
    assert counts["text_points_count"] == res["chunks"]
    assert counts["approved_docs_count"] == 1

    out = rag_core.search_full("1.2.3", project_id="proj1", include_pages=False)
    assert out["hits"] and "1.2.3" in out["hits"][0]["matched_refs"]


def test_delete_points_noop_when_collection_missing(tmp_path, monkeypatch):
    local_db = tmp_path / "qdrant_fresh"
    monkeypatch.setattr(rag_core, "QDRANT_MODE", "local")
    monkeypatch.setattr(rag_core, "QDRANT_PATH", str(local_db))
    monkeypatch.setattr(rag_core, "qdrant", rag_core.make_qdrant_client("local", str(local_db), "localhost", 6333))

    rag_core.delete_points(project_id="p1")
    rag_core.delete_points(project_id="p1", source="a.md")


def test_reload_config_preserves_qdrant_when_connection_unchanged(tmp_path, monkeypatch):
    monkeypatch.setattr(rag_core, "BASE_DIR", tmp_path)
    lazy = rag_core._LazyQdrant()
    closed = []

    class FakeClient:
        def close(self):
            closed.append(True)

    monkeypatch.setattr(rag_core, "qdrant", lazy)
    monkeypatch.setattr(rag_core, "make_qdrant_client", lambda *a: FakeClient())
    rag_core.reload_config()
    first = lazy._get()
    # Changing embed_model only should not reset qdrant client
    rag_config.save_config({"embed_model": "other-model"}, tmp_path)
    rag_core.reload_config()
    assert lazy._get() is first
    assert closed == []

    # Changing qdrant_path should close old client and reset
    rag_config.save_config({"qdrant_path": "qdrant_local_2"}, tmp_path)
    rag_core.reload_config()
    assert closed == [True]
    assert lazy._get() is not first


def test_validate_config_ollama_host_scheme_and_trailing_slash():
    import pytest

    cfg = rag_config.validate_config({"ollama_host": "http://localhost:11434/"})
    assert cfg["ollama_host"] == "http://localhost:11434"

    with pytest.raises(ValueError):
        rag_config.validate_config({"ollama_host": "localhost:11434"})
    with pytest.raises(ValueError):
        rag_config.validate_config({"ollama_host": ""})


def test_openai_compatible_v1_embeddings(monkeypatch):
    import io

    assert rag_core.is_openai_compatible_host("http://127.0.0.1:8800/v1") is True
    assert rag_core.is_openai_compatible_host("http://127.0.0.1:11434") is False

    captured = {}

    class FakeResp(io.BytesIO):
        def __enter__(self):
            return self

        def __exit__(self, *args):
            pass

    def fake_urlopen(req, timeout=60):
        captured["url"] = req.full_url
        captured["body"] = json.loads(req.data.decode("utf-8"))
        return FakeResp(json.dumps({
            "object": "list",
            "data": [
                {"index": 1, "embedding": [0.3, 0.4]},
                {"index": 0, "embedding": [0.1, 0.2]},
            ],
        }).encode("utf-8"))

    monkeypatch.setattr(rag_core, "OLLAMA_HOST", "http://127.0.0.1:8800/v1")
    monkeypatch.setattr(rag_core, "EMBED_MODEL", "Qwen3-Embedding-4B-4bit-DWQ")
    monkeypatch.setattr(rag_core.urllib.request, "urlopen", fake_urlopen)

    vecs = rag_core.embed_texts(["a", "b"])
    assert captured["url"] == "http://127.0.0.1:8800/v1/embeddings"
    assert captured["body"] == {"model": "Qwen3-Embedding-4B-4bit-DWQ", "input": ["a", "b"]}
    assert vecs == [[0.1, 0.2], [0.3, 0.4]]
