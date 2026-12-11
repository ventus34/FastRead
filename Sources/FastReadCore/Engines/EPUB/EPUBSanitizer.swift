import Foundation

public enum EPUBSanitizer {
    /// WebKit Content Rule List blocking every request by default while allowing only `fastread://` internal assets.
    public static let offlineContentRuleListJSON: String = """
    [
      {
        "trigger": { "url-filter": ".*" },
        "action": { "type": "block" }
      },
      {
        "trigger": { "url-filter": "^fastread://" },
        "action": { "type": "ignore-previous-rules" }
      }
    ]
    """

    public static func resolvePath(_ relativeRef: String, relativeTo baseArchivePath: String) -> String? {
        let strippedFragment = relativeRef.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? relativeRef
        let strippedQuery = strippedFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? strippedFragment
        let decoded = strippedQuery.removingPercentEncoding ?? strippedQuery
        let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Block any external scheme or protocol-relative URL
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("//") || lower.hasPrefix("data:") || lower.hasPrefix("javascript:") || lower.hasPrefix("file:") {
            return nil
        }

        if trimmed.hasPrefix("/") {
            return ZIPArchive.normalizeLookupPath(String(trimmed.dropFirst()))
        }

        let baseDir = (baseArchivePath as NSString).deletingLastPathComponent
        let combined = baseDir.isEmpty ? trimmed : "\(baseDir)/\(trimmed)"
        var stack: [String] = []
        for part in combined.split(separator: "/", omittingEmptySubsequences: true) {
            let s = String(part)
            if s == "." { continue }
            if s == ".." {
                if stack.isEmpty {
                    // Attempted traversal above archive root
                    return nil
                }
                stack.removeLast()
            } else {
                stack.append(s)
            }
        }
        return stack.joined(separator: "/")
    }

    /// Strips `<script>` elements, inline `on*` event handler attributes, and `javascript:` URLs from XHTML/HTML.
    public static func sanitizeHTML(_ html: String) -> String {
        var output = html
        // Remove <script ...>...</script> (case-insensitive, dot matches newline)
        output = output.replacingOccurrences(
            of: "(?is)<script\\b[^>]*>.*?</script\\s*>",
            with: "",
            options: .regularExpression
        )
        // Remove self-closing <script .../>
        output = output.replacingOccurrences(
            of: "(?is)<script\\b[^>]*/>",
            with: "",
            options: .regularExpression
        )
        // Neutralize inline event handlers (onload=, onclick=, onerror=, etc.)
        output = output.replacingOccurrences(
            of: "(?is)(\\s)on[a-z0-9_-]+\\s*=\\s*(\"[^\"]*\"|'[^']*'|[^\\s>]+)",
            with: "$1data-blocked-event=\"1\"",
            options: .regularExpression
        )
        // Neutralize javascript: URLs
        output = output.replacingOccurrences(
            of: "(?is)(href|src|xlink:href)\\s*=\\s*([\"'])\\s*javascript:[^\"']*\\2",
            with: "$1=$2#$2",
            options: .regularExpression
        )
        return output
    }

    public static func mimeType(forPath path: String, manifestType: String? = nil) -> String {
        if let manifestType, !manifestType.isEmpty {
            return manifestType
        }
        switch (path as NSString).pathExtension.lowercased() {
        case "xhtml": return "application/xhtml+xml"
        case "html", "htm": return "text/html"
        case "css": return "text/css"
        case "svg": return "image/svg+xml"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "avif": return "image/avif"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "otf": return "font/otf"
        case "ttf": return "font/ttf"
        case "ncx": return "application/x-dtbncx+xml"
        case "xml", "opf": return "application/xml"
        default: return "application/octet-stream"
        }
    }

    /// Extracts visible plain text from XHTML/HTML for search indexing.
    public static func extractPlainText(fromHTML html: String) -> String {
        var text = html
        text = text.replacingOccurrences(of: "(?is)<(script|style|head)\\b[^>]*>.*?</\\1\\s*>", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        text = decodeBasicEntities(text)
        text = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func decodeBasicEntities(_ input: String) -> String {
        input
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
    }
}
