import SwiftUI
import WebKit

struct MarkdownPreviewView: NSViewRepresentable {
    let markdown: String

    func makeNSView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.setValue(false, forKey: "drawsBackground")
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let html = Self.wrapHTML(body: Self.renderMarkdownToHTML(markdown))
        webView.loadHTMLString(html, baseURL: nil)
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func formatInline(_ line: String) -> String {
        var s = escapeHTML(line)
        // Inline code
        s = s.replacingOccurrences(of: "`([^`]+)`", with: "<code>$1</code>", options: .regularExpression)
        // Bold
        s = s.replacingOccurrences(of: "\\*\\*([^*]+)\\*\\*", with: "<strong>$1</strong>", options: .regularExpression)
        return s
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") && trimmed.contains("-") else { return false }
        let stripped = trimmed.replacingOccurrences(of: "|", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "")
        return stripped.isEmpty
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    static func renderMarkdownToHTML(_ md: String) -> String {
        let lines = md.components(separatedBy: .newlines)
        var out: [String] = []
        var i = 0
        var inCode = false
        var inList = false

        func closeList() {
            if inList {
                out.append("</ul>")
                inList = false
            }
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                closeList()
                if inCode {
                    out.append("</code></pre>")
                    inCode = false
                } else {
                    out.append("<pre><code>")
                    inCode = true
                }
                i += 1
                continue
            }

            if inCode {
                out.append(escapeHTML(line))
                i += 1
                continue
            }

            // GFM Pipe Table
            if trimmed.contains("|"), i + 1 < lines.count, isTableSeparator(lines[i + 1]) {
                closeList()
                let headers = splitTableRow(line)
                out.append("<table><thead><tr>")
                for h in headers { out.append("<th>\(formatInline(h))</th>") }
                out.append("</tr></thead><tbody>")
                i += 2
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).contains("|") {
                    let cells = splitTableRow(lines[i])
                    out.append("<tr>")
                    for c in cells { out.append("<td>\(formatInline(c))</td>") }
                    out.append("</tr>")
                    i += 1
                }
                out.append("</tbody></table>")
                continue
            }

            if trimmed.isEmpty {
                closeList()
                i += 1
                continue
            }

            if trimmed.hasPrefix("#") {
                closeList()
                let level = min(6, trimmed.prefix { $0 == "#" }.count)
                let content = trimmed.dropFirst(level).trimmingCharacters(in: .whitespaces)
                out.append("<h\(level)>\(formatInline(content))</h\(level)>")
                i += 1
                continue
            }

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                if !inList {
                    out.append("<ul>")
                    inList = true
                }
                let item = String(trimmed.dropFirst(2))
                out.append("<li>\(formatInline(item))</li>")
                i += 1
                continue
            }

            if trimmed == "---" || trimmed == "***" {
                closeList()
                out.append("<hr />")
                i += 1
                continue
            }

            closeList()
            out.append("<p>\(formatInline(trimmed))</p>")
            i += 1
        }
        closeList()
        if inCode { out.append("</code></pre>") }
        return out.joined(separator: "\n")
    }

    private static func wrapHTML(body: String) -> String {
        """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8" />
        <style>
          :root { color-scheme: light dark; }
          body {
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
            font-size: 13.5px;
            line-height: 1.55;
            margin: 18px 22px;
            color: #1d1d1f;
          }
          h1, h2, h3, h4 { margin-top: 1.1em; margin-bottom: 0.45em; line-height: 1.25; }
          h3 { border-bottom: 1px solid rgba(128,128,128,0.22); padding-bottom: 3px; }
          pre {
            background: rgba(128,128,128,0.12);
            padding: 10px 12px;
            border-radius: 6px;
            overflow-x: auto;
          }
          code {
            font-family: "SF Mono", ui-monospace, Menlo, monospace;
            font-size: 12px;
            background: rgba(128,128,128,0.12);
            padding: 1px 4px;
            border-radius: 4px;
          }
          pre code { background: none; padding: 0; }
          table { border-collapse: collapse; width: 100%; margin: 12px 0; font-size: 12.5px; }
          th, td { border: 1px solid rgba(128,128,128,0.3); padding: 6px 8px; text-align: left; vertical-align: top; }
          th { background: rgba(128,128,128,0.14); font-weight: 600; }
          ul { padding-left: 20px; }
          hr { border: none; border-top: 1px solid rgba(128,128,128,0.25); margin: 16px 0; }
          @media (prefers-color-scheme: dark) {
            body { color: #f5f5f7; }
          }
        </style>
        </head>
        <body>\(body)</body>
        </html>
        """
    }
}
