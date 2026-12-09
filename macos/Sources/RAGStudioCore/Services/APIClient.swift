import Foundation

public struct APIError: LocalizedError, Sendable {
    public let statusCode: Int
    public let detail: String

    public init(statusCode: Int, detail: String) {
        self.statusCode = statusCode
        self.detail = detail
    }

    public var errorDescription: String? {
        if statusCode > 0 {
            return "HTTP \(statusCode): \(detail)"
        }
        return detail
    }
}

private struct ErrorBody: Decodable {
    let detail: String?
}

public final class APIClient: Sendable {
    public let baseURL: URL
    private let session: URLSession

    public init(baseURL: URL = URL(string: "http://127.0.0.1:8100")!, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    public convenience init(port: Int) {
        self.init(baseURL: URL(string: "http://127.0.0.1:\(port)")!)
    }

    private func endpoint(_ path: String, queryItems: [URLQueryItem] = []) -> URL {
        var components = URLComponents(url: baseURL.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))), resolvingAgainstBaseURL: false)!
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        return components.url!
    }

    private func send<T: Decodable>(_ req: URLRequest, as type: T.Type) async throws -> T {
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw APIError(statusCode: 0, detail: "Invalid response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let detail = (try? JSONDecoder().decode(ErrorBody.self, from: data).detail)
                ?? String(data: data, encoding: .utf8)
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw APIError(statusCode: http.statusCode, detail: detail)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func sendVoid(_ req: URLRequest) async throws {
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw APIError(statusCode: 0, detail: "Invalid response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let detail = (try? JSONDecoder().decode(ErrorBody.self, from: data).detail)
                ?? String(data: data, encoding: .utf8)
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw APIError(statusCode: http.statusCode, detail: detail)
        }
    }

    private func jsonRequest(url: URL, method: String, body: [String: Any?]? = nil) throws -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let body {
            let cleaned = body.compactMapValues { $0 }
            req.httpBody = try JSONSerialization.data(withJSONObject: cleaned)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    public func health() async throws -> HealthResponse {
        try await send(URLRequest(url: endpoint("/api/health")), as: HealthResponse.self)
    }

    public func listProjects() async throws -> [ProjectSummary] {
        try await send(URLRequest(url: endpoint("/api/projects")), as: ProjectsResponse.self).projects
    }

    public func createProject(_ projectId: String) async throws {
        let req = try jsonRequest(url: endpoint("/api/projects"), method: "POST", body: ["project_id": projectId])
        try await sendVoid(req)
    }

    public func deleteProject(_ projectId: String) async throws {
        let req = try jsonRequest(url: endpoint("/api/projects/\(projectId)"), method: "DELETE")
        try await sendVoid(req)
    }

    public func listDocuments(projectId: String) async throws -> [DocumentItem] {
        try await send(URLRequest(url: endpoint("/api/projects/\(projectId)/documents")), as: ProjectDocumentsResponse.self).documents
    }

    public func uploadFiles(projectId: String, urls: [URL], overwrite: Bool = false) async throws -> UploadResponse {
        let boundary = "RAGStudioBoundary-\(UUID().uuidString)"
        var req = URLRequest(url: endpoint("/api/projects/\(projectId)/upload", queryItems: [URLQueryItem(name: "overwrite", value: overwrite ? "1" : "0")]))
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let fileData = try Data(contentsOf: url)
            let filename = url.lastPathComponent
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"files\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
            body.append("Content-Type: application/octet-stream\r\n\r\n".data(using: .utf8)!)
            body.append(fileData)
            body.append("\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body
        return try await send(req, as: UploadResponse.self)
    }

    public func deleteDocument(projectId: String, stage: String, name: String) async throws {
        let req = try jsonRequest(url: endpoint("/api/projects/\(projectId)/documents/\(stage)/\(name)"), method: "DELETE")
        try await sendVoid(req)
    }

    public func getReview(projectId: String, name: String) async throws -> TextContentResponse {
        try await send(URLRequest(url: endpoint("/api/projects/\(projectId)/review/\(name)")), as: TextContentResponse.self)
    }

    public func putReview(projectId: String, name: String, content: String) async throws {
        let req = try jsonRequest(url: endpoint("/api/projects/\(projectId)/review/\(name)"), method: "PUT", body: ["content": content])
        try await sendVoid(req)
    }

    public func getDoc(projectId: String, name: String) async throws -> TextContentResponse {
        try await send(URLRequest(url: endpoint("/api/projects/\(projectId)/docs/\(name)")), as: TextContentResponse.self)
    }

    public func approve(projectId: String, name: String, overwrite: Bool = false) async throws {
        let url = endpoint("/api/projects/\(projectId)/approve/\(name)", queryItems: [URLQueryItem(name: "overwrite", value: overwrite ? "1" : "0")])
        let req = try jsonRequest(url: url, method: "POST")
        try await sendVoid(req)
    }

    public func inboxPDFURL(projectId: String, name: String) -> URL {
        endpoint("/api/projects/\(projectId)/inbox/\(name)")
    }

    public func pageImageURL(relPath: String) -> URL? {
        let parts = relPath.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 3 else { return nil }
        let pid = String(parts[0])
        let page = String(parts.last!)
        let stem = parts.dropFirst().dropLast().joined(separator: "/")
        return endpoint("/api/projects/\(pid)/pages/\(stem)/\(page)")
    }

    public func createJob(type: String, projectId: String? = nil, name: String? = nil) async throws -> JobItem {
        let req = try jsonRequest(url: endpoint("/api/jobs"), method: "POST", body: [
            "type": type,
            "project_id": projectId,
            "name": name,
        ])
        return try await send(req, as: JobItem.self)
    }

    public func listJobs(activeOnly: Bool = false) async throws -> [JobItem] {
        let url = endpoint("/api/jobs", queryItems: [URLQueryItem(name: "active", value: activeOnly ? "1" : "0")])
        return try await send(URLRequest(url: url), as: JobsResponse.self).jobs
    }

    public func search(query: String, projectId: String?, targetParents: Int, ref: String?, includePages: Bool) async throws -> SearchResponse {
        var body: [String: Any?] = [
            "query": query,
            "target_parents": targetParents,
            "include_pages": includePages,
        ]
        if let projectId, !projectId.isEmpty {
            body["project_id"] = projectId
        }
        if let ref, !ref.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["ref"] = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let req = try jsonRequest(url: endpoint("/api/search"), method: "POST", body: body)
        return try await send(req, as: SearchResponse.self)
    }

    public func getSettings() async throws -> AppSettings {
        try await send(URLRequest(url: endpoint("/api/settings")), as: AppSettings.self)
    }

    public func putSettings(_ settings: AppSettings) async throws -> SettingsSaveResponse {
        var req = URLRequest(url: endpoint("/api/settings"))
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(settings)
        return try await send(req, as: SettingsSaveResponse.self)
    }

    public func getOllamaModels() async throws -> OllamaModelsResponse {
        try await send(URLRequest(url: endpoint("/api/ollama/models")), as: OllamaModelsResponse.self)
    }

    public func pullOllamaModel(_ model: String) async throws -> JobItem {
        let req = try jsonRequest(url: endpoint("/api/ollama/pull"), method: "POST", body: ["model": model])
        return try await send(req, as: JobItem.self)
    }

    public func getMCPConfig() async throws -> MCPConfigResponse {
        try await send(URLRequest(url: endpoint("/api/mcp/config")), as: MCPConfigResponse.self)
    }
}
