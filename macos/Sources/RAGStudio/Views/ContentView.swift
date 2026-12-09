import RAGStudioCore
import SwiftUI

enum SidebarItem: Hashable {
    case search
    case jobs
    case project(String)
}

struct ContentView: View {
    @Environment(BackendManager.self) private var backend
    @State private var selection: SidebarItem? = .project("global")
    @State private var projects: [ProjectSummary] = []
    @State private var showNewProjectSheet = false
    @State private var newProjectName = ""
    @State private var newProjectError: String?
    @State private var projectToDelete: String?
    @State private var actionError: String?

    var body: some View {
        Group {
            if backend.state == .needsWorkspace {
                WorkspaceSetupView()
            } else {
                mainSplitView
            }
        }
        .task(id: backend.state) {
            if backend.state == .running {
                await loadProjects()
            }
        }
        .onChange(of: backend.lastTerminalJobId) { _, _ in
            Task { await loadProjects() }
        }
        .sheet(isPresented: $showNewProjectSheet) {
            newProjectSheet
        }
        .confirmationDialog(
            "Delete Project \(projectToDelete ?? "")?",
            isPresented: Binding(
                get: { projectToDelete != nil },
                set: { if !$0 { projectToDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Project & All Vectors", role: .destructive) {
                if let pid = projectToDelete {
                    Task { await deleteProject(pid) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes all inbox, review, approved documents, rendered page PNGs, and indexed vectors for this project.")
        }
        .alert("Error", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    private var mainSplitView: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section("Workspace") {
                    Label("Search", systemImage: "magnifyingglass")
                        .tag(SidebarItem.search)
                    HStack {
                        Label("Jobs", systemImage: "gearshape.2")
                        Spacer()
                        if !backend.activeJobs.isEmpty {
                            Text("\(backend.activeJobs.count)")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.2), in: Capsule())
                        }
                    }
                    .tag(SidebarItem.jobs)
                }

                Section {
                    ForEach(projects) { project in
                        HStack {
                            Label(
                                project.projectId == "global" ? "global (shared)" : project.projectId,
                                systemImage: project.projectId == "global" ? "globe" : "folder"
                            )
                            Spacer()
                            let total = (project.counts["inbox"] ?? 0) + (project.counts["review"] ?? 0) + (project.counts["docs"] ?? 0)
                            if total > 0 {
                                Text("\(total)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .tag(SidebarItem.project(project.projectId))
                        .contextMenu {
                            if project.projectId != "global" {
                                Button("Delete Project…", role: .destructive) {
                                    projectToDelete = project.projectId
                                }
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("Projects")
                        Spacer()
                        Button {
                            newProjectName = ""
                            newProjectError = nil
                            showNewProjectSheet = true
                        } label: {
                            Image(systemName: "plus")
                        }
                        .buttonStyle(.borderless)
                        .help("New Project")
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 300)
        } detail: {
            VStack(spacing: 0) {
                statusBanners
                detailBody
            }
        }
    }

    @ViewBuilder
    private var statusBanners: some View {
        switch backend.state {
        case .starting:
            banner(color: .orange, icon: "hourglass", text: "Starting local Python backend…")
        case .error(let msg):
            banner(color: .red, icon: "exclamationmark.triangle.fill", text: msg, actionTitle: "Retry") {
                Task { await backend.restart() }
            }
        case .stopped:
            banner(color: .red, icon: "stop.circle", text: "Backend is stopped.", actionTitle: "Start") {
                Task { await backend.start() }
            }
        default:
            EmptyView()
        }

        if let health = backend.health, !health.isQdrantHealthy {
            banner(
                color: .red,
                icon: "cylinder.split.1x2",
                text: "Qdrant error: \(health.qdrant)",
                actionTitle: "Restart Backend"
            ) {
                Task { await backend.restart() }
            }
        }

        if let health = backend.health, !health.isOllamaHealthy {
            banner(
                color: .orange,
                icon: "cpu",
                text: "Ollama is unreachable. Start Ollama to convert images, ingest, or search."
            )
        }

        if let health = backend.health, health.needsInitialRebuild {
            banner(
                color: .blue,
                icon: "arrow.triangle.2.circlepath",
                text: "Found \(health.approvedDocsCount) approved document(s), but local vector index is empty.",
                actionTitle: "Rebuild Text Index"
            ) {
                Task {
                    _ = try? await backend.api.createJob(type: "rebuild_text")
                }
            }
        }
    }

    private func banner(color: Color, icon: String, text: String, actionTitle: String? = nil, action: (() -> Void)? = nil) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(color)
            Text(text)
                .font(.callout)
            Spacer()
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(color.opacity(0.1))
    }

    @ViewBuilder
    private var detailBody: some View {
        switch selection {
        case .search:
            SearchView(projects: projects)
        case .jobs:
            JobsView()
        case .project(let pid):
            ProjectDetailView(projectId: pid) {
                Task { await loadProjects() }
            }
        case nil:
            Text("Select an item from the sidebar")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var newProjectSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Create Project")
                .font(.headline)
            TextField("Project ID (e.g. clpe-cdhk)", text: $newProjectName)
                .textFieldStyle(.roundedBorder)
            if let newProjectError {
                Text(newProjectError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { showNewProjectSheet = false }
                Button("Create") {
                    Task { await createProject() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(newProjectName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }

    private func loadProjects() async {
        do {
            let list = try await backend.api.listProjects()
            projects = list.sorted { a, b in
                if a.projectId == "global" { return true }
                if b.projectId == "global" { return false }
                return a.projectId.localizedCaseInsensitiveCompare(b.projectId) == .orderedAscending
            }
        } catch {
            // Transient startup failures are covered by backend state banner
        }
    }

    private func createProject() async {
        let pid = newProjectName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await backend.api.createProject(pid)
            showNewProjectSheet = false
            await loadProjects()
            selection = .project(pid)
        } catch {
            newProjectError = error.localizedDescription
        }
    }

    private func deleteProject(_ pid: String) async {
        do {
            try await backend.api.deleteProject(pid)
            if selection == .project(pid) {
                selection = .project("global")
            }
            await loadProjects()
        } catch {
            actionError = error.localizedDescription
        }
    }
}
