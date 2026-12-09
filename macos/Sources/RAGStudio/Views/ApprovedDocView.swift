import AppKit
import RAGStudioCore
import SwiftUI

struct ApprovedDocView: View {
    @Environment(BackendManager.self) private var backend
    @Environment(\.dismiss) private var dismiss

    let projectId: String
    let fileName: String
    let hasInboxPDF: Bool
    let inboxPDFName: String?

    @State private var content = ""
    @State private var isLoading = true
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button("Close") { dismiss() }
                Text("\(projectId) / \(fileName)")
                    .font(.headline)
                    .lineLimit(1)
                if let statusMessage {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reveal in Finder") {
                    let base = URL(fileURLWithPath: backend.workspacePath).appendingPathComponent("my_shared_docs")
                    let folder = projectId == "global" ? base : base.appendingPathComponent(projectId)
                    NSWorkspace.shared.activateFileViewerSelecting([folder.appendingPathComponent(fileName)])
                }
                Button("Re-ingest") {
                    Task {
                        do {
                            _ = try await backend.api.createJob(type: "ingest", projectId: projectId, name: fileName)
                            statusMessage = "Queued re-ingest"
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            if isLoading {
                ProgressView("Loading document…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    if hasInboxPDF, let pdfName = inboxPDFName {
                        PDFKitView(url: backend.api.inboxPDFURL(projectId: projectId, name: pdfName))
                            .frame(minWidth: 320, idealWidth: 460)
                    }
                    MarkdownPreviewView(markdown: content)
                        .frame(minWidth: 360)
                }
            }
        }
        .frame(minWidth: 880, minHeight: 580)
        .task {
            isLoading = true
            defer { isLoading = false }
            do {
                content = try await backend.api.getDoc(projectId: projectId, name: fileName).content
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        .alert("Error", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }
}
