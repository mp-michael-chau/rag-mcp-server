"""Persistent configuration loader/saver for the RAG workflow.

Precedence: environment variables > rag_config.json > built-in defaults.
"""

import json
import os
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

DEFAULT_BASE_DIR = Path(__file__).resolve().parent.parent

DEFAULTS: dict[str, Any] = {
    "api_port": 8100,
    "qdrant_mode": "local",
    "qdrant_path": "qdrant_local",
    "qdrant_host": "localhost",
    "qdrant_port": 6333,
    "ollama_host": "http://localhost:11434",
    "embed_model": "bge-m3",
    "page_embed_model": "embeddinggemma-2",
    "vl_model": "qwen3.8:27b-mlx",
    "enable_visual": True,
    "docling_pipeline": "standard",
    "app_bundle_path": "/Applications/RAGStudio.app",
    "data_dir": "",
}

ENV_MAP: dict[str, tuple[str, type]] = {
    "api_port": ("API_PORT", int),
    "qdrant_mode": ("QDRANT_MODE", str),
    "qdrant_path": ("QDRANT_PATH", str),
    "qdrant_host": ("QDRANT_HOST", str),
    "qdrant_port": ("QDRANT_PORT", int),
    "ollama_host": ("OLLAMA_HOST", str),
    "embed_model": ("EMBED_MODEL", str),
    "page_embed_model": ("PAGE_EMBED_MODEL", str),
    "vl_model": ("VL_MODEL", str),
    "enable_visual": ("ENABLE_VISUAL", bool),
    "docling_pipeline": ("DOCLING_PIPELINE", str),
    "app_bundle_path": ("APP_BUNDLE_PATH", str),
    "data_dir": ("RAG_DATA_DIR", str),
}


def config_path(base_dir: Path | str | None = None) -> Path:
    root = Path(base_dir) if base_dir is not None else DEFAULT_BASE_DIR
    return root / "rag_config.json"


def _coerce_bool(val: Any) -> bool:
    if isinstance(val, bool):
        return val
    if isinstance(val, str):
        return val.strip().lower() not in ("0", "false", "no", "off", "")
    return bool(val)


def validate_config(cfg: dict[str, Any]) -> dict[str, Any]:
    out = dict(DEFAULTS)
    for key in DEFAULTS:
        if key in cfg and cfg[key] is not None:
            out[key] = cfg[key]
    out["api_port"] = int(out["api_port"])
    if not (1 <= out["api_port"] <= 65535):
        raise ValueError(f"api_port must be 1..65535, got {out['api_port']}")
    out["qdrant_port"] = int(out["qdrant_port"])
    if not (1 <= out["qdrant_port"] <= 65535):
        raise ValueError(f"qdrant_port must be 1..65535, got {out['qdrant_port']}")
    if out["qdrant_mode"] not in ("local", "server"):
        raise ValueError(f"qdrant_mode must be 'local' or 'server', got {out['qdrant_mode']!r}")
    out["enable_visual"] = _coerce_bool(out["enable_visual"])
    for str_key in (
        "qdrant_path",
        "qdrant_host",
        "ollama_host",
        "embed_model",
        "page_embed_model",
        "vl_model",
        "docling_pipeline",
        "app_bundle_path",
        "data_dir",
    ):
        out[str_key] = str(out[str_key]).strip()
    out["ollama_host"] = out["ollama_host"].rstrip("/")
    parsed = urlparse(out["ollama_host"])
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        raise ValueError(f"ollama_host must be an http(s) URL, got {out['ollama_host']!r}")
    return out


def load_file_config(base_dir: Path | str | None = None) -> dict[str, Any]:
    path = config_path(base_dir)
    if not path.is_file():
        return dict(DEFAULTS)
    with open(path, "r", encoding="utf-8") as f:
        raw = json.load(f)
    if not isinstance(raw, dict):
        raise ValueError("rag_config.json must contain a JSON object")
    return validate_config(raw)


def load_config(base_dir: Path | str | None = None) -> dict[str, Any]:
    cfg = load_file_config(base_dir)
    for key, (env_name, typ) in ENV_MAP.items():
        raw = os.getenv(env_name)
        if raw is None or raw == "":
            continue
        if typ is bool:
            cfg[key] = _coerce_bool(raw)
        elif typ is int:
            cfg[key] = int(raw)
        else:
            cfg[key] = raw
    return validate_config(cfg)


def save_config(updates: dict[str, Any], base_dir: Path | str | None = None) -> dict[str, Any]:
    path = config_path(base_dir)
    current = load_file_config(base_dir)
    for key, val in updates.items():
        if key not in DEFAULTS:
            raise ValueError(f"Unknown config key: {key!r}")
        if val is not None:
            current[key] = val
    validated = validate_config(current)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(validated, f, indent=2)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    return validated
