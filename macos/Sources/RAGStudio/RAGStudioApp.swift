import AppKit
import RAGStudioCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    weak var backend: BackendManager?
    private var suppressInitialWindow = CommandLine.arguments.contains("--background")

    func applicationDidFinishLaunching(_ notification: Notification) {
        if suppressInitialWindow {
            DispatchQueue.main.async { [weak self] in
                guard self != nil else { return }
                for window in NSApp.windows where window.identifier?.rawValue == "main" || window.title == "RAG Studio" {
                    window.orderOut(nil)
                }
            }
        }
    }

    func consumeBackgroundSuppression() -> Bool {
        let value = suppressInitialWindow
        suppressInitialWindow = false
        return value
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        suppressInitialWindow = false
        if !flag {
            for window in NSApp.windows where window.canBecomeMain {
                window.makeKeyAndOrderFront(nil)
                break
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let backend, backend.hasActiveJobs {
            let alert = NSAlert()
            alert.messageText = "Background Jobs Are Still Running"
            alert.informativeText = "Quitting RAG Studio will stop active conversion, ingestion, or indexing jobs. Do you want to quit anyway?"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() != .alertFirstButtonReturn {
                return .terminateCancel
            }
        }
        backend?.stop()
        return .terminateNow
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }
}

struct WindowBehaviorHook: NSViewRepresentable {
    let delegate: AppDelegate

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            guard let window = view?.window else { return }
            window.delegate = delegate
            if delegate.consumeBackgroundSuppression() {
                window.orderOut(nil)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

@main
struct RAGStudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var backend = BackendManager()

    var body: some Scene {
        Window("RAG Studio", id: "main") {
            ContentView()
                .environment(backend)
                .background(WindowBehaviorHook(delegate: appDelegate))
                .frame(minWidth: 960, minHeight: 640)
                .task {
                    appDelegate.backend = backend
                    await backend.start()
                }
        }
        .defaultSize(width: 1180, height: 760)

        MenuBarExtra {
            MenuBarPopoverView()
                .environment(backend)
        } label: {
            Label {
                Text("RAG Studio")
            } icon: {
                Image(systemName: menuBarIcon)
            }
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsPlaceholderView()
                .environment(backend)
        }
    }

    private var menuBarIcon: String {
        switch backend.state {
        case .running:
            return backend.hasActiveJobs ? "arrow.triangle.2.circlepath.circle.fill" : "books.vertical.fill"
        case .starting:
            return "hourglass.circle"
        case .error, .needsWorkspace, .stopped:
            return "exclamationmark.triangle"
        }
    }
}

private struct SettingsPlaceholderView: View {
    @Environment(BackendManager.self) private var backend

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Settings")
                .font(.title2.bold())
            Text("Workspace: \(backend.workspacePath)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 480, height: 240)
    }
}
