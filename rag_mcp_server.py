# rag_mcp_server.py
import json
import os
import subprocess
import time
import urllib.error
import urllib.request

from fastmcp import FastMCP

from rag_engine import rag_config

mcp = FastMCP("Shared-RAG-Server")


def _format_search_response(result: dict) -> str:
    hits = result.get("hits") if "hits" in result else result.get("results", [])
    pages = result.get("pages") or []
    if not hits and not pages:
        return "No relevant information found."

    formatted_results = []
    notes = result.get("notes") or []
    if notes:
        formatted_results.append("\n".join(notes))

    for hit in hits:
        parts = [f"Project: {hit.get('project_id')}", f"Source: {hit.get('source')}"]
        if hit.get("matched_refs"):
            parts.append(f"Exact ref match: {', '.join(hit['matched_refs'])}")
        if hit.get("headers"):
            parts.append(f"Section: {hit.get('headers')}")
        formatted_results.append(f"[{' | '.join(parts)}]\n{hit.get('text')}")

    if pages:
        lines = ["Page matches (page-image similarity):"]
        for page in pages:
            score = page.get("score")
            lines.append(
                f"- {page.get('source')} p.{page.get('page_number')} (similarity {score:.3f})"
                if isinstance(score, (int, float))
                else f"- {page.get('source')} p.{page.get('page_number')}"
            )
        formatted_results.append("\n".join(lines))

    referenced_by = result.get("referenced_by") or {}
    if referenced_by:
        lines = ["Referenced by:"]
        for rid, sources in referenced_by.items():
            lines.append(f"- {rid}: " + ", ".join(f"{src} ({cnt})" for src, cnt in sources.items()))
        formatted_results.append("\n".join(lines))

    return "\n\n---\n\n".join(formatted_results)


def _wake_and_wait(api_base: str, bundle_path: str, timeout: float = 15.0) -> None:
    if not bundle_path or not os.path.exists(bundle_path):
        raise RuntimeError(
            f"RAG Studio backend is not running and app bundle was not found at {bundle_path}. "
            "Please start RAG Studio and retry."
        )
    subprocess.run(
        ["open", "-g", "-j", "-a", bundle_path, "--args", "--background"],
        check=False,
    )
    deadline = time.monotonic() + timeout
    health_url = f"{api_base}/api/health"
    while time.monotonic() < deadline:
        try:
            req = urllib.request.Request(health_url)
            with urllib.request.urlopen(req, timeout=2) as resp:
                if getattr(resp, "status", 200) == 200:
                    return
        except (urllib.error.URLError, OSError):
            pass
        time.sleep(0.25)
    raise RuntimeError(
        f"RAG Studio backend did not become ready at {api_base} within {int(timeout)}s after auto-wake."
    )


def _http_post_search(api_base: str, payload: dict) -> dict:
    req = urllib.request.Request(
        f"{api_base}/api/search",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        detail = ""
        try:
            err_body = json.loads(e.read().decode("utf-8"))
            detail = err_body.get("detail", "")
        except Exception:
            pass
        raise RuntimeError(detail or f"HTTP {e.code}: {e.reason}") from e


def _proxy_search(payload: dict) -> dict:
    cfg = rag_config.load_config()
    api_base = os.getenv("RAG_API_URL", f"http://127.0.0.1:{cfg['api_port']}").rstrip("/")
    bundle_path = cfg["app_bundle_path"]
    try:
        return _http_post_search(api_base, payload)
    except (urllib.error.URLError, ConnectionError, OSError):
        _wake_and_wait(api_base, bundle_path)
        try:
            return _http_post_search(api_base, payload)
        except (urllib.error.URLError, ConnectionError, OSError) as e:
            raise RuntimeError(f"RAG Studio search request failed after wake: {e}") from e


@mcp.tool()
def search_shared_knowledge(
    query: str,
    project_id: str = None,
    target_parents: int = 3,
    ref: str = None,
    include_pages: bool = False,
) -> str:
    """Search the cross-project shared knowledge base (architecture docs, API specs, common library guides, etc.).

    Uses Parent-Child (Small-to-Big) retrieval: matches against small chunks,
    deduplicates by parent_id, and returns complete large sections to keep full context.

    Section-ID lookup: references like "PS 1.2.3", "Clause 1.2.3(d)", "Section 12",
    "Schedule 2", "Sch.4", "AB1-C2", "1234-56" in the query (or the explicit `ref`
    parameter) are matched exactly against the indexed clause/section IDs — the
    referenced clause/section is returned as the first hit (tagged
    "[Exact ref match: <id>]"), followed by semantic results. When exact matches
    exist, a trailing "Referenced by:" block lists the source files that mention
    the matched reference (useful for compliance-matrix work).

    Page-image matches: with include_pages=true, the query is additionally matched
    against indexed PDF page images (EmbeddingGemma 2 visual retrieval); matching
    pages are appended as a "Page matches:" block (source, page number, similarity).
    Page indexing only covers PDFs whose page indexing job has run — text results
    are returned unchanged either way.

    When project_id is given, only that project is searched, automatically including global shared documents;
    when project_id is omitted, only global shared documents are searched.
    Valid values are "global" plus the first-level folder names under my_shared_docs/ (one folder per project).

    Args:
        query: Search question
        project_id: Restrict the search to a specific project (default: global only)
        target_parents: Number of complete large sections to return (default 3)
        ref: Optional explicit section/clause/schedule/item ID ("1.2.3", "Section 12",
             "Schedule 2", "AB1-C2") overriding auto-detection in the query
        include_pages: Also return page-image matches (default false)
    """
    try:
        if os.getenv("RAG_MCP_DIRECT") == "1":
            from rag_engine import rag_core

            result = rag_core.search_full(
                query,
                project_id=project_id,
                target_parents=target_parents,
                ref=ref,
                include_pages=include_pages,
            )
        else:
            result = _proxy_search({
                "query": query,
                "project_id": project_id,
                "target_parents": target_parents,
                "ref": ref,
                "include_pages": include_pages,
            })
    except RuntimeError as e:
        return f"[Search failed] {e}"

    return _format_search_response(result)


if __name__ == "__main__":
    mcp.run(transport="stdio")
