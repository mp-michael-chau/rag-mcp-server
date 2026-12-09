import AppKit
import RAGStudioCore
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @Environment(BackendManager.self) private var backend

    @State private var settings: AppSettings?
    @State private var originalSettings: AppSettings?
    @State private var ollamaInfo: OllamaModelsResponse?
    @State private var mcpConfig: MCPConfigResponse?
    @State private var launchAtLogin = (SMAppService.mainApp.status == .enabled)
    @State private var saveMessage: String?
    @State private var errorMessage: String?
    @State private var testQueryOutput: String?
    @State private var confirmRebuildText = false
    @State private var confirmRebuildPages = false
    @State private var showRestartPrompt = false

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label("General", systemImage: "gear") }

            ollamaTab
                .tabItem { Label("Ollama & Models", systemImage: "cpu") }

            maintenanceTab
                .tabItem { Label("Maintenance", systemImage: "wrench.and.screwdriver") }

            mcpTab
                .tabItem { Label("MCP / Kilo", systemImage: "link") }
        }
        .padding(18)
        .frame(width: 610, height: 470)
        .task {
            await loadAll()
        }
        .alert("Backend Restart Required", isPresented: $showRestartPrompt) {
            Button("Restart Now") {
                Task { await backend.restart() }
            }
            Button("Later", role: .cancel) {}
        } message: {
            Text("Changes to API Port or Qdrant settings take effect after restarting the Python backend.")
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

    private var generalTab: some View {
        Form {
            Section("Workspace") {
                LabeledContent("Folder") {
                    HStack {
                        Text(backend.workspacePath)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("Change…") { chooseWorkspace() }
                    }
                }
                if let s = bindingSettings {
                    TextField("API Port", value: s.apiPort, format: .number)
                    TextField("App Bundle Path (MCP Auto-Wake)", text: s.appBundlePath)
                }
            }

            Section("Startup") {
                Toggle("Launch RAG Studio at Login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        toggleLaunchAtLogin(enabled)
                    }
            }

            if let saveMessage {
                Text(saveMessage)
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            HStack {
                Spacer()
                Button("Save Settings") {
                    Task { await saveSettings() }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var ollamaTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Ollama Service")
                    .font(.headline)
                if let ollamaInfo {
                    Text(ollamaInfo.reachable ? "Connected" : "Unreachable")
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background((ollamaInfo.reachable ? Color.green : Color.red).opacity(0.16), in: Capsule())
                        .foregroundStyle(ollamaInfo.reachable ? .green : .red)
                }
                Spacer()
                Button("Refresh") { Task { await loadOllama() } }
            }

            if let s = bindingSettings {
                Form {
                    TextField("Ollama Host", text: s.ollamaHost)
                    modelRow(label: "Embed Model", text: s.embedModel, configuredKey: "embed_model")
                    modelRow(label: "Page Embed Model", text: s.pageEmbedModel, configuredKey: "page_embed_model")
                    modelRow(label: "VL Caption Model", text: s.vlModel, configuredKey: "vl_model")
                    Toggle("Enable Visual Page Retrieval", isOn: s.enableVisual)
                    LabeledContent("Docling Pipeline") {
                        Text("\(settings?.doclingPipeline ?? "standard") (Granite Docling V2 planned)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let s = settings, let orig = originalSettings,
               s.embedModel != orig.embedModel || s.pageEmbedModel != orig.pageEmbedModel {
                Text("Changing embed models requires rebuilding the corresponding index in Maintenance.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if let models = ollamaInfo?.models, !models.isEmpty {
                Text("Installed in Ollama: \(models.map(\.name).joined(separator: ", "))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            HStack {
                if let saveMessage {
                    Text(saveMessage).font(.caption).foregroundStyle(.green)
                }
                Spacer()
                Button("Save Settings") {
                    Task { await saveSettings() }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func modelRow(label: String, text: Binding<String>, configuredKey: String) -> some View {
        HStack {
            TextField(label, text: text)
            if let info = ollamaInfo?.configured[configuredKey], !info.installed {
                Button("Pull") {
                    Task { await pullModel(text.wrappedValue) }
                }
                .controlSize(.small)
            } else if ollamaInfo?.configured[configuredKey]?.installed == true {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
        }
    }

    private var maintenanceTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let h = backend.health {
                GroupBox("Local Vector Index (Qdrant \(h.qdrantMode))") {
                    Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 6) {
                        GridRow {
                            Text("Approved Documents:").foregroundStyle(.secondary)
                            Text("\(h.approvedDocsCount)").monospacedDigit()
                        }
                        GridRow {
                            Text("Text Chunks Indexed:").foregroundStyle(.secondary)
                            Text(h.textPointsCount.map(String.init) ?? "—").monospacedDigit()
                        }
                        GridRow {
                            Text("Page Images Indexed:").foregroundStyle(.secondary)
                            Text(h.pagePointsCount.map(String.init) ?? "—").monospacedDigit()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                }
            }

            HStack(spacing: 12) {
                Button("Rebuild Text Index") {
                    confirmRebuildText = true
                }
                .buttonStyle(.borderedProminent)

                Button("Rebuild Page Index") {
                    confirmRebuildPages = true
                }
                .buttonStyle(.bordered)
            }

            Text("Rebuilding deletes the collection in qdrant_local/ and re-indexes all approved files from my_shared_docs/ or pages/. Progress appears in Jobs.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()
        }
        .confirmationDialog("Rebuild Entire Text Index?", isPresented: $confirmRebuildText, titleVisibility: .visible) {
            Button("Rebuild Text Index", role: .destructive) {
                Task { _ = try? await backend.api.createJob(type: "rebuild_text") }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This recreates kilo-projects-info and re-embeds all approved documents.")
        }
        .confirmationDialog("Rebuild Entire Page Index?", isPresented: $confirmRebuildPages, titleVisibility: .visible) {
            Button("Rebuild Page Index", role: .destructive) {
                Task { _ = try? await backend.api.createJob(type: "rebuild_pages") }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This recreates kilo-projects-pages and re-renders/embeds all approved PDFs.")
        }
    }

    private var mcpTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Kilo Code MCP Integration")
                    .font(.headline)
                Spacer()
                Text(backend.state == .running ? "Ready (Background Active)" : "Backend Not Running")
                    .font(.caption.bold())
                    .foregroundStyle(backend.state == .running ? .green : .orange)
            }

            if let mcpConfig {
                ScrollView {
                    Text(mcpConfig.snippet)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(height: 170)
                .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

                HStack {
                    Button("Copy kilo.json Config") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(mcpConfig.snippet, forType: .string)
                        saveMessage = "Copied MCP config"
                    }
                    .buttonStyle(.borderedProminent)

                    Button("Test MCP Query") {
                        Task { await runTestQuery() }
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let testQueryOutput {
                Text(testQueryOutput)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
    }

    private var bindingSettings: Binding<AppSettings>? {
        guard let current = settings else { return nil }
        return Binding(
            get: { settings ?? current },
            set: { settings = $0 }
        )
    }

    private func loadAll() async {
        do {
            let loaded = try await backend.api.getSettings()
            settings = loaded
            originalSettings = loaded
        } catch {
            errorMessage = error.localizedDescription
        }
        await loadOllama()
        mcpConfig = try? await backend.api.getMCPConfig()
    }

    private func loadOllama() async {
        ollamaInfo = try? await backend.api.getOllamaModels()
    }

    private func saveSettings() async {
        guard let settings else { return }
        do {
            let res = try await backend.api.putSettings(settings)
            self.settings = res.settings
            self.originalSettings = res.settings
            saveMessage = "Settings saved"
            await loadOllama()
            if res.requiresRestart {
                showRestartPrompt = true
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func pullModel(_ model: String) async {
        do {
            _ = try await backend.api.pullOllamaModel(model)
            saveMessage = "Pulling \(model) (see Jobs)"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func runTestQuery() async {
        do {
            let res = try await backend.api.search(query: "specification", projectId: nil, targetParents: 1, ref: nil, includePages: false)
            testQueryOutput = "OK — returned \(res.results.count) hit(s)."
        } catch {
            testQueryOutput = "Failed: \(error.localizedDescription)"
        }
    }

    private func chooseWorkspace() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            if BackendManager.isValidWorkspace(url.path) {
                backend.setWorkspace(url.path)
                Task { await backend.restart() }
            } else {
                errorMessage = "Selected folder does not contain .venv/bin/python and api/app.py."
            }
        }
    }

    private func toggleLaunchAtLogin(_ enabled: Bool) {
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            errorMessage = "Launch at Login requires running from the packaged RAGStudio.app bundle."
            launchAtLogin = false
            return
        }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            errorMessage = error.localizedDescription
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }
}
