import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import rag_config
import rag_core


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
