# Design Spec: macOS Native App for Local RAG + MCP Workflow

**Date:** 2026-12-09
**Status:** Approved
**Target Platform:** macOS (Apple Silicon / ARM64, macOS 14 Sonoma+)

---

## 1. Intent & Why

This project currently runs as a personal local RAG knowledge base + MCP server across three separate moving parts: Docker Desktop (`qdrant`, `api`, `web`), a browser tab (`http://localhost:3300`), and terminal CLI scripts (`convert_pdfs.py`, `ingest_docs.py --rebuild`, `index_pages.py`, `flatten_md_tables.py`, `ollama pull`).

The goal is to replace that "open Docker → open browser → open web page + drop to terminal" ceremony with a **single personal macOS native app** ("RAG Studio", working title):
- **Launch one app and use it** — no Docker, no browser, no terminal needed for daily workflows or index maintenance.
- **Keep MCP serving in the background** — closing the main window keeps the app alive in the macOS Menu Bar so **Kilo Code** can query `search_shared_knowledge` at any time.
- **Seamless auto-wake** — if Kilo Code queries while the app is not running, the existing `rag_mcp_server.py` silently wakes the app in the background (without stealing window focus) and completes the search.
- **Clean foundation to evolve the UI** — this is a single-user personal tool with no need for web-based multi-user sharing; consolidating the UI into SwiftUI makes it clean to refine over time based on real usage.

---

## 2. Goals, Non-Goals, and Anti-Goals

### Goals
- **Eliminate Docker completely** by running the existing Python engine (`rag_core.py` + `api/app.py`) natively on macOS ARM64 with Qdrant in embedded local mode (`qdrant_local/`).
- **100% GUI coverage of the entire workflow**:
  - Project creation/deletion (`global` + per-project folders)
  - Multi-file upload via Finder picker and native drag-and-drop
  - PDF & spreadsheet conversion (`convert`), table flattening (`flatten`), Markdown review & approval (`approve`, `approve & ingest`), text ingestion (`ingest`), page-image visual indexing (`index_pages`), and full index rebuilds (`rebuild_text`, `rebuild_pages`)
  - Native side-by-side **PDF (`PDFKit`) + Markdown editor/preview** for the `md_review/` quality gate
  - Hybrid search UI (semantic text + section-ID exact match + `Referenced by:` reverse citations + clickable visual page thumbnails)
  - Live job queue, progress bars, logs, and macOS completion notifications
  - Settings UI: workspace path, Ollama health & model listing with one-click `ollama pull`, model configuration, maintenance rebuilds, Launch at Login, and one-click `kilo.json` MCP config copy
- **Zero-change Kilo Code compatibility**: keep the exact `kilo.json` stdio command pointing to `.venv/bin/python rag_mcp_server.py`.
- **Keep Ollama as an independent macOS background service**, monitored and managed (model checks & pulls) from the app's GUI.

### Non-Goals (v1)
- Multi-user access, LAN exposure, or authentication.
- Mac App Store distribution, notarization, or macOS App Sandbox.
- Rewriting Python document processing (`rag_core.py`, Docling, `flatten_md_tables.py`, `sheet_to_md.py`, `ref_ids.py`) in Swift.
- Bundling an Ollama runtime inside the app bundle.
- Integrating Granite Docling V2 (`VlmPipeline` / MLX) in v1 — reserve the `docling_pipeline` config field for a follow-up once native macOS execution is stable.
- Deleting existing `web/`, `docker-compose.yml`, or old Docker `qdrant_storage/` during v1 (keep untouched as safety fallback).

### Anti-Goals
- Requiring Terminal for any routine operation, model pull, or index rebuild.
- Stealing window focus or popping up a window when Kilo Code triggers silent background auto-wake.
- Breaking existing `kilo.json` setups or existing unit tests (`tests/test_*.py`).
- Allowing two Python processes to simultaneously open `qdrant_local/` (which would cause file-lock errors or corruption).

---

## 3. Constraints & Environment

- **Hardware & OS**: Apple Silicon Mac (ARM64), Xcode 27.2 installed, targeting macOS 14.0+ (for `MenuBarExtra`, `NavigationSplitView`, `@Observable`, `SMAppService`).
- **App Sandbox**: **Disabled** (required so the app can spawn `.venv/bin/python` and read/write the user's workspace directory directly). Built via Xcode and installed to `/Applications/RAGStudio.app`.
- **Python Environment**: Uses the existing workspace `.venv/bin/python` (uv-managed CPython 3.11 ARM64 with `docling`, `fastapi`, `uvicorn`, `qdrant-client>=1.15`, `fastmcp`, `pypdfium2`, `openpyxl`).
- **Ollama**: Runs independently on host (default `http://localhost:11434`, models `bge-m3`, `embeddinggemma-2`, `qwen3.8:27b-mlx`).
- **Data Layout**: Preserves the existing repo directory structure verbatim:
  - `pdf_inbox/` (root = `global`, 1st-level folders = `project_id`)
  - `md_review/` (with `.progress`, `.prev`, `.flatten-tmp` sidecars)
  - `my_shared_docs/` (approval gate)
  - `pages/` (rendered page PNGs for visual retrieval)
  - `qdrant_local/` (new embedded Qdrant local directory, separate from legacy Docker `qdrant_storage/`)
  - `rag_config.json` (new persistent GUI settings file at workspace root)
- **Scale**: Personal corpus (currently ~850 KB approved Markdown, ~20 MB inbox PDFs, ~95 MB rendered page PNGs). Qdrant Local embedded mode handles this scale in milliseconds in-process.

---

## 4. Approaches Considered

| Approach | Summary | Trade-offs | Decision |
| --- | --- | --- | --- |
| **A: Pure SwiftUI Native App + Managed Local Python Backend** | SwiftUI macOS app (`NavigationSplitView` + `MenuBarExtra` + `PDFKit`) managing a local `.venv` FastAPI child process with Qdrant Local embedded storage; `rag_mcp_server.py` proxies over localhost HTTP with auto-wake. | Requires building the UI in SwiftUI (no reuse of React/CodeMirror), but delivers true macOS native UX, `PDFKit` side-by-side review, native notifications, and eliminates both Docker and Node/Next.js stacks. | **Selected** |
| **B: Thin Swift Shell + `WKWebView` wrapping static `web/`** | Minimal Swift Menu Bar shell hosting a `WKWebView` over a static export of the existing Next.js UI + same local Python backend. | Fastest initial migration and keeps CodeMirror, but feels like a web app, lacks native `PDFKit` review ergonomics, and retains a 3-stack codebase (Swift + TS/Next.js + Python). | Rejected |
| **Dropped: Pure Swift rewrite / Electron / Tauri** | Rewriting Docling/RAG in Swift, or wrapping `web/` in Electron/Tauri. | Rewriting Docling is impractical; Electron/Tauri add unnecessary cross-platform/Rust overhead (`cargo` is not installed) for a personal macOS-only tool when Xcode is already present. | Dropped |

**Why Approach A:** The app is strictly personal and macOS-only, and the user plans to iterate on the UI over time. Converging on SwiftUI + Python drops both Docker and Node/Next.js permanently and unlocks native macOS workflows (`PDFKit` side-by-side PDF/Markdown review, Finder drag-and-drop, Menu Bar status, system notifications).

---

## 5. System Architecture

### 5.1 Process Topology & Single-Process Vector Store Ownership

```text
┌──────────────────────────────────────────────────────────────────────┐
│ RAGStudio.app (SwiftUI, macOS 14+, App Sandbox OFF)                  │
│  ├─ MenuBarExtra (always alive until explicit Quit)                  │
│  ├─ Main Window (NavigationSplitView; close hides, does not quit)    │
│  ├─ Settings Window (Cmd+,)                                          │
│  └─ BackendManager (spawns, monitors, restarts, cleanly stops child) │
└───────────────────────────────┬──────────────────────────────────────┘
                                │ HTTP + SSE (127.0.0.1:8100)
                                ▼
┌──────────────────────────────────────────────────────────────────────┐
│ Managed Child Process: .venv/bin/python -m uvicorn api.app:app       │
│  ├─ FastAPI REST + /api/events SSE + single-worker FIFO JobManager   │
│  ├─ rag_core.py (Docling, chunking, flattening, search, RRF fusion)  │
│  └─ QdrantClient(path="<workspace>/qdrant_local")  [SINGLE OWNER]    │
└───────────┬─────────────────────────────────────────▲────────────────┘
            │ HTTP                                    │ HTTP POST /api/search
            ▼                                         │ (auto-wakes App if down)
   Host Ollama Service                    Kilo Code ──┴─▶ rag_mcp_server.py
   (localhost:11434)                      (stdio MCP, unchanged kilo.json)
```

- **Single-process rule**: Only the App-managed FastAPI process opens `qdrant_local/`. No other process opens `qdrant_local/` directly, completely preventing Qdrant Local file-lock conflicts.
- **No-Docker Qdrant (`rag_core.py`)**:
  - Supports two modes via `rag_config.json` / env vars:
    - `qdrant_mode = "local"` (default for native app): `QdrantClient(path=QDRANT_PATH)` where `QDRANT_PATH` defaults to `<BASE_DIR>/qdrant_local`. Skip `create_payload_index` warnings gracefully in local mode.
    - `qdrant_mode = "server"` (legacy/Docker fallback when `QDRANT_HOST` is explicitly requested or configured): `QdrantClient(host=QDRANT_HOST, port=QDRANT_PORT)`.
  - Verified compatible with `qdrant-client` local mode for `collection_exists`, `create_collection`, `delete`, `upsert`, `query_points`, `scroll`, `count`, `MatchAny`, `MatchValue`.

### 5.2 Kilo Code MCP Proxy & Silent Auto-Wake (`rag_mcp_server.py`)

`rag_mcp_server.py` keeps its exact location, FastMCP server name (`Shared-RAG-Server`), tool name (`search_shared_knowledge`), parameters, and Markdown response formatting so existing `kilo.json` files need **zero edits**:

```json
{
  "mcp": {
    "shared-rag": {
      "type": "local",
      "command": [
        "/Users/bellergy/Documents/Projects/mcp-servers/rag/.venv/bin/python",
        "/Users/bellergy/Documents/Projects/mcp-servers/rag/rag_mcp_server.py"
      ],
      "enabled": true
    }
  }
}
```

**Execution flow in `search_shared_knowledge`:**
1. Determine API base URL from env `RAG_API_URL` or `rag_config.json` (`http://127.0.0.1:<api_port>`, default `8100`).
2. Attempt `POST {api_base}/api/search` with `{query, project_id, target_parents, ref, include_pages}`.
3. **On connection refused (App/backend not running)**:
   - Resolve app bundle path from `rag_config.json` (`app_bundle_path`, default `/Applications/RAGStudio.app`).
   - Launch silently in background without stealing focus:
     `open -g -j -a <app_bundle_path> --args --background`
   - Poll `GET {api_base}/api/health` every 250 ms for up to 15 seconds until HTTP 200 is returned.
   - Retry `POST {api_base}/api/search`.
   - If the app bundle does not exist or health polling times out, return `[Search failed] RAG Studio backend is not running and could not be started automatically (...).` without crashing the MCP server.
4. Format the returned JSON (`results`, `notes`, `referenced_by`, `pages`) into the exact text format currently produced by `rag_mcp_server.py`.
5. **Test/CLI escape hatch**: When `RAG_MCP_DIRECT=1` is set in env, call `rag_core.search_full` directly so existing unit tests or offline scripts still work.

### 5.3 Persistent Configuration (`rag_config.json`)

Stored at `<workspace>/rag_config.json` (created with defaults if absent; added to `.gitignore` so machine-specific paths aren't accidentally committed).

```json
{
  "api_port": 8100,
  "qdrant_mode": "local",
  "qdrant_path": "qdrant_local",
  "ollama_host": "http://localhost:11434",
  "embed_model": "bge-m3",
  "page_embed_model": "embeddinggemma-2",
  "vl_model": "qwen3.8:27b-mlx",
  "enable_visual": true,
  "docling_pipeline": "standard",
  "app_bundle_path": "/Applications/RAGStudio.app"
}
```

- **Precedence**: Environment variables (e.g. `OLLAMA_HOST`, `EMBED_MODEL`, `QDRANT_MODE`) override `rag_config.json`, which overrides built-in defaults.
- **Hot reload**: `PUT /api/settings` writes `rag_config.json` atomically and updates `rag_core`'s in-memory settings immediately (except `api_port` / `qdrant_mode` / `qdrant_path`, which return `requires_restart: true` so the Swift app can prompt to restart the backend).
- **Guardrail**: Rejects `PUT /api/settings` with `409 Conflict` if any background job is currently `queued` or `running`.
- **Model change warning**: If `embed_model` or `page_embed_model` changes, the Settings UI warns that a matching index rebuild is needed.

### 5.4 Backend API Extensions (`api/app.py` & `api/jobs.py`)

All existing endpoints remain intact. Add/extend:

| Endpoint | Behavior |
| --- | --- |
| `GET /api/health` | Extended with `qdrant_mode`, `backend_pid`, `workspace_dir`, `text_points_count`, `page_points_count`, `approved_docs_count`, and `needs_initial_rebuild` (`true` when `approved_docs_count > 0` and `text_points_count == 0`). |
| `GET /api/settings` / `PUT /api/settings` | Read and update `rag_config.json` (validated; 409 if jobs active). |
| `GET /api/ollama/models` | Calls Ollama `GET /api/tags`, returns installed model names/sizes and status (`installed` / `missing`) for `embed_model`, `page_embed_model`, `vl_model`. |
| `POST /api/ollama/pull` | Enqueues a `JobManager` job (`type="ollama_pull"`, body `{"model": "..."}`) that streams Ollama `POST /api/pull` (`stream: true`) and reports percentage progress via SSE (`"Downloading 42%"`). |
| `POST /api/jobs` (extended types) | Adds: <br>• `rebuild_text` — deletes & recreates `kilo-projects-info`, then runs `ingest_all` (mirrors `ingest_docs.py --rebuild`).<br>• `rebuild_pages` — deletes & recreates `kilo-projects-pages`, then runs `index_pages_all` (mirrors `index_pages.py --rebuild`).<br>• `flatten` — runs `flatten_md_tables.flatten_file` on a single review file (`project_id` + `name`) or all review files in a project (`project_id`, `name=None`), checking `blocks_review_edit`. |
| `GET /api/projects/{project_id}/documents` | Extended: `review` items include `has_inbox_pdf` (bool) and `inbox_pdf_name` (if a matching `.pdf` exists for side-by-side preview); `docs` items include `has_inbox_pdf` and `page_count` (indexed page count in `kilo-projects-pages`). |
| `GET /api/projects/{project_id}/inbox/{name}` | Path-safe `FileResponse` serving an inbox PDF (`application/pdf`) so SwiftUI `PDFKit` can display it without duplicating `global`/subfolder path logic. |
| `GET /api/mcp/config` | Returns the resolved `kilo.json` MCP config block (using actual `sys.executable` and `rag_mcp_server.py` paths) for one-click copy in Settings. |

---

## 6. macOS Native App Design (`macos/RAGStudio/`)

### 6.1 Lifecycle, Menu Bar & Process Supervision
- **Single-window + Menu Bar**:
  - `MenuBarExtra` displays live status (icon changes/badges when a job is running or Ollama/Backend is unreachable). Popover shows Backend status, Ollama status, active job progress bar (if any), `Open RAG Studio`, `Restart Backend`, and `Quit RAG Studio`.
  - Closing the main window hides it; the app stays running in the Menu Bar so Kilo Code MCP queries stay fast and hot.
  - Launching with `--background` (used by `rag_mcp_server.py` auto-wake) suppresses opening the main window and starts the backend silently in the Menu Bar.
  - Clicking the Dock icon or Menu Bar → `Open RAG Studio` brings the main window forward.
  - Quitting while a job is `running` or `queued` shows a confirmation dialog; confirmed quit sends `SIGTERM` to the Python child process (with a short grace timeout before `SIGKILL`).
- **`BackendManager`**:
  - Stores `workspacePath` in `UserDefaults` (auto-detecting the repo root in dev builds or prompting via `NSOpenPanel` on first run if unset/missing).
  - On startup, checks `GET /api/health` on the configured port; if a healthy instance for the same `workspace_dir` is already running, attaches to it instead of spawning a duplicate. Otherwise launches `.venv/bin/python -m uvicorn api.app:app --host 127.0.0.1 --port <port>` with `QDRANT_MODE=local`.
  - Captures child `stdout`/`stderr` into an in-memory ring buffer (last ~500 lines) viewable in the Jobs/Logs view for troubleshooting without Terminal.
  - Maintains a persistent SSE connection to `GET /api/events` (with automatic reconnect) to drive live progress bars, lock states, and macOS `UNUserNotificationCenter` alerts when jobs finish or fail.
- **Launch at Login**: Native toggle in Settings backed by `SMAppService.mainApp`.

### 6.2 Screens & User Flows

1. **Main Window (`NavigationSplitView`)**
   - **Sidebar**:
     - Global section: `Search`, `Jobs` (with live count badge when active).
     - `Projects` section: `global` (pinned, non-deletable) + sorted project list with quick counts, `+ New Project` sheet, and context menu `Delete Project` (with destructive confirmation warning that all files, vectors, and page PNGs will be deleted).
   - **Initial Migration Banner** (top of detail view when `needs_initial_rebuild == true`):
     - Explains that approved docs exist in `my_shared_docs/` while `qdrant_local/` is empty, with one-click `Rebuild Text Index` (and `Index Pages` button).

2. **Project Detail View (`Inbox` | `Review` | `Approved Docs` tabs)**
   - **Toolbar**: `Add Files…` (`NSOpenPanel`), `Convert All`, `Ingest All`, `Index Pages`, and `Reveal in Finder`.
   - **Drag & Drop**: Dropping `.pdf`, `.xlsx`, `.xlsm`, `.csv`, `.md`, or `.txt` files anywhere on the project view uploads them via `POST /api/projects/{id}/upload` (prompting on 409 overwrite conflicts).
   - **Inbox tab**: Shows file name, type badge (PDF / Sheet), size, `Approved` badge (`already_approved`), per-file `Convert` and `Delete`.
   - **Review tab**: Shows file name, partial-conversion badge (`done_pages/total_pages` when `.progress` exists), `Review` (opens Side-by-Side Review), `Flatten Tables`, `Delete`.
   - **Approved Docs tab**: Shows file name, `chunk_count` badge, indexed `page_count` badge (for PDFs), `View`, `Re-ingest`, `Index Pages` (when `has_inbox_pdf`), `Delete` (with confirmation).

3. **Side-by-Side Review View**
   - `HSplitView`:
     - **Left pane (conditional)**: Native `PDFKit` (`PDFView`) displaying `/api/projects/{pid}/inbox/{pdf}` with zoom & page navigation when `has_inbox_pdf` is true (automatically hidden for spreadsheets or standalone Markdown).
     - **Right pane**: Markdown editor (`NSTextView`-backed for smooth performance on 500-page specs, `Cmd+S` to save, dirty-state indicator and unsaved-changes guard on navigate away) with segmented toggle `Edit | Preview` (or split preview).
   - **Action bar**: `Save`, `Flatten Tables` (reloads content after job completes), `Approve`, `Approve & Ingest` (handles 409 overwrite prompt).
   - **Concurrent edit lock**: When SSE reports a queued/running `convert` or `flatten` job targeting this file, displays a lock banner and disables Save/Approve until finished.

4. **Approved Document Viewer**
   - Clean read-only Markdown view of `my_shared_docs/` files (with optional `PDFKit` side pane if `has_inbox_pdf` is true) and quick `Re-ingest` / `Reveal in Finder` buttons.

5. **Search View**
   - Inputs: Query field (`Enter` to search), Project picker (`global` or any project), optional `Ref ID` field (`PS 1.2.3`, `Schedule 2`, etc.), `Results` stepper (`target_parents`, default 3), and `Include Visual Pages` toggle.
   - Results:
     - Degradation / fallback `notes` banner (e.g., visual search unavailable or ref fallback).
     - Text hit cards: Project + Source header, `Exact ref match` badge(s), section breadcrumb, scrollable/expandable text, Copy button.
     - `Referenced by:` reverse-citation card when present.
     - `Page Matches` thumbnail strip/grid showing source, page number, similarity score; clicking a thumbnail opens a full-resolution zoomable preview sheet.

6. **Jobs & Logs View**
   - Active & queued jobs with live progress, recent job history with per-job log viewer, and a `Backend Console` tab showing raw `uvicorn` stdout/stderr from `BackendManager`.

7. **Settings Window (`Cmd+,`)**
   - **General**: Workspace folder picker + status, API port, Launch at Login toggle, App bundle path (used for MCP auto-wake).
   - **Ollama & Models**: Ollama host, live connection badge, installed models list, pickers/fields for `Embed Model`, `Page Embed Model`, and `VL Caption Model` with inline `Pull` button whenever a configured model is missing, `Enable Visual Retrieval` toggle, and read-only `Docling Pipeline: Standard` placeholder for future Granite Docling V2.
   - **Maintenance**: Collection statistics (text chunks / indexed pages), `Rebuild Text Index` button, `Rebuild Page Index` button (both with confirmation dialogs).
   - **MCP / Kilo Code**: Live readiness badge, read-only `kilo.json` snippet from `/api/mcp/config`, `Copy Config` button, and a `Test MCP Query` button.

---

## 7. Migration & Verification Strategy

- **Data safety**: Existing `qdrant_storage/` (Docker), `docker-compose.yml`, and `web/` are never modified or deleted.
- **First-run rebuild**: After launching the app in local mode, clicking `Rebuild Text Index` (and optionally `Rebuild Page Index`) populates `qdrant_local/` from `my_shared_docs/` and `pages/` in a few minutes.
- **Verification**:
  - Existing Python pytest suite (`tests/`) passes against `rag_core.py`.
  - New Python tests cover `rag_config.json` precedence, Qdrant Local mode CRUD/search, new API endpoints (`settings`, `ollama/models`, `ollama/pull`, `rebuild_text`, `rebuild_pages`, `flatten`, `inbox/{name}`, `mcp/config`), and `rag_mcp_server.py` HTTP proxy + auto-wake logic (mocked `open` + health poll).
  - Manual end-to-end macOS verification: build & run `RAGStudio.app`, drag-and-drop a PDF, convert, review side-by-side with `PDFKit`, approve & ingest, search with page thumbnails, quit App, trigger Kilo Code MCP query and verify silent background wake-up + results.

---

## 8. Left to the Builder

- Xcode project scaffolding method (`.xcodeproj` vs `XcodeGen` `project.yml` + Swift Package structure inside `macos/`).
- Markdown preview rendering implementation in SwiftUI (must render headings, lists, code blocks, and GFM pipe tables legibly — e.g., lightweight `WKWebView` HTML preview for the Preview tab or a Swift Markdown library).
- Exact SF Symbols icons, spacing, color accents, and SwiftUI view decomposition.
- HTTP client / SSE line parser implementation details in Swift (`URLSession` + `AsyncThrowingStream`).
- Exact `rag_core.py` refactoring for reloading settings cleanly without breaking module-level imports used by existing CLI scripts and tests.
