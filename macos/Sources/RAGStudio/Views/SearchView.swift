import AppKit
import RAGStudioCore
import SwiftUI

struct SearchView: View {
    @Environment(BackendManager.self) private var backend

    let projects: [ProjectSummary]

    @State private var query = ""
    @State private var selectedProjectId = "global"
    @State private var refId = ""
    @State private var targetParents = 3
    @State private var includePages = true
    @State private var isSearching = false
    @State private var response: SearchResponse?
    @State private var errorMessage: String?
    @State private var previewPage: PageMatch?

    var body: some View {
        VStack(spacing: 0) {
            searchControls
            Divider()
            resultsBody
        }
        .sheet(item: $previewPage) { page in
            pagePreviewSheet(page)
        }
    }

    private var searchControls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                TextField("Search specifications, clauses, drawings, or ask a question…", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        Task { await runSearch() }
                    }
                Button {
                    Task { await runSearch() }
                } label: {
                    if isSearching {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Search", systemImage: "magnifyingglass")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSearching)
            }

            HStack(spacing: 14) {
                Picker("Project", selection: $selectedProjectId) {
                    Text("global").tag("global")
                    ForEach(projects.filter { $0.projectId != "global" }) { p in
                        Text(p.projectId).tag(p.projectId)
                    }
                }
                .frame(maxWidth: 220)

                TextField("Explicit Ref ID (optional, e.g. PS 1.2.3)", text: $refId)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 240)

                Stepper("Results: \(targetParents)", value: $targetParents, in: 1...10)

                Toggle("Visual Pages", isOn: $includePages)

                Spacer()
            }
        }
        .padding(14)
    }

    @ViewBuilder
    private var resultsBody: some View {
        if let errorMessage {
            ContentUnavailableView("Search Failed", systemImage: "exclamationmark.triangle", description: Text(errorMessage))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let response {
            if response.results.isEmpty && response.pages.isEmpty {
                ContentUnavailableView("No Matches", systemImage: "doc.text.magnifyingglass", description: Text("Try broadening your query or checking another project."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !response.notes.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(response.notes, id: \.self) { note in
                                    Text(note)
                                        .font(.caption)
                                }
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                        }

                        if !response.pages.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Page Matches")
                                    .font(.headline)
                                ScrollView(.horizontal, showsIndicators: true) {
                                    HStack(spacing: 12) {
                                        ForEach(response.pages) { page in
                                            pageThumbnailCard(page)
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }

                        ForEach(response.results) { hit in
                            hitCard(hit)
                        }

                        if !response.referencedBy.isEmpty {
                            referencedByCard(response.referencedBy)
                        }
                    }
                    .padding(16)
                }
            }
        } else {
            ContentUnavailableView(
                "Search Knowledge Base",
                systemImage: "magnifyingglass",
                description: Text("Supports semantic text search, exact clause/section lookup (e.g. PS 1.2.3, Schedule 2), and visual page matching.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func hitCard(_ hit: SearchHit) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(hit.projectId ?? "global")
                    .font(.caption.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                Text(hit.source ?? "")
                    .font(.subheadline.weight(.semibold))
                if let refs = hit.matchedRefs, !refs.isEmpty {
                    ForEach(refs, id: \.self) { rid in
                        Text("Exact ref: \(rid)")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.18), in: Capsule())
                            .foregroundStyle(.green)
                    }
                }
                Spacer()
                if let score = hit.score {
                    Text(String(format: "%.3f", score))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(hit.text ?? "", forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copy Section Text")
            }

            if let headers = hit.headers, !headers.isEmpty {
                Text(headers)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text(hit.text ?? "")
                .font(.body)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func referencedByCard(_ refs: [String: [String: Int]]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Referenced By")
                .font(.headline)
            ForEach(refs.keys.sorted(), id: \.self) { rid in
                let sources = refs[rid] ?? [:]
                let summary = sources.sorted { $0.value > $1.value }.map { "\($0.key) (\($0.value))" }.joined(separator: ", ")
                Text("• \(rid): \(summary)")
                    .font(.callout)
                    .textSelection(.enabled)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    private func pageThumbnailCard(_ page: PageMatch) -> some View {
        Button {
            previewPage = page
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                if let rel = page.pageImage, let url = backend.api.pageImageURL(relPath: rel) {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let img):
                            img.resizable().scaledToFit()
                        case .failure:
                            Image(systemName: "photo").foregroundStyle(.secondary)
                        default:
                            ProgressView()
                        }
                    }
                    .frame(width: 140, height: 180)
                    .background(Color.black.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                Text(page.source ?? "")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                HStack {
                    Text("p.\(page.pageNumber ?? 0)")
                    Spacer()
                    if let score = page.score {
                        Text(String(format: "%.3f", score))
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            .frame(width: 140)
            .padding(8)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private func pagePreviewSheet(_ page: PageMatch) -> some View {
        VStack(spacing: 12) {
            HStack {
                Text("\(page.source ?? "") — Page \(page.pageNumber ?? 0)")
                    .font(.headline)
                Spacer()
                Button("Close") { previewPage = nil }
            }
            if let rel = page.pageImage, let url = backend.api.pageImageURL(relPath: rel) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let img):
                        ScrollView([.horizontal, .vertical]) {
                            img.resizable().scaledToFit()
                        }
                    case .failure:
                        Text("Failed to load page image")
                    default:
                        ProgressView()
                    }
                }
            }
        }
        .padding(16)
        .frame(minWidth: 680, minHeight: 760)
    }

    private func runSearch() async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        isSearching = true
        errorMessage = nil
        defer { isSearching = false }
        do {
            response = try await backend.api.search(
                query: q,
                projectId: selectedProjectId == "global" ? nil : selectedProjectId,
                targetParents: targetParents,
                ref: refId.isEmpty ? nil : refId,
                includePages: includePages
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
