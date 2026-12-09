import AppKit
import RAGStudioCore
import SwiftUI

struct JobsView: View {
    @Environment(BackendManager.self) private var backend
    @State private var tab = 0
    @State private var expandedJobId: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Jobs & Backend Console")
                    .font(.title2.bold())
                Spacer()
                Picker("", selection: $tab) {
                    Text("Jobs (\(backend.jobs.count))").tag(0)
                    Text("Backend Console").tag(1)
                }
                .pickerStyle(.segmented)
                .frame(width: 260)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            if tab == 0 {
                jobsList
            } else {
                consoleView
            }
        }
    }

    @ViewBuilder
    private var jobsList: some View {
        if backend.jobs.isEmpty {
            ContentUnavailableView("No Jobs Yet", systemImage: "tray", description: Text("Conversion, ingestion, flattening, rebuild, and model pull jobs appear here."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(backend.jobs) { job in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        statusBadge(job.status)
                        Text(job.target)
                            .font(.body.weight(.medium))
                        Spacer()
                        if !job.progress.isEmpty {
                            Text(job.progress)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Button(expandedJobId == job.id ? "Hide Log" : "Log") {
                            expandedJobId = (expandedJobId == job.id) ? nil : job.id
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }

                    if job.isActive {
                        ProgressView()
                            .controlSize(.small)
                    }

                    if let err = job.error, !err.isEmpty {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    if expandedJobId == job.id && !job.log.isEmpty {
                        ScrollView {
                            Text(job.log.joined(separator: "\n"))
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 140)
                        .padding(8)
                        .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(.vertical, 4)
            }
            .listStyle(.inset)
        }
    }

    private var consoleView: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Last \(backend.consoleLogs.count) lines from uvicorn backend")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Copy Logs") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(backend.consoleLogs.joined(separator: "\n"), forType: .string)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            Divider()

            ScrollView {
                Text(backend.consoleLogs.isEmpty ? "(No backend stdout/stderr captured — attached to an already-running backend or no output yet.)" : backend.consoleLogs.joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
    }

    private func statusBadge(_ status: String) -> some View {
        let color: Color = switch status {
        case "running": .blue
        case "queued": .orange
        case "done": .green
        default: .red
        }
        return Text(status.uppercased())
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }
}
