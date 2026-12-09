# RAG Studio macOS Native App Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Migrate the local RAG + MCP workflow into a pure SwiftUI macOS native app (`RAGStudio.app`) backed by a managed local Python FastAPI engine with embedded Qdrant storage, preserving zero-edit compatibility with Kilo Code's `rag_mcp_server.py`.

**Architecture:** `RAGStudio.app` (macOS 14+ SwiftUI, App Sandbox OFF) supervises a single `.venv/bin/python -m uvicorn api.app:app` child process on `127.0.0.1:<port>` that owns embedded `qdrant_local/` storage exclusively. Closing the main window hides it while keeping the app alive in the Menu Bar; `rag_mcp_server.py` proxies `search_shared_knowledge` over HTTP to the backend and silently wakes the app with `open -g -j -a <bundle> --args --background` if it is not running.

**Tech Stack:** Python 3.11 (`.venv`), FastAPI, Uvicorn, `qdrant-client>=1.15` (local embedded mode), FastMCP, Docling, Swift 6 / SwiftUI, `PDFKit`, `WebKit` (`WKWebView`), `UserNotifications`, `ServiceManagement` (`SMAppService`), SwiftPM (`macos/Package.swift`).

**Spec:** [docs/superpowers/specs/2026-12-09-macos-native-app-design.md](../specs/2026-12-09-macos-native-app-design.md)

## Global Constraints

- Target platform: Apple Silicon (ARM64), macOS 14.0 Sonoma+, App Sandbox **disabled**.
- Python backend must be invoked as `.venv/bin/python -m uvicorn ...` (not `.venv/bin/uvicorn`, which may carry stale shebangs) and `pytest` via `.venv/bin/python -m pytest`.
- Single-process Qdrant Local rule: only the FastAPI backend process may open `qdrant_local/`; `rag_mcp_server.py` must never open `qdrant_local/` in normal proxy mode.
- Existing `kilo.json` command path and MCP tool contract (`Shared-RAG-Server`, `search_shared_knowledge(query, project_id, target_parents=3, ref=None, include_pages=False)`) must remain unchanged.
- Precedence for configuration: environment variables > `rag_config.json` > built-in defaults.
- Preserve existing `web/`, `docker-compose.yml`, `qdrant_storage/`, and existing unit tests (`tests/test_ref_ids.py`, `tests/test_rag_core_chunking.py`, `tests/test_visual_pages.py`) untouched and passing.
- `rag_config.json`, `qdrant_local/`, `macos/.build/`, and `macos/build/` must be gitignored.

## Review Focus

1. **Duplicate backend / stale `qdrant_local/` lock on launch:** When `RAGStudio.app` launches while another backend instance is already running on the configured port (or on a different workspace), `BackendManager` must inspect `GET /api/health` (`workspace_dir`) to attach safely when matching or surface a clear conflict error instead of double-opening `qdrant_local/`.
2. **Concurrent MCP auto-wake or missing app bundle:** When Kilo Code invokes `search_shared_knowledge` while the backend is down, missing `app_bundle_path` or health-poll timeout must return `[Search failed] ...` cleanly without crashing FastMCP, and launching with `--background` must never steal window focus or spawn a second app instance.
3. **Path traversal & active-job conflicts on new endpoints:** `GET /api/projects/{project_id}/inbox/{name}`, `PUT /api/settings`, and `flatten` jobs must enforce `check_project_id`, `safe_file_path`, and `409 Conflict` when active jobs block edits or settings changes.
4. **Unsaved edits & concurrent job locks in the Review Editor:** Switching files or closing with unsaved changes must prompt the user; active `convert`/`flatten` jobs targeting the file must lock Save/Approve; completing `Flatten Tables` must reload the updated Markdown into the editor.
5. **Fresh `qdrant_local/` migration & offline Ollama:** When `my_shared_docs/` has approved docs but `qdrant_local/` has 0 text chunks, `GET /api/health` must report `needs_initial_rebuild: true` so the UI surfaces a one-click Rebuild banner, and Ollama errors must degrade gracefully in health/models endpoints.

---

### Task 1: Configuration Persistence (`rag_config.py`) and Qdrant Local Mode (`rag_core.py`)

**Files:**
- Create: `rag_config.py`
- Modify: `rag_core.py:41-95`, `rag_core.py:223-278`, `.gitignore`
- Test: `tests/test_config_and_local_qdrant.py`

**Interfaces:**
- Produces in `rag_config.py`:
  - `DEFAULTS: dict[str, Any]`
  - `config_path(base_dir: Path | str | None = None) -> Path`
  - `load_config(base_dir: Path | str | None = None) -> dict[str, Any]`
  - `save_config(updates: dict[str, Any], base_dir: Path | str | None = None) -> dict[str, Any]`
- Produces in `rag_core.py`:
  - `QDRANT_MODE: str`, `QDRANT_PATH: str`, `API_PORT: int`, `DOCLING_PIPELINE: str`, `APP_BUNDLE_PATH: str`
  - `reload_config() -> dict[str, Any]`
  - `collection_counts() -> dict[str, int | None]` (returns `{"text_points_count": ..., "page_points_count": ..., "approved_docs_count": ...}`)

- [ ] **Step 1: Write failing tests for config precedence, atomic save, and Qdrant local mode**

Create `tests/test_config_and_local_qdrant.py`:
```python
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
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `.venv/bin/python -m pytest tests/test_config_and_local_qdrant.py -v`
Expected: FAIL (`ModuleNotFoundError: No module named 'rag_config'`).

- [ ] **Step 3: Implement `rag_config.py`**

Create `rag_config.py` with `DEFAULTS` matching the spec (`api_port: 8100`, `qdrant_mode: "local"`, `qdrant_path: "qdrant_local"`, `ollama_host: "http://localhost:11434"`, `embed_model: "bge-m3"`, `page_embed_model: "embeddinggemma-2"`, `vl_model: "qwen3.8:27b-mlx"`, `enable_visual: True`, `docling_pipeline: "standard"`, `app_bundle_path: "/Applications/RAGStudio.app"`), env overrides (`API_PORT`, `QDRANT_MODE`, `QDRANT_PATH`, `QDRANT_HOST`, `QDRANT_PORT`, `OLLAMA_HOST`, `EMBED_MODEL`, `PAGE_EMBED_MODEL`, `VL_MODEL`, `ENABLE_VISUAL`, `DOCLING_PIPELINE`, `APP_BUNDLE_PATH`), validation (`qdrant_mode in ("local", "server")`, `1 <= api_port <= 65535`), and atomic write via temp file + `os.replace`.

- [ ] **Step 4: Update `rag_core.py` and `.gitignore`**

In `rag_core.py`:
- Add `make_qdrant_client(mode, qdrant_path, host, port)` returning `QdrantClient(path=...)` when `mode == "local"` (creating directory if needed) and `QdrantClient(host=..., port=...)` when `mode == "server"`.
- Add `reload_config() -> dict[str, Any]` that reads `rag_config.load_config(BASE_DIR)` and updates `API_PORT`, `QDRANT_MODE`, `QDRANT_PATH`, `QDRANT_HOST`, `QDRANT_PORT`, `OLLAMA_HOST`, `EMBED_MODEL`, `PAGE_EMBED_MODEL`, `VL_MODEL`, `ENABLE_VISUAL`, `DOCLING_PIPELINE`, `APP_BUNDLE_PATH`. Call it at module import time.
- Guard `create_payload_index` in `ensure_collection()` and `ensure_page_collection()` only when `QDRANT_MODE != "local"` (local Qdrant filters work directly on payloads and emit noisy warnings on `create_payload_index`).
- Add `collection_counts()` returning exact counts for `COLLECTION_NAME`, `PAGE_COLLECTION_NAME`, and ingestible `.md`/`.txt` count in `DOCS_DIR`.

In `.gitignore`, add `rag_config.json`, `qdrant_local/`, `macos/.build/`, `macos/build/`.

- [ ] **Step 5: Run new and existing Python tests**

Run: `.venv/bin/python -m pytest tests/test_config_and_local_qdrant.py tests/test_ref_ids.py tests/test_rag_core_chunking.py tests/test_visual_pages.py -v`
Expected: PASS (all tests green).

- [ ] **Step 6: Commit**

```bash
git add rag_config.py rag_core.py .gitignore tests/test_config_and_local_qdrant.py
git commit -m "feat: add rag_config.json settings and Qdrant local mode support"
```

---

### Task 2: FastAPI Backend Extensions (`api/app.py` and `api/jobs.py`)

**Files:**
- Modify: `api/jobs.py:140-170`
- Modify: `api/app.py` (health, documents, jobs, settings, ollama, inbox PDF, mcp config)
- Test: `tests/test_api_extensions.py`

**Interfaces:**
- Consumes: `rag_config`, `rag_core.reload_config`, `rag_core.collection_counts`, `rag_core.make_qdrant_client`, `flatten_md_tables.flatten_file`
- Produces HTTP endpoints:
  - `GET /api/health` -> `{qdrant, ollama, qdrant_mode, backend_pid, workspace_dir, text_points_count, page_points_count, approved_docs_count, needs_initial_rebuild}`
  - `GET /api/settings`, `PUT /api/settings` -> config JSON + `{"requires_restart": bool}` (409 if active jobs)
  - `GET /api/ollama/models` -> `{"reachable": bool, "models": [...], "configured": {"embed_model": {"name", "installed"}, "page_embed_model": ..., "vl_model": ...}}`
  - `POST /api/ollama/pull` (`{"model": str}`) -> enqueues `ollama_pull` job returning `Job.to_dict()`
  - `POST /api/jobs` extended for `type` in `("convert", "ingest", "index_pages", "rebuild_text", "rebuild_pages", "flatten")`
  - `GET /api/projects/{project_id}/documents` extended with `has_inbox_pdf`, `inbox_pdf_name` (review & docs), `page_count` (docs)
  - `GET /api/projects/{project_id}/inbox/{name}` -> path-safe `FileResponse(media_type="application/pdf")`
  - `GET /api/mcp/config` -> `{"python_path", "server_path", "snippet"}`

- [ ] **Step 1: Write failing tests for all new/extended API routes and guardrails**

Create `tests/test_api_extensions.py` using `fastapi.testclient.TestClient(api.app.app)` with `tmp_path` dirs + in-memory/local `QdrantClient`:
- `test_health_reports_workspace_and_needs_initial_rebuild`: create an approved `.md` in `my_shared_docs/p1/a.md` with 0 text points -> `GET /api/health` returns `needs_initial_rebuild is True`, `workspace_dir == str(rag_core.BASE_DIR)`, `qdrant_mode == "local"`.
- `test_settings_put_updates_and_rejects_active_jobs`: `PUT /api/settings` updates `embed_model` and returns `requires_restart: False`; changing `api_port` returns `requires_restart: True`; when `job_manager` has an active job, `PUT /api/settings` returns `409`.
- `test_inbox_pdf_serving_and_path_traversal_blocked`: valid PDF returns `200` with `application/pdf`; `../secret.pdf` or non-PDF returns `400`.
- `test_flatten_and_rebuild_jobs`: `POST /api/jobs` with `type="flatten"` on a `md_review/p1/q.md` pipe table rewrites it to `###` blocks; `blocks_review_edit` returns `True` while a `flatten` job is active; `rebuild_text` and `rebuild_pages` jobs recreate collections and run full indexing (with mocked embedders).
- `test_ollama_models_and_pull`: mock `urllib.request.urlopen` for `/api/tags` and streaming `/api/pull`; verify `GET /api/ollama/models` marks installed vs missing and `POST /api/ollama/pull` completes job cleanly.
- `test_mcp_config_endpoint`: `GET /api/mcp/config` returns `snippet` containing `Shared-RAG` or `shared-rag` and valid `rag_mcp_server.py` command path.

- [ ] **Step 2: Run tests to verify they fail**

Run: `.venv/bin/python -m pytest tests/test_api_extensions.py -v`
Expected: FAIL (missing routes / missing fields).

- [ ] **Step 3: Update `api/jobs.py`**

In `api/jobs.py`:
- Add `has_active_jobs(self) -> bool` returning `any(j.status in ("queued", "running") for j in self._jobs.values())` under `self._lock`.
- Update `blocks_review_edit(self, project_id, review_name)` to inspect both `"convert"` and `"flatten"` active jobs.

- [ ] **Step 4: Implement API extensions in `api/app.py`**

Implement the endpoints and extensions listed in Interfaces:
- Validate `SettingsUpdate` (Pydantic `BaseModel` with optional fields matching `rag_config.DEFAULTS`), return `409` if `job_manager.has_active_jobs()`, compare `api_port`, `qdrant_mode`, `qdrant_path` to set `requires_restart`, save via `rag_config.save_config`, and call `rag_core.reload_config()`.
- Implement `rebuild_text` (delete + `ensure_collection()` + `ingest_all`), `rebuild_pages` (delete + `ensure_page_collection()` + `index_pages_all`), `flatten` (check `safe_file_path` if `name` given, run `flatten_md_tables.flatten_file`), and `ollama_pull` (stream NDJSON from `POST {OLLAMA_HOST}/api/pull` updating `ctx.set_progress`).
- Extend `GET /api/projects/{project_id}/documents` with `has_inbox_pdf`, `inbox_pdf_name`, and `page_count` (exact count in `PAGE_COLLECTION_NAME` when collection exists, else 0).
- Add `GET /api/projects/{project_id}/inbox/{name}` checking `check_project_id`, `safe_file_path`, and `.lower().endswith(".pdf")`.
- Add `GET /api/mcp/config` returning `sys.executable`, `str(rag_core.BASE_DIR / "rag_mcp_server.py")`, and formatted JSON snippet for `kilo.json`.

- [ ] **Step 5: Run tests to verify they pass**

Run: `.venv/bin/python -m pytest tests/test_api_extensions.py tests/test_config_and_local_qdrant.py -v`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add api/jobs.py api/app.py tests/test_api_extensions.py
git commit -m "feat(api): add settings, ollama management, rebuild/flatten jobs, and inbox PDF routes"
```

---

### Task 3: MCP HTTP Proxy & Silent Auto-Wake (`rag_mcp_server.py`)

**Files:**
- Modify: `rag_mcp_server.py`
- Test: `tests/test_mcp_proxy.py`

**Interfaces:**
- Consumes: `rag_config.load_config`, `GET /api/health`, `POST /api/search`
- Preserves: `mcp = FastMCP("Shared-RAG-Server")`, `@mcp.tool() def search_shared_knowledge(query: str, project_id: str = None, target_parents: int = 3, ref: str = None, include_pages: bool = False) -> str`

- [ ] **Step 1: Write failing tests for proxy formatting, auto-wake, and error handling**

Create `tests/test_mcp_proxy.py`:
- `test_proxy_formats_hits_pages_and_referenced_by`: mock `POST /api/search` response with `results`, `notes`, `referenced_by`, `pages` -> assert exact output matches original `rag_mcp_server.py` Markdown structure (`[Project: ... | Source: ... | Exact ref match: ... | Section: ...]`, `Page matches (page-image similarity):`, `Referenced by:`).
- `test_auto_wake_launches_app_silently_and_retries`: first `POST /api/search` raises `URLError(ConnectionRefusedError)`, mock `os.path.exists(app_bundle_path) -> True`, mock `subprocess.Popen`/`subprocess.run` to capture `["open", "-g", "-j", "-a", "/Applications/RAGStudio.app", "--args", "--background"]`, mock `GET /api/health` failing once then returning `200`, retry `POST /api/search` succeeds -> assert results returned.
- `test_auto_wake_missing_bundle_returns_friendly_error`: when `app_bundle_path` does not exist and backend is down, returns string starting with `"[Search failed]"` without raising.
- `test_direct_mode_escape_hatch`: with `RAG_MCP_DIRECT=1`, calls `rag_core.search_full` directly without HTTP.

- [ ] **Step 2: Run tests to verify they fail**

Run: `.venv/bin/python -m pytest tests/test_mcp_proxy.py -v`
Expected: FAIL.

- [ ] **Step 3: Refactor `rag_mcp_server.py`**

Update `rag_mcp_server.py`:
- Extract `_format_search_response(result: dict) -> str` (used by both HTTP proxy and `RAG_MCP_DIRECT=1`).
- Implement `_wake_and_wait(api_base: str, bundle_path: str, timeout: float = 15.0) -> bool` running `subprocess.run(["open", "-g", "-j", "-a", bundle_path, "--args", "--background"], check=False)` and polling `GET {api_base}/api/health` every `0.25s`.
- Implement `_post_search(api_base: str, payload: dict) -> dict` with `URLError` connection-refused detection triggering `_wake_and_wait` once and retrying.
- Keep `RAG_MCP_DIRECT=1` calling `rag_core.search_full` directly (lazy-importing `rag_core` only when `RAG_MCP_DIRECT=1` so proxy mode starts up in milliseconds without loading `qdrant_client` or touching `qdrant_local/`).

- [ ] **Step 4: Run tests to verify they pass**

Run: `.venv/bin/python -m pytest tests/test_mcp_proxy.py -v`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add rag_mcp_server.py tests/test_mcp_proxy.py
git commit -m "feat(mcp): proxy search through backend API with silent background app auto-wake"
```

---

### Task 4: SwiftUI Package, Data Models, API/SSE Client & BackendManager (`macos/`)

**Files:**
- Create: `macos/Package.swift`
- Create: `macos/Sources/RAGStudio/Models/Models.swift`
- Create: `macos/Sources/RAGStudio/Services/APIClient.swift`
- Create: `macos/Sources/RAGStudio/Services/SSEClient.swift`
- Create: `macos/Sources/RAGStudio/Services/BackendManager.swift`
- Create: `macos/Sources/RAGStudio/Services/NotificationService.swift`
- Create: `macos/Tests/RAGStudioTests/APIClientTests.swift`

**Interfaces:**
- `APIClient` (actor or `@MainActor` `Sendable` client wrapping all endpoints: `health()`, `listProjects()`, `createProject(_:)`, `deleteProject(_:)`, `listDocuments(projectId:)`, `uploadFiles(projectId:urls:overwrite:)`, `deleteDocument(projectId:stage:name:)`, `getReview(projectId:name:)`, `putReview(projectId:name:content:)`, `getDoc(projectId:name:)`, `approve(projectId:name:overwrite:)`, `inboxPDFURL(projectId:name:)`, `pageImageURL(projectId:relPath:)`, `createJob(type:projectId:name:)`, `listJobs(activeOnly:)`, `search(_:)`, `getSettings()`, `putSettings(_:)`, `getOllamaModels()`, `pullOllamaModel(_:)`, `getMCPConfig()`).
- `SSEClient`: connects to `GET /api/events`, parses `event: snapshot` and `event: job` SSE frames into `AsyncStream<SSEEvent>`, reconnects with backoff.
- `BackendManager` (`@Observable @MainActor`): manages `workspacePath`, `backendState` (`stopped | starting | running | error`), `health`, `jobs`, `consoleLogs` (ring buffer max 500 lines), `start()`, `stop()`, `restart()`, `isReviewLocked(projectId:fileName:)`, and triggers `NotificationService` on job completion/error.

- [ ] **Step 1: Scaffold `macos/Package.swift` and write failing Swift unit tests**

Create `macos/Package.swift` targeting `.macOS(.v14)` with executable target `RAGStudio` and test target `RAGStudioTests`.
Create `macos/Tests/RAGStudioTests/APIClientTests.swift` testing:
- Decoding `HealthResponse` (including `needsInitialRebuild`, `workspaceDir`, `qdrantMode`), `DocumentItem` (including `hasInboxPdf`, `inboxPdfName`, `pageCount`), `SearchResponse` (including `matchedRefs`, `referencedBy`, `pages`), `AppSettings`, `OllamaModelsResponse`.
- `SSEParser.feed(line:)` parsing `event: snapshot` and `event: job` multi-line SSE frames and ignoring `: ping` heartbeats.
- `BackendManager.resolveCommand(workspacePath:port:)` builds `[workspace/.venv/bin/python, "-m", "uvicorn", "api.app:app", "--host", "127.0.0.1", "--port", "<port>"]`.

- [ ] **Step 2: Run `swift test` to verify it fails**

Run: `cd macos && swift test`
Expected: FAIL (missing source types).

- [ ] **Step 3: Implement `Models.swift`, `APIClient.swift`, `SSEClient.swift`, `BackendManager.swift`, and `NotificationService.swift`**

Key implementation details:
- `Models.swift`: `Codable`, `Identifiable`, `Hashable` structs with `CodingKeys` matching Python snake_case JSON (`project_id`, `chunk_count`, `page_count`, `has_inbox_pdf`, `inbox_pdf_name`, `already_approved`, `convert_progress`, `matched_refs`, `referenced_by`, `page_image`, `page_number`, `needs_initial_rebuild`, etc.).
- `APIClient.swift`: `multipart/form-data` builder for `uploadFiles`, `APIError` capturing HTTP status code (e.g. `409` for overwrite/edit-lock handling) and `detail` message.
- `BackendManager.swift`:
  - Auto-detect workspace root on first run (walks up from executable path in dev or checks `/Users/...` fallback; if missing `.venv/bin/python`, marks state `.needsWorkspace` so UI presents an `NSOpenPanel` picker).
  - Before spawning `Process()`, probes `GET /api/health`: if 200 and `workspace_dir` matches, attaches as external running backend; if 200 and `workspace_dir` differs, enters `.error("Port \(port) is in use by another workspace: \(health.workspaceDir)")` without touching `qdrant_local/`.
  - Spawns `Process` with `QDRANT_MODE=local`, pipes `stdout`/`stderr` into 500-line ring buffer, polls `/api/health` up to 15s, then opens `SSEClient` stream.
  - `stop()` sends `SIGTERM` and waits briefly before `terminate()`.

- [ ] **Step 4: Run `swift test` to verify it passes**

Run: `cd macos && swift test`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add macos/Package.swift macos/Sources/RAGStudio/Models macos/Sources/RAGStudio/Services macos/Tests
git commit -m "feat(macos): add SwiftPM package, API/SSE clients, and BackendManager"
```

---

### Task 5: App Lifecycle, Menu Bar, Auto-Wake Handling & Main Navigation

**Files:**
- Create: `macos/Sources/RAGStudio/RAGStudioApp.swift`
- Create: `macos/Sources/RAGStudio/Views/MenuBarPopoverView.swift`
- Create: `macos/Sources/RAGStudio/Views/ContentView.swift`
- Create: `macos/Sources/RAGStudio/Views/WorkspaceSetupView.swift`

**Interfaces:**
- Consumes: `BackendManager`, `APIClient`
- Navigation destinations: `enum SidebarItem: Hashable { case search, jobs, project(String) }`

- [ ] **Step 1: Implement `RAGStudioApp.swift` and `AppDelegate`**

In `RAGStudioApp.swift`:
- Use `@NSApplicationDelegateAdaptor(AppDelegate.self)` to:
  - Detect `--background` in `CommandLine.arguments`; when present, hide main window at startup and stay in Menu Bar (`NSApp.setActivationPolicy(.regular)` kept so Dock/window work when opened later, or close/orderOut initial window immediately without activating).
  - Implement `applicationShouldHandleReopen(_:hasVisibleWindows:)` to show/focus main window when Dock icon is clicked.
  - Implement `applicationShouldTerminate(_:)` to intercept Quit when `backend.hasActiveJobs` is true (shows `NSAlert` confirmation) and call `backend.stop()` cleanly on exit.
  - Intercept main window close (`NSWindowDelegate.windowShouldClose`) to `orderOut(nil)` instead of terminating.
- Define scenes:
  - `Window("RAG Studio", id: "main")` hosting `ContentView`
  - `MenuBarExtra` showing live icon (`circle.fill` green/orange/red or active spinner badge) and `MenuBarPopoverView`
  - `Settings` scene (`Cmd+,`) hosting placeholder or `SettingsView` (completed in Task 7)

- [ ] **Step 2: Implement `MenuBarPopoverView.swift`, `WorkspaceSetupView.swift`, and `ContentView.swift`**

- `MenuBarPopoverView`: Engine status, Ollama status, active job card + progress bar, `Open RAG Studio` (calls `openWindow(id: "main")` + `NSApp.activate(ignoringOtherApps: true)`), `Restart Engine`, `Quit RAG Studio`.
- `WorkspaceSetupView`: shown when `workspacePath` has no `.venv/bin/python`; lets user choose folder via `NSOpenPanel`.
- `ContentView`: `NavigationSplitView`:
  - Sidebar: `Search`, `Jobs` (with live count badge), `Projects` (`global` pinned, sorted projects with file counts, `+ New Project` sheet, `Delete Project` context menu with confirmation).
  - Detail: Top health/Ollama alert strip if down, `needsInitialRebuild` migration banner (`Rebuild Text Index` + `Index Pages` buttons) when `health?.needsInitialRebuild == true`, switching between `SearchView`, `JobsView`, and `ProjectDetailView`.

- [ ] **Step 3: Build and verify**

Run: `cd macos && swift build && swift test`
Expected: Build succeeds with 0 errors and all tests pass.

- [ ] **Step 4: Commit**

```bash
git add macos/Sources/RAGStudio/RAGStudioApp.swift macos/Sources/RAGStudio/Views/MenuBarPopoverView.swift macos/Sources/RAGStudio/Views/ContentView.swift macos/Sources/RAGStudio/Views/WorkspaceSetupView.swift
git commit -m "feat(macos): add app lifecycle, MenuBarExtra, and NavigationSplitView shell"
```

---

### Task 6: Project Detail, Upload/Drag-Drop, PDFKit Side-by-Side Review & Approved Doc Viewer

**Files:**
- Create: `macos/Sources/RAGStudio/Views/ProjectDetailView.swift`
- Create: `macos/Sources/RAGStudio/Views/PDFKitView.swift`
- Create: `macos/Sources/RAGStudio/Views/MarkdownTextView.swift`
- Create: `macos/Sources/RAGStudio/Views/MarkdownPreviewView.swift`
- Create: `macos/Sources/RAGStudio/Views/ReviewEditorView.swift`
- Create: `macos/Sources/RAGStudio/Views/ApprovedDocView.swift`

**Interfaces:**
- Consumes: `APIClient`, `BackendManager`
- `ReviewEditorView(projectId: String, fileName: String, hasInboxPDF: Bool, inboxPDFName: String?)`
- `ApprovedDocView(projectId: String, fileName: String, hasInboxPDF: Bool, inboxPDFName: String?)`

- [ ] **Step 1: Implement `PDFKitView.swift`, `MarkdownTextView.swift`, and `MarkdownPreviewView.swift`**

- `PDFKitView`: `NSViewRepresentable` wrapping `PDFKit.PDFView` (`autoScales = true`, `displayMode = .singlePageContinuous`, zoom +/- and page jump toolbar).
- `MarkdownTextView`: `NSViewRepresentable` wrapping `NSScrollView` + `NSTextView` (monospace font, disables smart quotes/dashes so Markdown stays valid, fast on 500-page specs).
- `MarkdownPreviewView`: `NSViewRepresentable` wrapping `WKWebView` converting Markdown (headings, lists, code blocks, GFM pipe tables) into clean styled HTML supporting system light/dark mode (`@media (prefers-color-scheme: dark)`).

- [ ] **Step 2: Implement `ProjectDetailView.swift`**

- Toolbar: `Add Files…` (`NSOpenPanel` multi-select `.pdf/.xlsx/.xlsm/.csv/.md/.txt`), `Convert All`, `Ingest All`, `Index Pages`, `Reveal in Finder`.
- `.onDrop(of: [.fileURL], ...)`: uploads dropped files, prompts with overwrite confirmation if API returns `409 Conflict`, refreshes list.
- Segmented tabs `Inbox | Review | Approved Docs` displaying badges (`Approved`, `done_pages/total_pages`, `chunk_count`, `page_count`) and per-row action buttons (`Convert`, `Review`, `Flatten Tables`, `View`, `Re-ingest`, `Index Pages`, `Delete`).
- Auto-refreshes project documents when SSE reports a terminal (`done`/`error`) job affecting this project.

- [ ] **Step 3: Implement `ReviewEditorView.swift` and `ApprovedDocView.swift`**

- `ReviewEditorView`:
  - `HSplitView`: shows `PDFKitView` on left only when `hasInboxPDF` is true and `inboxPDFName != nil`; Markdown editor (`Edit | Preview`) on right.
  - Tracks `isDirty` (`content != savedContent`); prompts before navigating back or closing if unsaved.
  - `Cmd+S` shortcut + `Save` button; `Flatten Tables` button dispatches `flatten` job and reloads content from `GET /api/projects/{id}/review/{name}` when the SSE job completes.
  - `Approve` and `Approve & Ingest` buttons (prompt on 409 overwrite).
  - Watches `backend.isReviewLocked(projectId: projectId, fileName: fileName)` — shows lock banner and disables `Save`/`Approve` while a `convert` or `flatten` job targets the file.
- `ApprovedDocView`: read-only `MarkdownPreviewView` (with optional `PDFKitView` split when `hasInboxPDF`) + `Re-ingest` + `Reveal in Finder`.

- [ ] **Step 4: Build and verify**

Run: `cd macos && swift build && swift test`
Expected: Build succeeds and tests pass.

- [ ] **Step 5: Commit**

```bash
git add macos/Sources/RAGStudio/Views/ProjectDetailView.swift macos/Sources/RAGStudio/Views/PDFKitView.swift macos/Sources/RAGStudio/Views/MarkdownTextView.swift macos/Sources/RAGStudio/Views/MarkdownPreviewView.swift macos/Sources/RAGStudio/Views/ReviewEditorView.swift macos/Sources/RAGStudio/Views/ApprovedDocView.swift
git commit -m "feat(macos): add project workflow, drag-drop upload, and PDFKit side-by-side review"
```

---

### Task 7: Search View, Jobs/Console View, Settings Window & `.app` Bundle Packaging

**Files:**
- Create: `macos/Sources/RAGStudio/Views/SearchView.swift`
- Create: `macos/Sources/RAGStudio/Views/JobsView.swift`
- Create: `macos/Sources/RAGStudio/Views/SettingsView.swift`
- Modify: `macos/Sources/RAGStudio/Views/ContentView.swift` & `macos/Sources/RAGStudio/RAGStudioApp.swift` (wire `SearchView`, `JobsView`, `SettingsView`)
- Create: `macos/Resources/Info.plist`
- Create: `macos/scripts/build_app.sh`

- [ ] **Step 1: Implement `SearchView.swift`**

- Search bar (`Enter` to run), Project picker (`global` + projects), `Ref ID` field, `Target Parents` stepper (1–10, default 3), `Visual Pages` toggle.
- Displays `notes` warning banners, `results` cards (`Project`, `Source`, `Exact ref match` tags, `headers` breadcrumb, selectable text, Copy button), `referenced_by` card, and `Page Matches` thumbnail strip (`AsyncImage` / `URLSession` image loader from `pageImageURL`) with sheet modal for full-resolution page inspection.

- [ ] **Step 2: Implement `JobsView.swift` and `SettingsView.swift`**

- `JobsView`: segmented `Jobs | Backend Console` view. `Jobs` shows active/queued jobs with live progress and historical jobs with expandable log lines. `Backend Console` displays `backend.consoleLogs` with Copy Logs button.
- `SettingsView` (`TabView`, ~580x440):
  - `General`: Workspace folder picker, API Port, Launch at Login toggle (`SMAppService.mainApp`), App Bundle path.
  - `Ollama & Models`: Ollama host + status badge, installed models list, `Embed Model`, `Page Embed Model`, `VL Model` fields with inline `Pull` button (`POST /api/ollama/pull`) when not installed, `Enable Visual Retrieval` toggle, read-only `Docling Pipeline: Standard (Granite Docling V2 planned)`. Warns when changing `embed_model` or `page_embed_model` that a rebuild is required; prompts restart when `api_port`/`qdrant_mode` changes.
  - `Maintenance`: Text chunks & page count stats, `Rebuild Text Index` and `Rebuild Page Index` buttons with confirmation dialogs.
  - `MCP / Kilo`: Readiness badge, read-only `kilo.json` JSON snippet from `GET /api/mcp/config`, `Copy Config` button, `Test MCP Query` button running a sample `/api/search` check.

- [ ] **Step 3: Create `macos/Resources/Info.plist` and `macos/scripts/build_app.sh`**

- `Info.plist`: `CFBundleIdentifier = com.local.RAGStudio`, `CFBundleName = RAGStudio`, `CFBundleExecutable = RAGStudio`, `CFBundlePackageType = APPL`, `LSMinimumSystemVersion = 14.0`, `NSHighResolutionCapable = true`.
- `build_app.sh`: builds release binary via `swift build -c release`, creates `macos/build/RAGStudio.app/Contents/{MacOS,Resources}`, copies executable + `Info.plist`, ad-hoc codesigns (`codesign --force --deep --sign -`), and prints/optionally copies to `/Applications/RAGStudio.app` when `--install` is passed.

- [ ] **Step 4: Run full verification suite & build `.app` bundle**

Run:
1. `.venv/bin/python -m pytest -v`
2. `cd macos && swift test`
3. `bash macos/scripts/build_app.sh`
Expected: All Python unit tests pass (existing + new), all Swift tests pass, and `macos/build/RAGStudio.app` builds cleanly.

- [ ] **Step 5: Commit**

```bash
git add macos/
git commit -m "feat(macos): add Search, Jobs, Settings views and RAGStudio.app bundler"
```

---

## Self-Review Checklist (Completed)

1. **Spec coverage:** Every requirement in `docs/superpowers/specs/2026-12-09-macos-native-app-design.md` maps directly to Tasks 1–7 (config & Qdrant Local -> Task 1; API extensions -> Task 2; MCP proxy & silent auto-wake -> Task 3; Swift models/API/SSE/BackendManager -> Task 4; MenuBarExtra & NavigationSplitView -> Task 5; Drag-drop, PDFKit side-by-side review & approval -> Task 6; Search, Jobs, Settings, SMAppService, `.app` bundler -> Task 7).
2. **Step scan:** Every step specifies exact files, signatures, endpoints, and test assertions without vague placeholders.
3. **Type consistency:** Method names and JSON keys (`needs_initial_rebuild`, `has_inbox_pdf`, `inbox_pdf_name`, `page_count`, `requires_restart`, `isReviewLocked`) align across Python backend (`api/app.py`) and Swift models/services.
4. **Review Focus:** All 5 failure modes are listed in Review Focus and have concrete test/guard steps in their owning tasks.
