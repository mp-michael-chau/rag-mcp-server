"""FastAPI service wrapping the RAG workflow (rag_core) for the local web UI.

Run from the rag/ directory:  uvicorn api.app:app --port 8100
(Path anchors come from rag_core, so any CWD works; single worker only — the
job registry and its worker thread live in this process.)
"""

import asyncio
import functools
import json
import os
import queue
import re
import shutil
import sys
import urllib.error
import urllib.request
from contextlib import asynccontextmanager
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from fastapi import FastAPI, File, HTTPException, Query, UploadFile
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, StreamingResponse
from pydantic import BaseModel
from qdrant_client.models import FieldCondition, Filter, MatchValue

from rag_engine import flatten_md_tables, rag_config, rag_core
from api.jobs import JobManager

STAGE_DIRS = {"inbox": rag_core.PDF_INBOX_DIR, "review": rag_core.MD_REVIEW_DIR, "docs": rag_core.DOCS_DIR}
PROJECT_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
PAGE_IMAGE_RE = re.compile(r"^page-\d{4,}\.png$")  # rendered page PNGs: page-{nnnn}.png
HIDDEN_SUFFIXES = rag_core.SIDECAR_SUFFIXES  # single source: rag_core (+ flatten_md_tables)
SHEET_EXTS = rag_core.SHEET_EXTS  # single source: rag_core (.xlsx/.xlsm/.csv)
CONVERTIBLE_EXTS = (".pdf", *SHEET_EXTS)  # inbox extensions a convert job may target

job_manager = JobManager()


@asynccontextmanager
async def lifespan(app: FastAPI):
    for d in STAGE_DIRS.values():
        os.makedirs(d, exist_ok=True)
    yield


app = FastAPI(title="RAG Workflow API", lifespan=lifespan)
app.add_middleware(
    CORSMiddleware,
    allow_origins=[
        "http://127.0.0.1:8100",
    ],
    allow_methods=["*"],
    allow_headers=["*"],
)


# --- helpers ---


def check_project_id(project_id: str) -> str:
    if not PROJECT_ID_RE.fullmatch(project_id or ""):
        raise HTTPException(
            400,
            f"Invalid project id {project_id!r}: allowed characters are letters, digits, '.', '_', '-'; must not start with a dot",
        )
    return project_id


def safe_file_path(base_dir: str, project_id: str, name: str) -> Path:
    """Canonicalize a (project_id, name) pair inside base_dir; reject anything that escapes it."""
    if not name or "/" in name or "\\" in name or name in (".", "..") or name.startswith("."):
        raise HTTPException(400, f"Invalid file name: {name!r}")
    base = Path(rag_core.project_dir(base_dir, project_id)).resolve()
    target = (base / name).resolve()
    if target != base and base not in target.parents:
        raise HTTPException(400, "Path escapes the project directory")
    return target


def visible_file(path: Path) -> bool:
    return path.is_file() and not path.name.startswith(".") and not path.name.endswith(HIDDEN_SUFFIXES)


def chunk_count(project_id: str, name: str):
    try:
        resp = rag_core.qdrant.count(
            rag_core.COLLECTION_NAME,
            exact=True,
            count_filter=Filter(must=[
                FieldCondition(key="project_id", match=MatchValue(value=project_id)),
                FieldCondition(key="source", match=MatchValue(value=name)),
            ]),
        )
        return resp.count
    except Exception:
        return None


def page_chunk_count(project_id: str, pdf_name: str) -> int:
    try:
        if not rag_core.qdrant.collection_exists(rag_core.PAGE_COLLECTION_NAME):
            return 0
        resp = rag_core.qdrant.count(
            rag_core.PAGE_COLLECTION_NAME,
            exact=True,
            count_filter=Filter(must=[
                FieldCondition(key="project_id", match=MatchValue(value=project_id)),
                FieldCondition(key="source", match=MatchValue(value=pdf_name)),
            ]),
        )
        return resp.count
    except Exception:
        return 0


def list_stage_files(stage: str, project_id: str):
    folder = Path(rag_core.project_dir(STAGE_DIRS[stage], project_id))
    if not folder.is_dir():
        return []
    return sorted((p for p in folder.iterdir() if visible_file(p)), key=lambda p: p.name)


# --- health ---


@app.get("/api/health")
def health():
    try:
        rag_core.qdrant.get_collections()
        qdrant_status = "ok"
    except Exception as e:
        qdrant_status = f"down: {e}"
    try:
        probe_path = "/models" if rag_core.is_openai_compatible_host() else "/api/tags"
        req = urllib.request.Request(f"{rag_core.OLLAMA_HOST}{probe_path}")
        with urllib.request.urlopen(req, timeout=3):
            ollama_status = "ok"
    except Exception as e:
        ollama_status = f"down: {e}"
    counts = rag_core.collection_counts()
    text_count = counts.get("text_points_count")
    approved_count = counts.get("approved_docs_count") or 0
    needs_initial_rebuild = bool(qdrant_status == "ok" and approved_count > 0 and text_count == 0)
    return {
        "qdrant": qdrant_status,
        "ollama": ollama_status,
        "qdrant_mode": rag_core.QDRANT_MODE,
        "backend_pid": os.getpid(),
        "workspace_dir": str(rag_core.DATA_DIR),
        "text_points_count": text_count,
        "page_points_count": counts.get("page_points_count"),
        "approved_docs_count": approved_count,
        "needs_initial_rebuild": needs_initial_rebuild,
    }


# --- projects ---


class ProjectCreate(BaseModel):
    project_id: str


@app.get("/api/projects")
def list_projects():
    projects = []
    for pid in rag_core.list_projects():
        counts = {stage: len(list_stage_files(stage, pid)) for stage in STAGE_DIRS}
        projects.append({"project_id": pid, "counts": counts})
    return {"projects": projects}


@app.post("/api/projects", status_code=201)
def create_project(body: ProjectCreate):
    pid = check_project_id(body.project_id)
    if pid == "global":
        raise HTTPException(400, "'global' is a virtual scope (root-level files); it cannot be created or deleted")
    if pid in rag_core.list_projects():
        raise HTTPException(409, f"Project already exists: {pid}")
    for base in STAGE_DIRS.values():
        os.makedirs(rag_core.project_dir(base, pid), exist_ok=True)
    return {"project_id": pid}


@app.delete("/api/projects/{project_id}")
def delete_project(project_id: str):
    pid = check_project_id(project_id)
    if pid == "global":
        raise HTTPException(400, "The global scope cannot be deleted; delete its files individually")
    if pid not in rag_core.list_projects():
        raise HTTPException(404, f"Project not found: {pid}")
    # Delete the vector points first: if Qdrant is unreachable the folders survive and the
    # delete can simply be retried (the project stays visible); the reverse order would
    # orphan the points with no UI path left to remove them.
    rag_core.delete_points(project_id=pid)
    rag_core.delete_points_pages(project_id=pid)
    rag_core.delete_page_pngs(pid)
    for base in STAGE_DIRS.values():
        folder = Path(rag_core.project_dir(base, pid))
        if folder.is_dir():
            shutil.rmtree(folder)
    return {"deleted": pid}


# --- documents ---


@app.get("/api/projects/{project_id}/documents")
def project_documents(project_id: str):
    pid = check_project_id(project_id)
    items = []
    for stage in STAGE_DIRS:
        for path in list_stage_files(stage, pid):
            ext = os.path.splitext(path.name)[1].lower()
            kind = {"pdf": "pdf", "md": "md", "txt": "txt"}.get(ext.lstrip("."), "sheet" if ext in SHEET_EXTS else "other")
            st = path.stat()
            item = {
                "name": path.name,
                "stage": stage,
                "kind": kind,
                "size": st.st_size,
                "mtime": st.st_mtime,
            }
            if stage == "inbox" and kind in ("pdf", "sheet"):
                # mirrors convert_project_pdf/convert_project_sheet's finalized-md skip rule, so the
                # UI can explain up front why clicking Convert on this file would be a no-op
                item["already_approved"] = rag_core.finalized_md_path(pid, path.name) is not None
            if stage in ("review", "docs"):
                pdf_name = os.path.splitext(path.name)[0] + ".pdf"
                inbox_pdf = Path(rag_core.project_dir(rag_core.PDF_INBOX_DIR, pid)) / pdf_name
                has_pdf = inbox_pdf.is_file()
                item["has_inbox_pdf"] = has_pdf
                item["inbox_pdf_name"] = pdf_name if has_pdf else None
            if stage == "review":
                sidecar = path.with_name(path.name + ".progress")
                if sidecar.exists():
                    done_pages = None
                    try:
                        done_pages = int(sidecar.read_text(encoding="utf-8").strip().split(",")[0])
                    except (ValueError, OSError):
                        pass
                    total_pages = None
                    pdf = Path(rag_core.project_dir(rag_core.PDF_INBOX_DIR, pid)) / (os.path.splitext(path.name)[0] + ".pdf")
                    if done_pages is not None and pdf.exists():
                        try:
                            total_pages = rag_core.get_pdf_page_count(str(pdf))
                        except Exception:
                            pass
                    item["convert_progress"] = {"done_pages": done_pages, "total_pages": total_pages}
            if stage == "docs" and kind in ("md", "txt"):
                item["chunk_count"] = chunk_count(pid, path.name)
                item["page_count"] = page_chunk_count(pid, item["inbox_pdf_name"]) if item.get("has_inbox_pdf") else 0
            items.append(item)
    return {"project_id": pid, "documents": items}


@app.post("/api/projects/{project_id}/upload")
async def upload(project_id: str, files: list[UploadFile] = File(...), overwrite: int = Query(0)):
    pid = check_project_id(project_id)
    saved, errors = [], []
    for f in files:
        name = os.path.basename(f.filename or "")
        try:
            dest = _route_upload(pid, name)
        except HTTPException as e:
            errors.append({"name": name, "error": e.detail, "conflict": e.status_code == 409})
            continue
        if dest.exists() and not overwrite:
            errors.append({"name": name, "error": f"already exists in {pid}", "conflict": True})
            continue
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(await f.read())
        saved.append({"name": name, "stage": "inbox" if name.lower().endswith(CONVERTIBLE_EXTS) else "docs"})
    if errors and not saved:
        if all(e.get("conflict") for e in errors):
            raise HTTPException(409, "; ".join(e["error"] for e in errors))
        raise HTTPException(400, "; ".join(e["error"] for e in errors))
    return {"saved": saved, "errors": errors}


def _route_upload(pid: str, name: str) -> Path:
    if not name or name.startswith(".") or name.endswith(HIDDEN_SUFFIXES):
        raise HTTPException(400, f"Invalid file name: {name!r}")
    ext = os.path.splitext(name)[1].lower()
    if ext in CONVERTIBLE_EXTS:
        stage = "inbox"
    elif ext in (".md", ".txt"):
        stage = "docs"
    elif ext in (".xls", ".ods"):
        raise HTTPException(400, f"{name!r}: {ext} is not supported (old binary format); save it as .xlsx first")
    else:
        raise HTTPException(
            400, f"Unsupported file type {name!r} (allowed: .pdf, .xlsx, .xlsm, .csv, .md, .txt)"
        )
    return safe_file_path(STAGE_DIRS[stage], pid, name)


@app.delete("/api/projects/{project_id}/documents/{stage}/{name}")
def delete_document(project_id: str, stage: str, name: str):
    pid = check_project_id(project_id)
    if stage not in STAGE_DIRS:
        raise HTTPException(400, f"Invalid stage: {stage} (expected one of {sorted(STAGE_DIRS)})")
    # docs: ingest/index_pages jobs upsert points for this document; inbox: index_pages renders
    # this PDF (deleting it mid-job would orphan or abort the indexing)
    if stage in ("docs", "inbox") and job_manager.blocks_document_delete(pid, name):
        raise HTTPException(409, "A job is targeting this document; wait for it to finish before deleting")
    path = safe_file_path(STAGE_DIRS[stage], pid, name)
    if not path.is_file():
        raise HTTPException(404, f"File not found: {stage}/{name}")
    path.unlink()
    for suffix in HIDDEN_SUFFIXES:
        sidecar = path.with_name(name + suffix)
        if sidecar.exists():
            sidecar.unlink()
    if stage == "docs":
        rag_core.delete_points(project_id=pid, source=name)
        rag_core.delete_points_pages(project_id=pid, source=name)
        rag_core.delete_page_pngs(pid, name)  # remove the document's rendered page PNG dir too
    return {"deleted": name, "stage": stage}


# --- review editing / approval ---


class ReviewUpdate(BaseModel):
    content: str


@app.get("/api/projects/{project_id}/review/{name}")
def get_review(project_id: str, name: str):
    pid = check_project_id(project_id)
    path = safe_file_path(rag_core.MD_REVIEW_DIR, pid, name)
    if not path.is_file():
        raise HTTPException(404, f"Review file not found: {name}")
    return {"project_id": pid, "name": name, "content": path.read_text(encoding="utf-8")}


@app.put("/api/projects/{project_id}/review/{name}")
def put_review(project_id: str, name: str, body: ReviewUpdate):
    pid = check_project_id(project_id)
    if job_manager.blocks_review_edit(pid, name):
        raise HTTPException(409, "A conversion job is targeting this file; wait for it to finish before editing")
    path = safe_file_path(rag_core.MD_REVIEW_DIR, pid, name)
    if not path.is_file():
        raise HTTPException(404, f"Review file not found: {name}")
    path.write_text(body.content, encoding="utf-8")
    return {"saved": name, "size": len(body.content.encode("utf-8"))}


@app.get("/api/projects/{project_id}/docs/{name}")
def get_doc_content(project_id: str, name: str):
    pid = check_project_id(project_id)
    path = safe_file_path(rag_core.DOCS_DIR, pid, name)
    if not path.is_file():
        raise HTTPException(404, f"Document not found: {name}")
    return {"project_id": pid, "name": name, "content": path.read_text(encoding="utf-8")}


@app.post("/api/projects/{project_id}/approve/{name}")
def approve(project_id: str, name: str, overwrite: int = Query(0)):
    pid = check_project_id(project_id)
    if job_manager.blocks_review_edit(pid, name):
        raise HTTPException(409, "A conversion job is targeting this file; wait for it to finish before approving")
    src = safe_file_path(rag_core.MD_REVIEW_DIR, pid, name)
    if not src.is_file():
        raise HTTPException(404, f"Review file not found: {name}")
    dest_dir = Path(rag_core.project_dir(rag_core.DOCS_DIR, pid))
    dest_dir.mkdir(parents=True, exist_ok=True)
    dest = dest_dir / name
    if dest.exists() and not overwrite:
        raise HTTPException(409, f"{name} already exists in approved docs for {pid}")
    shutil.move(str(src), str(dest))
    return {"approved": name}


# --- inbox PDF preview ---


@app.get("/api/projects/{project_id}/inbox/{name}")
def get_inbox_pdf(project_id: str, name: str):
    pid = check_project_id(project_id)
    if not name.lower().endswith(".pdf"):
        raise HTTPException(400, f"Only .pdf files can be previewed: {name!r}")
    path = safe_file_path(rag_core.PDF_INBOX_DIR, pid, name)
    if not path.is_file():
        raise HTTPException(404, f"Inbox PDF not found: {name}")
    return FileResponse(str(path), media_type="application/pdf")


# --- page images (visual retrieval thumbnails) ---


@app.get("/api/projects/{project_id}/pages/{stem}/{page}")
def get_page_image(project_id: str, stem: str, page: str):
    """Serve a rendered page PNG from pages/{project_id}/{stem}/ (path-safe: stem is validated,
    page must be page-{nnnn}.png, and the resolved target must stay under PAGES_DIR)."""
    pid = check_project_id(project_id)
    if not stem or stem.startswith(".") or "/" in stem or "\\" in stem:
        raise HTTPException(400, f"Invalid document stem: {stem!r}")
    if not PAGE_IMAGE_RE.fullmatch(page):
        raise HTTPException(400, f"Invalid page image name: {page!r} (expected page-0001.png)")
    base = Path(rag_core.PAGES_DIR).resolve()
    target = (base / pid / stem / page).resolve()
    if base not in target.parents:
        raise HTTPException(400, "Path escapes the pages directory")
    if not target.is_file():
        raise HTTPException(404, f"Page image not found: {stem}/{page}")
    return FileResponse(str(target), media_type="image/png")


# --- jobs ---


class JobCreate(BaseModel):
    type: str  # "convert" | "ingest" | "index_pages"
    project_id: str | None = None  # omit / "all" for the whole library
    name: str | None = None  # specific file; omit for the whole project


def _check_job_name(pid: str, name: str, stage: str, extensions: tuple[str, ...]):
    """Validate a per-file job target with the same path-safety rules as the file routes
    (canonicalization + containment + extension allowlist), returning the safe absolute path."""
    path = safe_file_path(STAGE_DIRS[stage], pid, name)
    if not path.name.lower().endswith(extensions):
        raise HTTPException(400, f"Invalid job target {name!r}: expected {' or '.join(extensions)}")
    return path


VALID_JOB_TYPES = ("convert", "ingest", "index_pages", "rebuild_text", "rebuild_pages", "flatten")


@app.post("/api/jobs", status_code=201)
def create_job(body: JobCreate):
    if body.type not in VALID_JOB_TYPES:
        raise HTTPException(400, f"type must be one of {VALID_JOB_TYPES}")
    scope_all = body.project_id in (None, "", "all")
    pid = None if scope_all else check_project_id(body.project_id)

    if body.type == "rebuild_text":
        return _submit_rebuild_text().to_dict()
    if body.type == "rebuild_pages":
        return _submit_rebuild_pages().to_dict()
    if body.type == "flatten":
        if pid is None:
            raise HTTPException(400, "project_id is required for flatten jobs")
        if body.name:
            _check_job_name(pid, body.name, "review", (".md",))
        return _submit_flatten(pid, body.name).to_dict()
    if body.type == "convert":
        if pid is not None and body.name:
            _check_job_name(pid, body.name, "inbox", CONVERTIBLE_EXTS)
        elif pid is None and body.name:
            raise HTTPException(400, "project_id is required when converting a specific file")
        return _submit_convert(pid, body.name).to_dict()
    if body.type == "index_pages":
        # page indexing renders the inbox PDF, gated on its approved md (checked again at run time)
        if pid is not None and body.name:
            _check_job_name(pid, body.name, "inbox", (".pdf",))
        elif pid is None and body.name:
            raise HTTPException(400, "project_id is required when indexing a specific file")
        return _submit_index_pages(pid, body.name).to_dict()
    if pid is not None and body.name:
        _check_job_name(pid, body.name, "docs", (".md", ".txt"))
    elif pid is None and body.name:
        raise HTTPException(400, "project_id is required when ingesting a specific file")
    return _submit_ingest(pid, body.name).to_dict()


def _convert_progress_cb(ctx):
    def cb(done, total):
        ctx.set_progress(f"{done}/{total} pages")
        ctx.log(f"Converted {done}/{total} pages")
    return cb


def _ingest_progress_cb(ctx):
    def cb(done, total):
        ctx.set_progress(f"{done}/{total} chunks")
    return cb


def _convert_inbox_file(pid, name, ctx):
    """Dispatch one inbox file to the matching converter (PDF → Docling, spreadsheet → sheet_to_md).
    Sheets convert instantly in memory, so no progress_cb (a '1/1 pages' flash would be misleading)."""
    if name.lower().endswith(SHEET_EXTS):
        return rag_core.convert_project_sheet(pid, name)
    return rag_core.convert_project_pdf(pid, name, progress_cb=_convert_progress_cb(ctx))


def _submit_convert(pid, name):
    if pid is None:
        def run(ctx):
            ctx.log("Converting all pending PDFs and spreadsheets")
            rag_core.convert_inbox(progress_cb=_convert_progress_cb(ctx))
            rag_core.convert_sheets_inbox(progress_cb=None)
            ctx.log("Conversion finished")

        return job_manager.submit("convert", run, target="convert all projects")
    if name:
        src = Path(rag_core.project_dir(rag_core.PDF_INBOX_DIR, pid)) / name
        if not src.is_file():
            raise HTTPException(404, f"Inbox file not found: {name}")

        def run(ctx):
            ctx.log(f"Converting {pid}/{name}")
            result = _convert_inbox_file(pid, name, ctx)
            ctx.log(result["message"])
            if result["status"] == "error":
                raise RuntimeError(result["message"])

        return job_manager.submit("convert", run, target=f"convert {pid}/{name}", project_id=pid, name=name)

    def run(ctx):
        folder = Path(rag_core.project_dir(rag_core.PDF_INBOX_DIR, pid))
        files = [p.name for p in folder.iterdir() if visible_file(p) and p.name.lower().endswith(CONVERTIBLE_EXTS)] if folder.is_dir() else []
        ctx.log(f"{len(files)} file(s) to convert in {pid}")
        for i, fn in enumerate(files, 1):
            ctx.log(f"[{i}/{len(files)}] Converting {pid}/{fn}")
            result = _convert_inbox_file(pid, fn, ctx)
            ctx.log(result["message"])
            if result["status"] == "error":
                raise RuntimeError(result["message"])

    return job_manager.submit("convert", run, target=f"convert {pid} (all pending)", project_id=pid)


def _submit_ingest(pid, name):
    if pid is None:
        def run(ctx):
            ctx.log("Ingesting all projects")
            rag_core.ensure_collection()  # fresh Qdrant volume: the API must bootstrap the collection itself
            rag_core.ingest_all(progress_cb=_ingest_progress_cb(ctx))
            ctx.log("Ingest finished")

        return job_manager.submit("ingest", run, target="ingest all projects")
    if name:
        doc = Path(rag_core.docs_path(pid, name))
        if not doc.is_file():
            raise HTTPException(404, f"Approved document not found: {name}")

        def run(ctx):
            ctx.log(f"Ingesting {pid}/{name}")
            rag_core.ensure_collection()
            result = rag_core.ingest_file(pid, name, progress_cb=_ingest_progress_cb(ctx))
            ctx.log(result["message"])

        return job_manager.submit("ingest", run, target=f"ingest {pid}/{name}", project_id=pid, name=name)

    def run(ctx):
        rag_core.ensure_collection()
        folder = Path(rag_core.project_dir(rag_core.DOCS_DIR, pid))
        files = [p.name for p in folder.iterdir() if visible_file(p) and p.name.lower().endswith((".md", ".txt"))] if folder.is_dir() else []
        ctx.log(f"{len(files)} document(s) to ingest in {pid}")
        for i, fn in enumerate(files, 1):
            ctx.log(f"[{i}/{len(files)}] Ingesting {pid}/{fn}")
            result = rag_core.ingest_file(pid, fn, progress_cb=_ingest_progress_cb(ctx))
            ctx.log(result["message"])

    return job_manager.submit("ingest", run, target=f"ingest {pid} (project)", project_id=pid)


def _index_pages_progress_cb(ctx):
    def cb(done, total):
        ctx.set_progress(f"{done}/{total} pages")
    return cb


def _submit_index_pages(pid, name):
    if pid is None:
        def run(ctx):
            ctx.log("Indexing page images for all approved PDFs")
            rag_core.ensure_page_collection()
            rag_core.index_pages_all(progress_cb=_index_pages_progress_cb(ctx))
            ctx.log("Page indexing finished")

        return job_manager.submit("index_pages", run, target="index pages all projects")
    if name:
        src = Path(rag_core.project_dir(rag_core.PDF_INBOX_DIR, pid)) / name
        if not src.is_file():
            raise HTTPException(404, f"Inbox PDF not found: {name}")

        def run(ctx):
            ctx.log(f"Indexing pages of {pid}/{name}")
            rag_core.ensure_page_collection()
            result = rag_core.index_pages_file(pid, name, progress_cb=_index_pages_progress_cb(ctx))
            ctx.log(result["message"])

        return job_manager.submit("index_pages", run, target=f"index pages {pid}/{name}", project_id=pid, name=name)

    def run(ctx):
        rag_core.ensure_page_collection()
        sources = [
            (p, fn) for (p, fn, _fp) in rag_core.scan_doc_sources(rag_core.PDF_INBOX_DIR)
            if p == pid and fn.lower().endswith(".pdf") and rag_core.finalized_md_path(p, fn)
        ]
        ctx.log(f"{len(sources)} approved PDF(s) to index in {pid}")
        for i, (p, fn) in enumerate(sources, 1):
            ctx.log(f"[{i}/{len(sources)}] Indexing pages of {p}/{fn}")
            result = rag_core.index_pages_file(p, fn, progress_cb=_index_pages_progress_cb(ctx))
            ctx.log(result["message"])

    return job_manager.submit("index_pages", run, target=f"index pages {pid} (project)", project_id=pid)


def _submit_rebuild_text():
    def run(ctx):
        ctx.log("Rebuilding text index collection")
        if rag_core.qdrant.collection_exists(rag_core.COLLECTION_NAME):
            rag_core.qdrant.delete_collection(rag_core.COLLECTION_NAME)
        rag_core.ensure_collection()
        rag_core.ingest_all(progress_cb=_ingest_progress_cb(ctx))
        ctx.log("Text index rebuild finished")

    return job_manager.submit("rebuild_text", run, target="rebuild text index")


def _submit_rebuild_pages():
    def run(ctx):
        ctx.log("Rebuilding page image index collection")
        if rag_core.qdrant.collection_exists(rag_core.PAGE_COLLECTION_NAME):
            rag_core.qdrant.delete_collection(rag_core.PAGE_COLLECTION_NAME)
        rag_core.ensure_page_collection()
        rag_core.index_pages_all(progress_cb=_index_pages_progress_cb(ctx))
        ctx.log("Page index rebuild finished")

    return job_manager.submit("rebuild_pages", run, target="rebuild page index")


def _submit_flatten(pid: str, name: str | None):
    if name:
        path = safe_file_path(rag_core.MD_REVIEW_DIR, pid, name)
        if not path.is_file():
            raise HTTPException(404, f"Review file not found: {name}")

        def run(ctx):
            ctx.log(f"Flattening tables in {pid}/{name}")
            changed = flatten_md_tables.flatten_file(str(path))
            ctx.log(f"Flatten {'updated' if changed else 'unchanged'}: {pid}/{name}")

        return job_manager.submit("flatten", run, target=f"flatten {pid}/{name}", project_id=pid, name=name)

    def run(ctx):
        folder = Path(rag_core.project_dir(rag_core.MD_REVIEW_DIR, pid))
        files = [p for p in folder.iterdir() if visible_file(p) and p.name.lower().endswith(".md")] if folder.is_dir() else []
        ctx.log(f"Flattening {len(files)} review file(s) in {pid}")
        for i, p in enumerate(files, 1):
            changed = flatten_md_tables.flatten_file(str(p))
            ctx.set_progress(f"{i}/{len(files)} files")
            ctx.log(f"[{i}/{len(files)}] {p.name}: {'updated' if changed else 'unchanged'}")

    return job_manager.submit("flatten", run, target=f"flatten {pid} (all)", project_id=pid)


@app.get("/api/jobs")
def list_jobs(active: int = Query(0)):
    return {"jobs": [j.to_dict() for j in job_manager.list(active_only=bool(active))]}


@app.get("/api/jobs/{job_id}")
def get_job(job_id: str):
    job = job_manager.get(job_id)
    if job is None:
        raise HTTPException(404, f"Job not found: {job_id}")
    return job.to_dict()


@app.get("/api/events")
async def events():
    """SSE stream of job state changes: a `snapshot` of active jobs on connect,
    then one `job` event per queued/running/progress/terminal transition.

    Each connection parks one default-executor thread on a blocking q.get with
    a 15s timeout doubling as the heartbeat — fine for 1-2 local tabs. Upgrade
    path if ever needed: asyncio.Queue + loop.call_soon_threadsafe from the
    JobManager worker thread.
    """
    q = job_manager.subscribe()
    loop = asyncio.get_running_loop()

    async def gen():
        try:
            snap = {"type": "snapshot", "jobs": [j.to_dict() for j in job_manager.list(active_only=True)]}
            yield f"event: snapshot\ndata: {json.dumps(snap)}\n\n"
            while True:
                try:
                    job = await loop.run_in_executor(None, functools.partial(q.get, True, 15))
                except queue.Empty:
                    yield ": ping\n\n"
                    continue
                yield f"event: job\ndata: {json.dumps(job)}\n\n"
        finally:
            job_manager.unsubscribe(q)

    return StreamingResponse(
        gen(),
        media_type="text/event-stream",
        headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"},
    )


# --- search ---


class SearchRequest(BaseModel):
    query: str
    project_id: str | None = None
    target_parents: int = 3
    ref: str | None = None  # explicit section/clause/schedule/item ID override ("1.2.3", "Schedule 2")
    include_pages: bool | None = None  # page-image matches; None → server default (ENABLE_VISUAL env, on)


@app.post("/api/search")
def search(body: SearchRequest):
    if not body.query.strip():
        raise HTTPException(400, "query must not be empty")
    try:
        result = rag_core.search_full(
            body.query, project_id=body.project_id, target_parents=body.target_parents,
            ref=body.ref, include_pages=body.include_pages
        )
    except RuntimeError as e:
        raise HTTPException(502, str(e))
    except Exception as e:
        # e.g. the collection does not exist yet on a fresh Qdrant volume (no ingest has ever run)
        raise HTTPException(502, f"Search failed: {e}. If the collection is missing, run an ingest first.")
    return {
        "query": body.query,
        "project_id": body.project_id,
        "results": result["hits"],  # exact ref matches carry an extra "matched_refs" list
        "notes": result["notes"],
        "referenced_by": result["referenced_by"],
        "pages": result["pages"],  # page-image matches (visual retrieval); [] when disabled/unavailable
    }


# --- settings, ollama & MCP config ---


class SettingsUpdate(BaseModel):
    api_port: int | None = None
    qdrant_mode: str | None = None
    qdrant_path: str | None = None
    qdrant_host: str | None = None
    qdrant_port: int | None = None
    ollama_host: str | None = None
    embed_model: str | None = None
    page_embed_model: str | None = None
    vl_model: str | None = None
    enable_visual: bool | None = None
    docling_pipeline: str | None = None
    app_bundle_path: str | None = None
    data_dir: str | None = None


@app.get("/api/settings")
def get_settings():
    return rag_config.load_config(rag_core.BASE_DIR)


@app.put("/api/settings")
def put_settings(body: SettingsUpdate):
    if job_manager.has_active_jobs():
        raise HTTPException(409, "Cannot change settings while a background job is running or queued")
    updates = {k: v for k, v in body.model_dump().items() if v is not None}
    previous = rag_config.load_file_config(rag_core.BASE_DIR)
    try:
        saved = rag_config.save_config(updates, base_dir=rag_core.BASE_DIR)
    except ValueError as e:
        raise HTTPException(400, str(e))
    requires_restart = any(
        saved[k] != previous[k] for k in ("api_port", "qdrant_mode", "qdrant_path", "qdrant_host", "qdrant_port", "data_dir")
    )
    rag_core.reload_config()
    return {"settings": saved, "requires_restart": requires_restart}


def _model_installed(configured_name: str, installed_names: set[str]) -> bool:
    if configured_name in installed_names:
        return True
    if ":" not in configured_name and f"{configured_name}:latest" in installed_names:
        return True
    return any(name.split(":")[0] == configured_name for name in installed_names) if ":" not in configured_name else False


@app.get("/api/ollama/models")
def ollama_models():
    models = []
    reachable = False
    error = None
    try:
        if rag_core.is_openai_compatible_host():
            req = urllib.request.Request(f"{rag_core.OLLAMA_HOST}/models")
            with urllib.request.urlopen(req, timeout=5) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
                raw_models = payload.get("data") or []
                models = [{"name": m["id"], **m} for m in raw_models if m.get("id")]
                reachable = True
        else:
            req = urllib.request.Request(f"{rag_core.OLLAMA_HOST}/api/tags")
            with urllib.request.urlopen(req, timeout=5) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
                models = payload.get("models") or []
                reachable = True
    except Exception as e:
        error = str(e)

    installed_names = {m.get("name", "") for m in models if m.get("name")}
    configured = {
        key: {"name": name, "installed": _model_installed(name, installed_names)}
        for key, name in (
            ("embed_model", rag_core.EMBED_MODEL),
            ("page_embed_model", rag_core.PAGE_EMBED_MODEL),
            ("vl_model", rag_core.VL_MODEL),
        )
    }
    return {"reachable": reachable, "error": error, "models": models, "configured": configured}


class OllamaPullRequest(BaseModel):
    model: str


@app.post("/api/ollama/pull", status_code=201)
def ollama_pull(body: OllamaPullRequest):
    model = body.model.strip()
    if not model:
        raise HTTPException(400, "model must not be empty")
    if rag_core.is_openai_compatible_host():
        raise HTTPException(400, "Model pull is only supported for Ollama hosts (manage /v1 models in your gateway)")

    def run(ctx):
        ctx.log(f"Pulling Ollama model {model}...")
        req = urllib.request.Request(
            f"{rag_core.OLLAMA_HOST}/api/pull",
            data=json.dumps({"name": model, "stream": True}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        with urllib.request.urlopen(req, timeout=1800) as resp:
            last_status = ""
            last_progress = ""
            for raw_line in resp:
                line = raw_line.decode("utf-8", errors="replace").strip()
                if not line:
                    continue
                event = json.loads(line)
                if event.get("error"):
                    raise RuntimeError(event["error"])
                status = event.get("status", "")
                completed = event.get("completed")
                total = event.get("total")
                if isinstance(completed, int) and isinstance(total, int) and total > 0:
                    pct = int((completed / total) * 100)
                    progress_text = f"{status} {pct}%".strip()
                    if progress_text != last_progress:
                        ctx.set_progress(progress_text)
                        last_progress = progress_text
                elif status and status != last_status:
                    if status != last_progress:
                        ctx.set_progress(status)
                        last_progress = status
                    ctx.log(status)
                    last_status = status
        ctx.log(f"Pulled {model}")

    return job_manager.submit("ollama_pull", run, target=f"pull {model}", name=model).to_dict()


@app.get("/api/mcp/config")
def mcp_config():
    python_path = sys.executable
    server_path = str(rag_core.BASE_DIR / "rag_mcp_server.py")
    snippet_obj = {
        "mcp": {
            "shared-rag": {
                "type": "local",
                "command": [python_path, server_path],
                "enabled": True,
            }
        }
    }
    return {
        "python_path": python_path,
        "server_path": server_path,
        "snippet": json.dumps(snippet_obj, indent=2),
    }
