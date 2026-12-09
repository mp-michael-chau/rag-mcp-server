import AppKit
import RAGStudioCore
import SwiftUI
import UniformTypeIdentifiers

private struct SheetDocumentTarget: Identifiable {
    let item: DocumentItem
    var id: String { item.id }
}

struct ProjectDetailView: View {
    @Environment(BackendManager.self) private var backend

    let projectId: String
    let onProjectsChanged: () -> Void

    @State private var selectedStage = "inbox"
    @State private var documents: [DocumentItem] = []
    @State private var isLoading = false
    @State private var isDropTargeted = false
    @State private var reviewTarget: SheetDocumentTarget?
    @State private var approvedTarget: SheetDocumentTarget?
    @State private var pendingOverwriteURLs: [URL] = []
    @State private var overwriteErrorText: String?
    @State private var deleteTarget: DocumentItem?
    @State private var errorMessage: String?

    private var inboxDocs: [DocumentItem] { documents.filter { $0.stage == "inbox" } }
    private var reviewDocs: [DocumentItem] { documents.filter { $0.stage == "review" } }
    private var approvedDocs: [DocumentItem] { documents.filter { $0.stage == "docs" } }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            Picker("", selection: $selectedStage) {
                Text("Inbox (\(inboxDocs.count))").tag("inbox")
                Text("Review (\(reviewDocs.count))").tag("review")
                Text("Approved Docs (\(approvedDocs.count))").tag("docs")
            }
            .pickerStyle(.segmented)
            .padding(12)

            stageList
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8]))
                    .background(Color.accentColor.opacity(0.08))
                    .overlay {
                        VStack(spacing: 8) {
                            Image(systemName: "arrow.down.doc.fill")
                                .font(.largeTitle)
                            Text("Drop PDFs, Spreadsheets, or Markdown to Upload")
                                .font(.headline)
                        }
                    }
                    .padding(10)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .task(id: "\(projectId):\(backend.state == .running)") {
            await loadDocuments()
        }
        .onChange(of: backend.lastTerminalJobId) { _, _ in
            Task { await loadDocuments() }
        }
        .sheet(item: $reviewTarget) { target in
            ReviewEditorView(
                projectId: projectId,
                fileName: target.item.name,
                hasInboxPDF: target.item.hasInboxPdf ?? false,
                inboxPDFName: target.item.inboxPdfName
            ) {
                Task {
                    await loadDocuments()
                    onProjectsChanged()
                }
            }
            .environment(backend)
        }
        .sheet(item: $approvedTarget) { target in
            ApprovedDocView(
                projectId: projectId,
                fileName: target.item.name,
                hasInboxPDF: target.item.hasInboxPdf ?? false,
                inboxPDFName: target.item.inboxPdfName
            )
            .environment(backend)
        }
        .confirmationDialog("Overwrite Existing Files?", isPresented: Binding(
            get: { !pendingOverwriteURLs.isEmpty },
            set: { if !$0 { pendingOverwriteURLs = [] } }
        ), titleVisibility: .visible) {
            Button("Overwrite", role: .destructive) {
                let urls = pendingOverwriteURLs
                pendingOverwriteURLs = []
                Task { await upload(urls: urls, overwrite: true) }
            }
            Button("Cancel", role: .cancel) { pendingOverwriteURLs = [] }
        } message: {
            Text(overwriteErrorText ?? "Some files already exist in this project.")
        }
        .confirmationDialog("Delete \(deleteTarget?.name ?? "")?", isPresented: Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }
        ), titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let item = deleteTarget {
                    Task { await deleteDocument(item) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if deleteTarget?.stage == "docs" {
                Text("Deleting an approved document also removes its indexed text chunks, page vectors, and rendered PNGs.")
            } else {
                Text("Remove this file from \(deleteTarget?.stage ?? "")?")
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

    private var headerBar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(projectId == "global" ? "global (Shared Knowledge)" : projectId)
                    .font(.title2.bold())
                Text("Drag & drop .pdf, .xlsx, .xlsm, .csv, .md, or .txt anywhere here")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                openFilePicker()
            } label: {
                Label("Add Files…", systemImage: "plus")
            }
            Button("Convert All") {
                Task { await triggerJob(type: "convert") }
            }
            Button("Ingest All") {
                Task { await triggerJob(type: "ingest") }
            }
            Button("Index Pages") {
                Task { await triggerJob(type: "index_pages") }
            }
            Button {
                revealProjectInFinder()
            } label: {
                Image(systemName: "folder")
            }
            .help("Reveal Project Folder in Finder")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var stageList: some View {
        let items: [DocumentItem] = switch selectedStage {
        case "inbox": inboxDocs
        case "review": reviewDocs
        default: approvedDocs
        }

        if !BackendManager.shouldLoadDocuments(state: backend.state) {
            ProgressView("Waiting for local backend…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isLoading && items.isEmpty {
            ProgressView("Loading documents…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if items.isEmpty {
            ContentUnavailableView(
                "No Files in \(selectedStage.capitalized)",
                systemImage: "doc.text",
                description: Text(selectedStage == "inbox" ? "Drop PDFs or spreadsheets here to get started." : "Items appear here as they move through the workflow.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(items) { item in
                documentRow(item)
            }
            .listStyle(.inset)
        }
    }

    private func documentRow(_ item: DocumentItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: iconName(for: item.kind))
                .foregroundStyle(.secondary)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(item.name)
                        .font(.body.weight(.medium))
                    if item.alreadyApproved == true {
                        badge("Approved", color: .green)
                    }
                    if let prog = item.convertProgress {
                        let total = prog.totalPages.map { "/\($0)" } ?? ""
                        badge("\(prog.donePages)\(total) pages", color: .orange)
                    }
                    if let chunks = item.chunkCount {
                        badge("\(chunks) chunks", color: .blue)
                    }
                    if let pages = item.pageCount, pages > 0 {
                        badge("\(pages) pages", color: .purple)
                    }
                }
                Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 8) {
                if item.stage == "inbox" {
                    Button("Convert") {
                        Task { await triggerJob(type: "convert", name: item.name) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else if item.stage == "review" {
                    Button("Review") {
                        reviewTarget = SheetDocumentTarget(item: item)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button("Flatten") {
                        Task { await triggerJob(type: "flatten", name: item.name) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button("View") {
                        approvedTarget = SheetDocumentTarget(item: item)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("Re-ingest") {
                        Task { await triggerJob(type: "ingest", name: item.name) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    if item.hasInboxPdf == true, let pdfName = item.inboxPdfName {
                        Button("Index Pages") {
                            Task { await triggerJob(type: "index_pages", name: pdfName) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                Button(role: .destructive) {
                    deleteTarget = item
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 4)
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    private func iconName(for kind: String) -> String {
        switch kind {
        case "pdf": return "doc.richtext"
        case "sheet": return "tablecells"
        case "md": return "doc.plaintext"
        default: return "doc"
        }
    }

    private func loadDocuments() async {
        guard BackendManager.shouldLoadDocuments(state: backend.state) else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            documents = try await backend.api.listDocuments(projectId: projectId)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func triggerJob(type: String, name: String? = nil) async {
        do {
            _ = try await backend.api.createJob(type: type, projectId: projectId, name: name)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteDocument(_ item: DocumentItem) async {
        do {
            try await backend.api.deleteDocument(projectId: projectId, stage: item.stage, name: item.name)
            await loadDocuments()
            onProjectsChanged()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func openFilePicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [
            .pdf,
            .commaSeparatedText,
            .plainText,
            UTType(filenameExtension: "md") ?? .plainText,
            UTType(filenameExtension: "xlsx") ?? .data,
            UTType(filenameExtension: "xlsm") ?? .data,
        ]
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            Task { await upload(urls: panel.urls, overwrite: false) }
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let group = DispatchGroup()
        var urls: [URL] = []
        let lock = NSLock()

        for provider in providers {
            guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { continue }
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                } else if let url = item as? URL {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                }
            }
        }

        group.notify(queue: .main) {
            guard !urls.isEmpty else { return }
            Task { await upload(urls: urls, overwrite: false) }
        }
        return true
    }

    private func upload(urls: [URL], overwrite: Bool) async {
        do {
            let res = try await backend.api.uploadFiles(projectId: projectId, urls: urls, overwrite: overwrite)
            await loadDocuments()
            onProjectsChanged()
            if !res.errors.isEmpty {
                errorMessage = res.errors.map { "\($0.name): \($0.error)" }.joined(separator: "\n")
            }
        } catch let err as APIError where err.statusCode == 409 && !overwrite {
            pendingOverwriteURLs = urls
            overwriteErrorText = err.detail
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func revealProjectInFinder() {
        let stageDir: String = switch selectedStage {
        case "inbox": "pdf_inbox"
        case "review": "md_review"
        default: "my_shared_docs"
        }
        let base = URL(fileURLWithPath: backend.workspacePath).appendingPathComponent(stageDir)
        let target = projectId == "global" ? base : base.appendingPathComponent(projectId)
        NSWorkspace.shared.open(target)
    }
}
