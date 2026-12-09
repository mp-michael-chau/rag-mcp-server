import Foundation

public enum SSEEvent: Sendable {
    case snapshot([JobItem])
    case job(JobItem)
}

private struct SSESnapshotEnvelope: Decodable {
    let type: String
    let jobs: [JobItem]
}

public struct SSEParser: Sendable {
    private var eventName: String?
    private var dataLines: [String] = []

    public init() {}

    public mutating func feed(line rawLine: String) -> SSEEvent? {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        if line.isEmpty {
            defer {
                eventName = nil
                dataLines.removeAll()
            }
            guard !dataLines.isEmpty else { return nil }
            let payload = dataLines.joined(separator: "\n")
            guard let data = payload.data(using: .utf8) else { return nil }
            let decoder = JSONDecoder()
            switch eventName {
            case "snapshot":
                if let snap = try? decoder.decode(SSESnapshotEnvelope.self, from: data) {
                    return .snapshot(snap.jobs)
                }
            case "job":
                if let job = try? decoder.decode(JobItem.self, from: data) {
                    return .job(job)
                }
            default:
                break
            }
            return nil
        }
        if line.hasPrefix(":") {
            return nil
        }
        if line.hasPrefix("event:") {
            eventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
        } else if line.hasPrefix("data:") {
            dataLines.append(line.dropFirst(5).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }
}

public final class SSEClient: Sendable {
    public init() {}

    public func events(baseURL: URL) -> AsyncStream<SSEEvent> {
        AsyncStream { continuation in
            let task = Task {
                let url = baseURL.appendingPathComponent("api/events")
                while !Task.isCancelled {
                    do {
                        var req = URLRequest(url: url)
                        req.timeoutInterval = 300
                        let (bytes, response) = try await URLSession.shared.bytes(for: req)
                        if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                            var parser = SSEParser()
                            for try await line in bytes.lines {
                                if Task.isCancelled { break }
                                if let event = parser.feed(line: line) {
                                    continuation.yield(event)
                                }
                            }
                        }
                    } catch {
                        if Task.isCancelled { break }
                    }
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}
