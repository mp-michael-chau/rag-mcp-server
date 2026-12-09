import Foundation

public struct HealthResponse: Codable, Sendable {
    public let qdrant: String
    public let ollama: String
    public let qdrantMode: String
    public let backendPid: Int
    public let workspaceDir: String
    public let textPointsCount: Int?
    public let pagePointsCount: Int?
    public let approvedDocsCount: Int
    public let needsInitialRebuild: Bool

    enum CodingKeys: String, CodingKey {
        case qdrant
        case ollama
        case qdrantMode = "qdrant_mode"
        case backendPid = "backend_pid"
        case workspaceDir = "workspace_dir"
        case textPointsCount = "text_points_count"
        case pagePointsCount = "page_points_count"
        case approvedDocsCount = "approved_docs_count"
        case needsInitialRebuild = "needs_initial_rebuild"
    }

    public var isQdrantHealthy: Bool { qdrant == "ok" }
    public var isOllamaHealthy: Bool { ollama == "ok" }
}

public struct ProjectsResponse: Codable, Sendable {
    public let projects: [ProjectSummary]
}

public struct ProjectSummary: Codable, Identifiable, Hashable, Sendable {
    public let projectId: String
    public let counts: [String: Int]

    public var id: String { projectId }

    enum CodingKeys: String, CodingKey {
        case projectId = "project_id"
        case counts
    }
}

public struct ConvertProgress: Codable, Hashable, Sendable {
    public let donePages: Int
    public let totalPages: Int?

    enum CodingKeys: String, CodingKey {
        case donePages = "done_pages"
        case totalPages = "total_pages"
    }
}

public struct DocumentItem: Codable, Identifiable, Hashable, Sendable {
    public let name: String
    public let stage: String
    public let kind: String
    public let size: Int64
    public let mtime: Double
    public let alreadyApproved: Bool?
    public let convertProgress: ConvertProgress?
    public let chunkCount: Int?
    public let pageCount: Int?
    public let hasInboxPdf: Bool?
    public let inboxPdfName: String?

    public var id: String { "\(stage)/\(name)" }

    enum CodingKeys: String, CodingKey {
        case name, stage, kind, size, mtime
        case alreadyApproved = "already_approved"
        case convertProgress = "convert_progress"
        case chunkCount = "chunk_count"
        case pageCount = "page_count"
        case hasInboxPdf = "has_inbox_pdf"
        case inboxPdfName = "inbox_pdf_name"
    }
}

public struct ProjectDocumentsResponse: Codable, Sendable {
    public let projectId: String
    public let documents: [DocumentItem]

    enum CodingKeys: String, CodingKey {
        case projectId = "project_id"
        case documents
    }
}

public struct UploadSavedItem: Codable, Sendable {
    public let name: String
    public let stage: String
}

public struct UploadErrorItem: Codable, Sendable {
    public let name: String
    public let error: String
    public let conflict: Bool?
}

public struct UploadResponse: Codable, Sendable {
    public let saved: [UploadSavedItem]
    public let errors: [UploadErrorItem]
}

public struct TextContentResponse: Codable, Sendable {
    public let projectId: String
    public let name: String
    public let content: String

    enum CodingKeys: String, CodingKey {
        case projectId = "project_id"
        case name, content
    }
}

public struct JobItem: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let type: String
    public let target: String
    public let projectId: String?
    public let name: String?
    public let status: String
    public let progress: String
    public let log: [String]
    public let error: String?
    public let createdAt: Double
    public let startedAt: Double?
    public let finishedAt: Double?

    public var isActive: Bool {
        status == "queued" || status == "running"
    }

    enum CodingKeys: String, CodingKey {
        case id, type, target, name, status, progress, log, error
        case projectId = "project_id"
        case createdAt = "created_at"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
    }
}

public struct JobsResponse: Codable, Sendable {
    public let jobs: [JobItem]
}

public struct SearchHit: Codable, Identifiable, Hashable, Sendable {
    public let score: Double?
    public let projectId: String?
    public let source: String?
    public let headers: String?
    public let text: String?
    public let matchedRefs: [String]?

    public var id: String {
        "\(projectId ?? ""):\(source ?? ""):\(headers ?? ""):\((text ?? "").prefix(48))"
    }

    enum CodingKeys: String, CodingKey {
        case score
        case projectId = "project_id"
        case source, headers, text
        case matchedRefs = "matched_refs"
    }
}

public struct PageMatch: Codable, Identifiable, Hashable, Sendable {
    public let projectId: String?
    public let source: String?
    public let pageNumber: Int?
    public let score: Double?
    public let pageImage: String?

    public var id: String {
        pageImage ?? "\(projectId ?? ""):\(source ?? ""):\(pageNumber ?? 0)"
    }

    enum CodingKeys: String, CodingKey {
        case projectId = "project_id"
        case source
        case pageNumber = "page_number"
        case score
        case pageImage = "page_image"
    }
}

public struct SearchResponse: Codable, Sendable {
    public let query: String
    public let projectId: String?
    public let results: [SearchHit]
    public let notes: [String]
    public let referencedBy: [String: [String: Int]]
    public let pages: [PageMatch]

    enum CodingKeys: String, CodingKey {
        case query
        case projectId = "project_id"
        case results, notes
        case referencedBy = "referenced_by"
        case pages
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var apiPort: Int
    public var qdrantMode: String
    public var qdrantPath: String
    public var qdrantHost: String
    public var qdrantPort: Int
    public var ollamaHost: String
    public var embedModel: String
    public var pageEmbedModel: String
    public var vlModel: String
    public var enableVisual: Bool
    public var doclingPipeline: String
    public var appBundlePath: String

    enum CodingKeys: String, CodingKey {
        case apiPort = "api_port"
        case qdrantMode = "qdrant_mode"
        case qdrantPath = "qdrant_path"
        case qdrantHost = "qdrant_host"
        case qdrantPort = "qdrant_port"
        case ollamaHost = "ollama_host"
        case embedModel = "embed_model"
        case pageEmbedModel = "page_embed_model"
        case vlModel = "vl_model"
        case enableVisual = "enable_visual"
        case doclingPipeline = "docling_pipeline"
        case appBundlePath = "app_bundle_path"
    }
}

public struct SettingsSaveResponse: Codable, Sendable {
    public let settings: AppSettings
    public let requiresRestart: Bool

    enum CodingKeys: String, CodingKey {
        case settings
        case requiresRestart = "requires_restart"
    }
}

public struct OllamaInstalledModel: Codable, Identifiable, Hashable, Sendable {
    public let name: String
    public let size: Int64?

    public var id: String { name }
}

public struct OllamaConfiguredModel: Codable, Hashable, Sendable {
    public let name: String
    public let installed: Bool
}

public struct OllamaModelsResponse: Codable, Sendable {
    public let reachable: Bool
    public let error: String?
    public let models: [OllamaInstalledModel]
    public let configured: [String: OllamaConfiguredModel]
}

public struct MCPConfigResponse: Codable, Sendable {
    public let pythonPath: String
    public let serverPath: String
    public let snippet: String

    enum CodingKeys: String, CodingKey {
        case pythonPath = "python_path"
        case serverPath = "server_path"
        case snippet
    }
}
