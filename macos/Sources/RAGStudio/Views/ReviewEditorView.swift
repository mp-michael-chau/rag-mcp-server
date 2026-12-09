import RAGStudioCore
import SwiftUI

struct ReviewEditorView: View {
    @Environment(BackendManager.self) private var backend
    @Environment(\.dismiss) private var dismiss

    let projectId: String
    let fileName: String
    let hasInboxPDF: Bool
    let inboxPDFName: String?
    let onApproved: () -> Void

    @State private var content = ""
    @State private var savedContent = ""
    @State private var isLoading = true
    @State private var viewMode: Int = 0 // 0 = Edit, 1 = Preview
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var showOverwriteConfirm = false
    @State private var pendingIngestAfterApprove = false
    @State private var showUnsavedConfirm = false
    @State private var awaitingFlattenJobId: String?

    private var isDirty: Bool { content != savedContent }
    private var isLocked: Bool { backend.isReviewLocked(projectId: projectId, fileName: fileName) }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if isLocked {
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill").foregroundStyle(.orange)
                    Text("A conversion or table-flattening job is targeting this file. Editing and approval are temporarily locked.")
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.12))
            }
            Divider()

            if isLoading {
                ProgressView("Loading review Markdown…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    if hasInboxPDF, let pdfName = inboxPDFName {
                        PDFKitView(url: backend.api.inboxPDFURL(projectId: projectId, name: pdfName))
                            .frame(minWidth: 320, idealWidth: 480)
                    }

                    VStack(spacing: 0) {
                        if viewMode == 0 {
                            MarkdownTextView(text: $content, isEditable: !isLocked)
                        } else {
                            MarkdownPreviewView(markdown: content)
                        }
                    }
                    .frame(minWidth: 360)
                }
            }
        }
        .frame(minWidth: 920, minHeight: 620)
        .interactiveDismissDisabled(isDirty)
        .task {
            await loadContent(showSpinner: true)
        }
        .onChange(of: backend.lastTerminalJobId) { _, jobId in
            guard let jobId, jobId == awaitingFlattenJobId else { return }
            handleFlattenJobUpdate(jobId: jobId)
        }
        .onChange(of: isLocked) { wasLocked, nowLocked in
            if wasLocked && !nowLocked && !isDirty && awaitingFlattenJobId == nil {
                Task { await loadContent(showSpinner: false) }
            }
        }
        .confirmationDialog("Overwrite Approved Document?", isPresented: $showOverwriteConfirm, titleVisibility: .visible) {
            Button("Overwrite", role: .destructive) {
                Task { await performApprove(ingest: pendingIngestAfterApprove, overwrite: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(fileName) already exists in approved docs for \(projectId). Overwrite it?")
        }
        .confirmationDialog("Unsaved Changes", isPresented: $showUnsavedConfirm, titleVisibility: .visible) {
            Button("Save & Close") {
                Task {
                    await save()
                    if !isDirty { dismiss() }
                }
            }
            Button("Discard Changes", role: .destructive) { dismiss() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You have unsaved edits in \(fileName).")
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

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button("Close") {
                if isDirty {
                    showUnsavedConfirm = true
                } else {
                    dismiss()
                }
            }

            Text("\(projectId) / \(fileName)")
                .font(.headline)
                .lineLimit(1)

            if isDirty {
                Text("Edited")
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.2), in: Capsule())
            }

            if let statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Picker("", selection: $viewMode) {
                Text("Edit").tag(0)
                Text("Preview").tag(1)
            }
            .pickerStyle(.segmented)
            .frame(width: 150)

            Button("Save") {
                Task { await save() }
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(isLocked || !isDirty)

            Button("Flatten Tables") {
                Task { await flattenTables() }
            }
            .disabled(isLocked || isDirty)

            Button("Approve") {
                Task { await performApprove(ingest: false, overwrite: false) }
            }
            .disabled(isLocked)

            Button("Approve & Ingest") {
                Task { await performApprove(ingest: true, overwrite: false) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isLocked)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func loadContent(showSpinner: Bool = false) async {
        if showSpinner { isLoading = true }
        defer { if showSpinner { isLoading = false } }
        do {
            let res = try await backend.api.getReview(projectId: projectId, name: fileName)
            content = res.content
            savedContent = res.content
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func save() async {
        do {
            try await backend.api.putReview(projectId: projectId, name: fileName, content: content)
            savedContent = content
            statusMessage = "Saved"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func flattenTables() async {
        do {
            let job = try await backend.api.createJob(type: "flatten", projectId: projectId, name: fileName)
            awaitingFlattenJobId = job.id
            statusMessage = "Flattening tables…"
            handleFlattenJobUpdate(jobId: job.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func handleFlattenJobUpdate(jobId: String) {
        guard let job = backend.jobs.first(where: { $0.id == jobId }) else { return }
        switch BackendManager.resolveTerminalJob(job) {
        case .active:
            return
        case .done:
            awaitingFlattenJobId = nil
            Task {
                await loadContent(showSpinner: false)
                statusMessage = "Tables flattened"
            }
        case .failed(let msg):
            awaitingFlattenJobId = nil
            statusMessage = nil
            errorMessage = msg
        }
    }

    private func performApprove(ingest: Bool, overwrite: Bool) async {
        do {
            if isDirty {
                try await backend.api.putReview(projectId: projectId, name: fileName, content: content)
                savedContent = content
            }
            try await backend.api.approve(projectId: projectId, name: fileName, overwrite: overwrite)
            if ingest {
                _ = try await backend.api.createJob(type: "ingest", projectId: projectId, name: fileName)
            }
            onApproved()
            dismiss()
        } catch let err as APIError where err.statusCode == 409 && !overwrite {
            pendingIngestAfterApprove = ingest
            showOverwriteConfirm = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
