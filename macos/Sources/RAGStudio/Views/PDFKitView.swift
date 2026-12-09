import AppKit
import PDFKit
import SwiftUI

struct PDFKitView: View {
    let url: URL
    @State private var currentPage = 1
    @State private var totalPages = 0
    @State private var zoomScale: CGFloat = 1.0
    @State private var pdfDocument: PDFDocument?
    @State private var loadError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(url.lastPathComponent)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer()
                if totalPages > 0 {
                    Text("Page \(currentPage) / \(totalPages)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Button {
                    zoomScale = max(0.5, zoomScale - 0.15)
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .buttonStyle(.borderless)
                Button {
                    zoomScale = min(4.0, zoomScale + 0.15)
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.bar)

            Divider()

            if let loadError {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text(loadError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let pdfDocument {
                PDFKitRepresentable(
                    document: pdfDocument,
                    zoomScale: $zoomScale,
                    currentPage: $currentPage
                )
            } else {
                ProgressView("Loading PDF…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: url) {
            await loadPDF()
        }
    }

    private func loadPDF() async {
        loadError = nil
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                loadError = "Could not load PDF (HTTP \(http.statusCode))"
                return
            }
            if let doc = PDFDocument(data: data) {
                pdfDocument = doc
                totalPages = doc.pageCount
                currentPage = 1
            } else {
                loadError = "Invalid PDF data"
            }
        } catch {
            loadError = error.localizedDescription
        }
    }
}

private struct PDFKitRepresentable: NSViewRepresentable {
    let document: PDFDocument
    @Binding var zoomScale: CGFloat
    @Binding var currentPage: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.document = document
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.pageChanged(_:)),
            name: .PDFViewPageChanged,
            object: view
        )
        return view
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        if nsView.document !== document {
            nsView.document = document
            nsView.autoScales = true
        }
        if abs(nsView.scaleFactor - zoomScale) > 0.05 && !nsView.autoScales {
            nsView.scaleFactor = zoomScale
        } else if abs(zoomScale - 1.0) > 0.01 {
            nsView.autoScales = false
            nsView.scaleFactor = zoomScale
        }
    }

    final class Coordinator: NSObject {
        let parent: PDFKitRepresentable

        init(_ parent: PDFKitRepresentable) {
            self.parent = parent
        }

        @objc func pageChanged(_ note: Notification) {
            guard let pdfView = note.object as? PDFView,
                  let page = pdfView.currentPage,
                  let doc = pdfView.document else { return }
            let idx = doc.index(for: page) + 1
            DispatchQueue.main.async {
                self.parent.currentPage = idx
            }
        }
    }
}
