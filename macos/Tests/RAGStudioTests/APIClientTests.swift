import Foundation
import XCTest
@testable import RAGStudioCore

final class APIClientTests: XCTestCase {
    func testDecodeHealthResponse() throws {
        let json = """
        {
          "qdrant": "ok",
          "ollama": "ok",
          "qdrant_mode": "local",
          "backend_pid": 1234,
          "workspace_dir": "/tmp/rag",
          "text_points_count": 0,
          "page_points_count": 0,
          "approved_docs_count": 5,
          "needs_initial_rebuild": true
        }
        """.data(using: .utf8)!

        let health = try JSONDecoder().decode(HealthResponse.self, from: json)
        XCTAssertEqual(health.qdrant, "ok")
        XCTAssertEqual(health.qdrantMode, "local")
        XCTAssertEqual(health.workspaceDir, "/tmp/rag")
        XCTAssertEqual(health.approvedDocsCount, 5)
        XCTAssertTrue(health.needsInitialRebuild)
    }

    func testDecodeDocumentItemAndSearchResponse() throws {
        let docJSON = """
        {
          "name": "spec.md",
          "stage": "docs",
          "kind": "md",
          "size": 1024,
          "mtime": 1700000000.0,
          "has_inbox_pdf": true,
          "inbox_pdf_name": "spec.pdf",
          "chunk_count": 12,
          "page_count": 4
        }
        """.data(using: .utf8)!
        let doc = try JSONDecoder().decode(DocumentItem.self, from: docJSON)
        XCTAssertEqual(doc.hasInboxPdf, true)
        XCTAssertEqual(doc.inboxPdfName, "spec.pdf")
        XCTAssertEqual(doc.chunkCount, 12)
        XCTAssertEqual(doc.pageCount, 4)

        let searchJSON = """
        {
          "query": "1.2.3",
          "project_id": "p1",
          "results": [
            {
              "score": 1.0,
              "project_id": "p1",
              "source": "spec.md",
              "headers": "Spec > 1.2.3",
              "text": "Body",
              "matched_refs": ["1.2.3"]
            }
          ],
          "notes": [],
          "referenced_by": {"1.2.3": {"tq.md": 2}},
          "pages": [
            {"project_id": "p1", "source": "spec.pdf", "page_number": 3, "score": 0.91, "page_image": "p1/spec/page-0003.png"}
          ]
        }
        """.data(using: .utf8)!
        let res = try JSONDecoder().decode(SearchResponse.self, from: searchJSON)
        XCTAssertEqual(res.results.first?.matchedRefs, ["1.2.3"])
        XCTAssertEqual(res.referencedBy["1.2.3"]?["tq.md"], 2)
        XCTAssertEqual(res.pages.first?.pageImage, "p1/spec/page-0003.png")
    }

    func testSSEParserFramesAndHeartbeat() {
        var parser = SSEParser()
        XCTAssertNil(parser.feed(line: ": ping"))
        XCTAssertNil(parser.feed(line: "event: snapshot"))
        XCTAssertNil(parser.feed(line: #"data: {"type":"snapshot","jobs":[]}"#))
        let evt1 = parser.feed(line: "")
        guard case .snapshot(let jobs) = evt1 else {
            return XCTFail("Expected snapshot event")
        }
        XCTAssertTrue(jobs.isEmpty)

        XCTAssertNil(parser.feed(line: "event: job"))
        XCTAssertNil(parser.feed(line: #"data: {"id":"abc","type":"convert","target":"t","status":"running","progress":"1/2","log":[],"created_at":1.0}"#))
        let evt2 = parser.feed(line: "")
        guard case .job(let job) = evt2 else {
            return XCTFail("Expected job event")
        }
        XCTAssertEqual(job.id, "abc")
        XCTAssertEqual(job.status, "running")
    }

    func testResolveBackendCommand() {
        let cmd = BackendManager.resolveCommand(workspacePath: "/tmp/rag", port: 8100)
        XCTAssertEqual(cmd.executable, "/tmp/rag/.venv/bin/python")
        XCTAssertEqual(cmd.arguments, ["-m", "uvicorn", "api.app:app", "--host", "127.0.0.1", "--port", "8100"])
    }

    func testShouldLoadDocumentsOnlyWhenRunning() {
        XCTAssertFalse(BackendManager.shouldLoadDocuments(state: .stopped))
        XCTAssertFalse(BackendManager.shouldLoadDocuments(state: .starting))
        XCTAssertFalse(BackendManager.shouldLoadDocuments(state: .error("boom")))
        XCTAssertTrue(BackendManager.shouldLoadDocuments(state: .running))
    }

    func testResolveTerminalJobStatusDistinguishesDoneAndError() {
        let doneJob = JobItem(
            id: "j1", type: "flatten", target: "t", projectId: "p1", name: "a.md",
            status: "done", progress: "", log: [], error: nil, createdAt: 1, startedAt: 1, finishedAt: 2
        )
        let errJob = JobItem(
            id: "j2", type: "flatten", target: "t", projectId: "p1", name: "a.md",
            status: "error", progress: "", log: [], error: "Parse failed", createdAt: 1, startedAt: 1, finishedAt: 2
        )
        let runningJob = JobItem(
            id: "j3", type: "flatten", target: "t", projectId: "p1", name: "a.md",
            status: "running", progress: "", log: [], error: nil, createdAt: 1, startedAt: 1, finishedAt: nil
        )
        XCTAssertEqual(BackendManager.resolveTerminalJob(doneJob), .done)
        XCTAssertEqual(BackendManager.resolveTerminalJob(errJob), .failed("Parse failed"))
        XCTAssertEqual(BackendManager.resolveTerminalJob(runningJob), .active)
    }
}
