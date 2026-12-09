import AppKit
import RAGStudioCore
import SwiftUI

struct MenuBarPopoverView: View {
    @Environment(BackendManager.self) private var backend
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
                Text("RAG Studio")
                    .font(.headline)
                Spacer()
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let health = backend.health {
                HStack(spacing: 12) {
                    Label(health.isQdrantHealthy ? "Qdrant OK" : "Qdrant Down", systemImage: "cylinder.split.1x2")
                        .font(.caption)
                        .foregroundStyle(health.isQdrantHealthy ? .green : .red)
                    Label(health.isOllamaHealthy ? "Ollama OK" : "Ollama Down", systemImage: "cpu")
                        .font(.caption)
                        .foregroundStyle(health.isOllamaHealthy ? .green : .orange)
                }
            }

            if !backend.activeJobs.isEmpty {
                Divider()
                ForEach(backend.activeJobs.prefix(3)) { job in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(job.target)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Spacer()
                            Text(job.progress.isEmpty ? job.status : job.progress)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }

            Divider()

            VStack(spacing: 6) {
                Button {
                    openMainWindow()
                } label: {
                    Label("Open RAG Studio", systemImage: "macwindow")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderless)

                Button {
                    Task { await backend.restart() }
                } label: {
                    Label("Restart Backend", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderless)

                Divider()

                Button(role: .destructive) {
                    NSApp.terminate(nil)
                } label: {
                    Label("Quit RAG Studio", systemImage: "power")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(14)
        .frame(width: 280)
    }

    private func openMainWindow() {
        openWindow(id: "main")
        for window in NSApp.windows where window.canBecomeMain {
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private var statusColor: Color {
        switch backend.state {
        case .running: return .green
        case .starting: return .orange
        case .error, .needsWorkspace, .stopped: return .red
        }
    }

    private var statusText: String {
        switch backend.state {
        case .running: return "Running"
        case .starting: return "Starting..."
        case .stopped: return "Stopped"
        case .needsWorkspace: return "Setup Needed"
        case .error: return "Error"
        }
    }
}
