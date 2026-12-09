import AppKit
import RAGStudioCore
import SwiftUI

struct WorkspaceSetupView: View {
    @Environment(BackendManager.self) private var backend
    @State private var errorText: String?

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "folder.badge.gearshape")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("Select Your RAG Workspace Folder")
                .font(.title2.bold())
            Text("Choose the repository folder containing `.venv/bin/python` and `api/app.py`.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)

            if !backend.workspacePath.isEmpty {
                Text("Current: \(backend.workspacePath)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Button("Choose Workspace Folder…") {
                chooseFolder()
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Workspace"
        if panel.runModal() == .OK, let url = panel.url {
            if BackendManager.isValidWorkspace(url.path) {
                errorText = nil
                backend.setWorkspace(url.path)
                Task { await backend.start() }
            } else {
                errorText = "Selected folder does not contain an executable .venv/bin/python and api/app.py."
            }
        }
    }
}
