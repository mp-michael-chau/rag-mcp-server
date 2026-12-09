import Foundation
import Observation

public enum BackendState: Equatable, Sendable {
    case needsWorkspace
    case stopped
    case starting
    case running
    case error(String)
}

public struct BackendCommand: Equatable, Sendable {
    public let executable: String
    public let arguments: [String]
}

public enum TerminalJobOutcome: Equatable, Sendable {
    case active
    case done
    case failed(String)
}

@Observable
@MainActor
public final class BackendManager {
    private static let workspaceDefaultsKey = "RAGStudio.workspacePath"
    private static let maxLogLines = 500

    public var workspacePath: String
    public var apiPort: Int = 8100
    public var state: BackendState = .stopped
    public var health: HealthResponse?
    public var jobs: [JobItem] = []
    public var consoleLogs: [String] = []
    public var lastTerminalJobId: String?

    public var api: APIClient {
        APIClient(port: apiPort)
    }

    public var activeJobs: [JobItem] {
        jobs.filter(\.isActive)
    }

    public var hasActiveJobs: Bool {
        !activeJobs.isEmpty
    }

    private var process: Process?
    private var ownedChildProcess = false
    private var attachedBackendPid: Int?
    private var sseTask: Task<Void, Never>?
    private var healthTask: Task<Void, Never>?
    private var previouslyActiveJobIds: Set<String> = []

    public init() {
        let saved = UserDefaults.standard.string(forKey: Self.workspaceDefaultsKey)
        if let saved, Self.isValidWorkspace(saved) {
            self.workspacePath = saved
        } else if let detected = Self.autoDetectWorkspace() {
            self.workspacePath = detected
            UserDefaults.standard.set(detected, forKey: Self.workspaceDefaultsKey)
        } else {
            self.workspacePath = saved ?? ""
        }
        self.apiPort = Self.readConfiguredPort(workspacePath: self.workspacePath) ?? 8100
    }

    nonisolated public static func resolveCommand(workspacePath: String, port: Int) -> BackendCommand {
        let py = URL(fileURLWithPath: workspacePath).appendingPathComponent(".venv/bin/python").path
        return BackendCommand(
            executable: py,
            arguments: ["-m", "uvicorn", "api.app:app", "--host", "127.0.0.1", "--port", "\(port)"]
        )
    }

    nonisolated public static func isValidWorkspace(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let fm = FileManager.default
        let py = URL(fileURLWithPath: path).appendingPathComponent(".venv/bin/python").path
        let api = URL(fileURLWithPath: path).appendingPathComponent("api/app.py").path
        return fm.isExecutableFile(atPath: py) && fm.fileExists(atPath: api)
    }

    nonisolated public static func shouldLoadDocuments(state: BackendState) -> Bool {
        state == .running
    }

    nonisolated public static func resolveTerminalJob(_ job: JobItem) -> TerminalJobOutcome {
        if job.status == "done" {
            return .done
        }
        if job.status == "error" {
            return .failed(job.error ?? "Job failed")
        }
        return .active
    }

    nonisolated public static func autoDetectWorkspace() -> String? {
        var candidates: [URL] = []
        var cursor = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for _ in 0..<6 {
            candidates.append(cursor)
            cursor.deleteLastPathComponent()
        }
        var execCursor = Bundle.main.bundleURL
        for _ in 0..<6 {
            candidates.append(execCursor)
            execCursor.deleteLastPathComponent()
        }
        if let home = FileManager.default.homeDirectoryForCurrentUser as URL? {
            candidates.append(home.appendingPathComponent("Documents/Projects/mcp-servers/rag"))
        }
        for c in candidates where isValidWorkspace(c.path) {
            return c.path
        }
        return nil
    }

    private static func readConfiguredPort(workspacePath: String) -> Int? {
        guard !workspacePath.isEmpty else { return nil }
        let cfgURL = URL(fileURLWithPath: workspacePath).appendingPathComponent("rag_config.json")
        guard let data = try? Data(contentsOf: cfgURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let port = obj["api_port"] as? Int else {
            return nil
        }
        return port
    }

    public func setWorkspace(_ path: String) {
        workspacePath = path
        UserDefaults.standard.set(path, forKey: Self.workspaceDefaultsKey)
        if let port = Self.readConfiguredPort(workspacePath: path) {
            apiPort = port
        }
    }

    public func start() async {
        guard Self.isValidWorkspace(workspacePath) else {
            state = .needsWorkspace
            return
        }
        if state == .starting || state == .running { return }
        apiPort = Self.readConfiguredPort(workspacePath: workspacePath) ?? apiPort
        state = .starting
        NotificationService.shared.requestAuthorizationIfNeeded()

        // Probe existing backend before spawning to enforce single-owner qdrant_local/ lock
        if let existing = try? await api.health() {
            let expected = URL(fileURLWithPath: workspacePath).standardizedFileURL.path
            let actual = URL(fileURLWithPath: existing.workspaceDir).standardizedFileURL.path
            if expected == actual {
                health = existing
                ownedChildProcess = false
                attachedBackendPid = existing.backendPid
                state = .running
                appendLog("[RAGStudio] Attached to running backend (PID \(existing.backendPid))")
                startStreams()
                return
            } else {
                state = .error("Port \(apiPort) is occupied by another workspace: \(existing.workspaceDir)")
                return
            }
        }
        attachedBackendPid = nil

        let cmd = Self.resolveCommand(workspacePath: workspacePath, port: apiPort)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: cmd.executable)
        proc.arguments = cmd.arguments
        proc.currentDirectoryURL = URL(fileURLWithPath: workspacePath)
        var env = ProcessInfo.processInfo.environment
        env["QDRANT_MODE"] = "local"
        env["PYTHONUNBUFFERED"] = "1"
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            let lines = text.components(separatedBy: .newlines).filter { !$0.isEmpty }
            Task { @MainActor [weak self] in
                for line in lines {
                    self?.appendLog(line)
                }
            }
        }
        proc.terminationHandler = { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self else { return }
                pipe.fileHandleForReading.readabilityHandler = nil
                self.process = nil
                if self.ownedChildProcess && self.state != .stopped {
                    self.state = .error("Backend exited unexpectedly (code \(finished.terminationStatus))")
                }
            }
        }

        do {
            try proc.run()
            self.process = proc
            self.ownedChildProcess = true
            appendLog("[RAGStudio] Spawned backend PID \(proc.processIdentifier)")
        } catch {
            state = .error("Failed to launch backend: \(error.localizedDescription)")
            return
        }

        // Wait up to 15s for /api/health, failing fast if child exits early
        for _ in 0..<60 {
            if !proc.isRunning {
                return
            }
            if let h = try? await api.health() {
                health = h
                state = .running
                startStreams()
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        stop()
        state = .error("Backend did not respond on port \(apiPort) within 15s")
    }

    public func stop() {
        sseTask?.cancel()
        sseTask = nil
        healthTask?.cancel()
        healthTask = nil
        state = .stopped
        guard ownedChildProcess, let proc = process, proc.isRunning else {
            process = nil
            return
        }
        proc.terminate()
        let deadline = Date().addingTimeInterval(3.0)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
        }
        process = nil
        ownedChildProcess = false
    }

    public func restart() async {
        let externalPid = !ownedChildProcess ? attachedBackendPid : nil
        stop()
        if let pid = externalPid, pid > 0 {
            kill(pid_t(pid), SIGTERM)
            for _ in 0..<20 {
                if (try? await api.health()) == nil {
                    break
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            if (try? await api.health()) != nil {
                state = .error("Attached backend (PID \(pid)) did not stop. Stop it before restarting to avoid a qdrant_local lock conflict.")
                return
            }
            attachedBackendPid = nil
        }
        try? await Task.sleep(nanoseconds: 250_000_000)
        await start()
    }

    public func refreshHealth() async {
        if let h = try? await api.health() {
            health = h
        }
    }

    public func isReviewLocked(projectId: String, fileName: String) -> Bool {
        let stem = (fileName as NSString).deletingPathExtension
        return activeJobs.contains { job in
            guard job.type == "convert" || job.type == "flatten" else { return false }
            if let jp = job.projectId, jp != projectId { return false }
            guard let jn = job.name else { return true }
            return (jn as NSString).deletingPathExtension == stem
        }
    }

    private func startStreams() {
        sseTask?.cancel()
        sseTask = Task { [weak self] in
            guard let self else { return }
            if let existing = try? await self.api.listJobs() {
                self.mergeJobs(existing)
            }
            let stream = SSEClient().events(baseURL: self.api.baseURL)
            for await event in stream {
                if Task.isCancelled { break }
                switch event {
                case .snapshot(let active):
                    self.mergeJobs(active)
                case .job(let job):
                    self.upsertJob(job)
                }
            }
        }

        healthTask?.cancel()
        healthTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard let self, !Task.isCancelled else { break }
                await self.refreshHealth()
            }
        }
    }

    private func mergeJobs(_ incoming: [JobItem]) {
        for job in incoming {
            upsertJob(job)
        }
    }

    private func upsertJob(_ job: JobItem) {
        if job.isActive {
            previouslyActiveJobIds.insert(job.id)
        } else if previouslyActiveJobIds.remove(job.id) != nil {
            lastTerminalJobId = job.id
            NotificationService.shared.notifyJobFinished(job)
            Task { await refreshHealth() }
        }
        if let idx = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs[idx] = job
        } else {
            jobs.insert(job, at: 0)
        }
        if jobs.count > 100 {
            jobs = Array(jobs.prefix(100))
        }
    }

    private func appendLog(_ line: String) {
        consoleLogs.append(line)
        if consoleLogs.count > Self.maxLogLines {
            consoleLogs.removeFirst(consoleLogs.count - Self.maxLogLines)
        }
    }
}
