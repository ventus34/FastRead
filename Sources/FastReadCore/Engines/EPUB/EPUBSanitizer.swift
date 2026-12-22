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
        let trimmed = relativeRef.trimmingCharacters(in: .whitespacesAndNewlines)
        let strippedFragment = trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
        let strippedQuery = strippedFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? strippedFragment
        let decoded = strippedQuery.removingPercentEncoding ?? strippedQuery
        guard !decoded.isEmpty,
              !decoded.contains("\0"),
              !decoded.contains("\\") else { return nil }

        // Block any URI scheme (e.g. http:, https:, mailto:, ftp:, vbscript:, data:, javascript:, file:) or protocol-relative URL.
        if decoded.hasPrefix("//") || hasURIScheme(decoded) {
            return nil
        }

        let combined: String
        if decoded.hasPrefix("/") {
            combined = String(decoded.dropFirst())
        } else {
            let baseDir = (baseArchivePath as NSString).deletingLastPathComponent
            combined = baseDir.isEmpty ? decoded : "\(baseDir)/\(decoded)"
        }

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

    /// Strips `<script>` elements, `<base>` elements, inline `on*` event handler attributes, `srcdoc`,
    /// and dangerous `javascript:`/`vbscript:`/`data:text/html` URLs strictly inside HTML/XHTML markup tags,
    /// while leaving comments (`<!-- ... -->`) and CDATA sections untouched so comments containing `<script>` never truncate prose.
    public static func sanitizeHTML(_ html: String) -> String {
        sanitizeMarkupTags(html)
    }

    private static func sanitizeMarkupTags(_ html: String) -> String {
        var result = String()
        result.reserveCapacity(html.utf8.count)

        var idx = html.startIndex
        let end = html.endIndex

        while idx < end {
            guard let lt = html[idx..<end].firstIndex(of: "<") else {
                result.append(contentsOf: html[idx..<end])
                break
            }
            if lt > idx {
                result.append(contentsOf: html[idx..<lt])
            }

            let rest = html[lt..<end]
            if rest.hasPrefix("<!--") {
                let searchFrom = html.index(lt, offsetBy: 4)
                if let closeRange = html.range(of: "-->", range: searchFrom..<end) {
                    result.append(contentsOf: html[lt..<closeRange.upperBound])
                    idx = closeRange.upperBound
                } else {
                    result.append(contentsOf: rest)
                    break
                }
                continue
            }
            if rest.hasPrefix("<![CDATA[") {
                let searchFrom = html.index(lt, offsetBy: 9)
                if let closeRange = html.range(of: "]]>", range: searchFrom..<end) {
                    result.append(contentsOf: html[lt..<closeRange.upperBound])
                    idx = closeRange.upperBound
                } else {
                    result.append(contentsOf: rest)
                    break
                }
                continue
            }
            if rest.hasPrefix("<?") {
                let searchFrom = html.index(lt, offsetBy: 2)
                if let closeRange = html.range(of: "?>", range: searchFrom..<end) {
                    result.append(contentsOf: html[lt..<closeRange.upperBound])
                    idx = closeRange.upperBound
                } else {
                    result.append(contentsOf: rest)
                    break
                }
                continue
            }
            if rest.hasPrefix("<!") || rest.hasPrefix("</") {
                let searchFrom = html.index(lt, offsetBy: 2)
                if let gt = html[searchFrom..<end].firstIndex(of: ">") {
                    let afterGT = html.index(after: gt)
                    result.append(contentsOf: html[lt..<afterGT])
                    idx = afterGT
                } else {
                    result.append(contentsOf: rest)
                    break
                }
                continue
            }

            let afterLT = html.index(after: lt)
            guard afterLT < end, isTagNameStart(html[afterLT]) else {
                result.append("<")
                idx = afterLT
                continue
            }

            var cursor = afterLT
            while cursor < end && isTagNameChar(html[cursor]) {
                cursor = html.index(after: cursor)
            }
            let tagName = String(html[afterLT..<cursor])
            let tagLower = tagName.lowercased()

            if tagLower == "script" {
                idx = skipScriptElement(in: html, fromAttributesAt: cursor)
                continue
            }

            if tagLower == "base" || tagLower == "iframe" || tagLower == "object" || tagLower == "embed" || tagLower == "applet" {
                if tagLower == "base" || tagLower == "embed" {
                    idx = skipTagEnd(in: html, from: cursor)
                } else {
                    idx = skipRawOrContainerElement(named: tagLower, in: html, fromAttributesAt: cursor)
                }
                continue
            }

            if tagLower == "meta" {
                let tagEnd = skipTagEnd(in: html, from: cursor)
                let metaMarkup = decodeBasicEntities(String(html[lt..<tagEnd])).lowercased()
                if metaMarkup.contains("http-equiv") && metaMarkup.contains("refresh") {
                    idx = tagEnd
                    continue
                }
            }

            result.append("<")
            result.append(tagName)

            while cursor < end {
                let ch = html[cursor]
                if ch == ">" {
                    result.append(">")
                    cursor = html.index(after: cursor)
                    break
                }
                if ch == "/" {
                    let next = html.index(after: cursor)
                    if next < end && html[next] == ">" {
                        result.append("/>")
                        cursor = html.index(after: next)
                        break
                    } else {
                        cursor = next
                        continue
                    }
                }
                if ch.isWhitespace {
                    cursor = html.index(after: cursor)
                    continue
                }

                let attrNameStart = cursor
                while cursor < end {
                    let c = html[cursor]
                    if c.isWhitespace || c == "=" || c == ">" || c == "/" || c == "\"" || c == "'" {
                        break
                    }
                    cursor = html.index(after: cursor)
                }
                if cursor == attrNameStart {
                    cursor = html.index(after: cursor)
                    continue
                }

                let attrName = String(html[attrNameStart..<cursor])
                let attrLower = attrName.lowercased()

                var wsCursor = cursor
                while wsCursor < end && html[wsCursor].isWhitespace {
                    wsCursor = html.index(after: wsCursor)
                }

                if wsCursor < end && html[wsCursor] == "=" {
                    var valCursor = html.index(after: wsCursor)
                    while valCursor < end && html[valCursor].isWhitespace {
                        valCursor = html.index(after: valCursor)
                    }

                    var quoteChar: Character?
                    let rawValue: String
                    if valCursor < end && (html[valCursor] == "\"" || html[valCursor] == "'") {
                        let q = html[valCursor]
                        quoteChar = q
                        let vStart = html.index(after: valCursor)
                        var vEnd = vStart
                        while vEnd < end && html[vEnd] != q {
                            vEnd = html.index(after: vEnd)
                        }
                        rawValue = String(html[vStart..<vEnd])
                        cursor = vEnd < end ? html.index(after: vEnd) : end
                    } else {
                        let vStart = valCursor
                        var vEnd = vStart
                        while vEnd < end {
                            let vc = html[vEnd]
                            if vc.isWhitespace || vc == ">" { break }
                            if vc == "/" {
                                let afterSlash = html.index(after: vEnd)
                                if afterSlash < end && html[afterSlash] == ">" { break }
                            }
                            vEnd = html.index(after: vEnd)
                        }
                        rawValue = String(html[vStart..<vEnd])
                        cursor = vEnd
                    }

                    if shouldStripAttribute(nameLower: attrLower) {
                        continue
                    }
                    if attrLower == "style" && isDangerousCSSValue(rawValue) {
                        continue
                    }
                    if isURLAttribute(nameLower: attrLower) && isDangerousURLValue(rawValue) {
                        let q = quoteChar ?? "\""
                        result.append(" \(attrName)=\(q)#\(q)")
                    } else if (tagLower == "animate" || tagLower == "set") && (attrLower == "to" || attrLower == "from" || attrLower == "values") && containsDangerousURLToken(rawValue) {
                        let q = quoteChar ?? "\""
                        result.append(" \(attrName)=\(q)\(q)")
                    } else if let q = quoteChar {
                        result.append(" \(attrName)=\(q)\(rawValue)\(q)")
                    } else {
                        let escaped = rawValue.replacingOccurrences(of: "\"", with: "&quot;")
                        result.append(" \(attrName)=\"\(escaped)\"")
                    }
                } else {
                    cursor = wsCursor
                    if shouldStripAttribute(nameLower: attrLower) {
                        continue
                    }
                    result.append(" \(attrName)")
                }
            }

            idx = cursor
        }

        return result
    }

    private static func skipTagEnd(in html: String, from start: String.Index) -> String.Index {
        var cursor = start
        let end = html.endIndex
        var activeQuote: Character?
        while cursor < end {
            let ch = html[cursor]
            if let q = activeQuote {
                if ch == q { activeQuote = nil }
            } else {
                if ch == "\"" || ch == "'" {
                    activeQuote = ch
                } else if ch == ">" {
                    return html.index(after: cursor)
                }
            }
            cursor = html.index(after: cursor)
        }
        return end
    }

    private static func skipScriptElement(in html: String, fromAttributesAt start: String.Index) -> String.Index {
        skipRawOrContainerElement(named: "script", in: html, fromAttributesAt: start)
    }

    private static func skipRawOrContainerElement(named tagLower: String, in html: String, fromAttributesAt start: String.Index) -> String.Index {
        var cursor = start
        let end = html.endIndex
        var activeQuote: Character?
        var prevNonWS: Character = " "
        var foundEndOfOpeningTag = false

        while cursor < end {
            let ch = html[cursor]
            if let q = activeQuote {
                if ch == q { activeQuote = nil }
            } else {
                if ch == "\"" || ch == "'" {
                    activeQuote = ch
                } else if ch == ">" {
                    let afterGT = html.index(after: cursor)
                    if prevNonWS == "/" {
                        return afterGT
                    }
                    cursor = afterGT
                    foundEndOfOpeningTag = true
                    break
                }
            }
            if !ch.isWhitespace {
                prevNonWS = ch
            }
            cursor = html.index(after: cursor)
        }

        guard foundEndOfOpeningTag else { return end }

        let escapedTag = NSRegularExpression.escapedPattern(for: tagLower)
        if let closeRange = html.range(
            of: "</\(escapedTag)(?:\\s[^>]*)?>",
            options: [.regularExpression, .caseInsensitive],
            range: cursor..<end
        ) {
            return closeRange.upperBound
        }
        return end
    }

    private static func hasURIScheme(_ value: String) -> Bool {
        var idx = value.startIndex
        guard idx < value.endIndex else { return false }
        let first = value[idx]
        guard let firstScalar = first.unicodeScalars.first, first.unicodeScalars.count == 1,
              (firstScalar.value >= 65 && firstScalar.value <= 90) || (firstScalar.value >= 97 && firstScalar.value <= 122) else {
            return false
        }
        idx = value.index(after: idx)
        while idx < value.endIndex {
            let ch = value[idx]
            if ch == ":" { return true }
            if ch == "/" || ch == "?" || ch == "#" { return false }
            guard let s = ch.unicodeScalars.first, ch.unicodeScalars.count == 1,
                  (s.value >= 65 && s.value <= 90) || (s.value >= 97 && s.value <= 122) ||
                  (s.value >= 48 && s.value <= 57) || s.value == 43 || s.value == 45 || s.value == 46 else {
                return false
            }
            idx = value.index(after: idx)
        }
        return false
    }

    private static func isTagNameStart(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let v = scalar.value
        return (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || v == 95 || v == 58
    }

    private static func isTagNameChar(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let v = scalar.value
        return (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || v == 95 || v == 58 || v == 45 || v == 46
    }

    private static func shouldStripAttribute(nameLower: String) -> Bool {
        nameLower.hasPrefix("on") || nameLower == "srcdoc"
    }

    private static func isURLAttribute(nameLower: String) -> Bool {
        switch nameLower {
        case "href", "src", "xlink:href", "action", "formaction", "data",
             "poster", "background", "srcset", "ping", "dynsrc", "lowsrc":
            return true
        default:
            return false
        }
    }

    private static func normalizeForSchemeCheck(_ rawValue: String) -> String {
        let decoded = decodeBasicEntities(rawValue)
        var cleaned = String()
        cleaned.reserveCapacity(decoded.count)
        for scalar in decoded.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value == 0x7F {
                continue
            }
            cleaned.unicodeScalars.append(scalar)
        }
        return cleaned.lowercased()
    }

    private static func isDangerousURLValue(_ rawValue: String) -> Bool {
        let lower = normalizeForSchemeCheck(rawValue)
        if lower.hasPrefix("javascript:") || lower.hasPrefix("vbscript:") || lower.hasPrefix("data:text/html") {
            return true
        }
        // Check comma-separated srcset candidates.
        if rawValue.contains(",") {
            for candidate in rawValue.split(separator: ",") {
                let firstToken = candidate.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
                let tokenLower = normalizeForSchemeCheck(firstToken)
                if tokenLower.hasPrefix("javascript:") || tokenLower.hasPrefix("vbscript:") || tokenLower.hasPrefix("data:text/html") {
                    return true
                }
            }
        }
        return false
    }

    private static func containsDangerousURLToken(_ rawValue: String) -> Bool {
        for part in rawValue.split(separator: ";") {
            if isDangerousURLValue(String(part)) { return true }
        }
        return false
    }

    private static func isDangerousCSSValue(_ rawValue: String) -> Bool {
        let lower = normalizeForSchemeCheck(rawValue)
        return lower.contains("javascript:") || lower.contains("vbscript:") || lower.contains("data:text/html") || lower.contains("expression(")
    }

    public static func baseMIMEType(_ mime: String) -> String {
        (mime.split(separator: ";", maxSplits: 1).first.map(String.init) ?? mime)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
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

    private static let inlineTagNames: Set<String> = [
        "span", "em", "strong", "i", "b", "u", "s", "sub", "sup", "small", "mark",
        "abbr", "cite", "code", "a", "ruby", "rb", "rt", "rp", "bdi", "bdo", "wbr",
        "font", "ins", "del", "q", "dfn", "var", "kbd", "samp"
    ]

    private static let skippedElementNames: Set<String> = ["script", "style", "head", "template", "title"]

    /// Linear-time removal of HTML comments and `<script>`/`<style>` blocks (no backtracking regexes).
    public static func stripCommentsAndActiveBlocks(fromHTML html: String) -> String {
        var output = String()
        output.reserveCapacity(html.utf8.count)
        var idx = html.startIndex
        let end = html.endIndex

        while idx < end {
            guard let lt = html[idx..<end].firstIndex(of: "<") else {
                output.append(contentsOf: html[idx..<end])
                break
            }
            if lt > idx {
                output.append(contentsOf: html[idx..<lt])
            }
            let rest = html[lt..<end]
            if rest.hasPrefix("<!--") {
                let searchFrom = html.index(lt, offsetBy: 4)
                if let close = html.range(of: "-->", range: searchFrom..<end) {
                    output.append(" ")
                    idx = close.upperBound
                } else {
                    break
                }
                continue
            }
            let afterLT = html.index(after: lt)
            if afterLT < end && isTagNameStart(html[afterLT]) {
                var nameEnd = afterLT
                while nameEnd < end && isTagNameChar(html[nameEnd]) {
                    nameEnd = html.index(after: nameEnd)
                }
                let tagLower = html[afterLT..<nameEnd].lowercased()
                if tagLower == "script" || tagLower == "style" {
                    output.append(" ")
                    idx = skipRawOrContainerElement(named: tagLower, in: html, fromAttributesAt: nameEnd)
                    continue
                }
            }
            output.append("<")
            idx = afterLT
        }
        return output
    }

    /// Extracts visible plain text from XHTML/HTML in linear time (no ReDoS-prone regexes),
    /// keeping inline-wrapped words intact (`<span>T</span>he` -> `The`).
    public static func extractPlainText(fromHTML html: String) -> String {
        var raw = String()
        raw.reserveCapacity(html.utf8.count)
        var idx = html.startIndex
        let end = html.endIndex

        while idx < end {
            guard let lt = html[idx..<end].firstIndex(of: "<") else {
                raw.append(contentsOf: html[idx..<end])
                break
            }
            if lt > idx {
                raw.append(contentsOf: html[idx..<lt])
            }
            let rest = html[lt..<end]
            if rest.hasPrefix("<!--") {
                let searchFrom = html.index(lt, offsetBy: 4)
                if let close = html.range(of: "-->", range: searchFrom..<end) {
                    raw.append(" ")
                    idx = close.upperBound
                } else {
                    break
                }
                continue
            }
            if rest.hasPrefix("<![CDATA[") {
                let searchFrom = html.index(lt, offsetBy: 9)
                if let close = html.range(of: "]]>", range: searchFrom..<end) {
                    raw.append(contentsOf: html[searchFrom..<close.lowerBound])
                    idx = close.upperBound
                } else {
                    raw.append(contentsOf: html[searchFrom..<end])
                    break
                }
                continue
            }
            if rest.hasPrefix("<?") {
                let searchFrom = html.index(lt, offsetBy: 2)
                if let close = html.range(of: "?>", range: searchFrom..<end) {
                    idx = close.upperBound
                } else {
                    break
                }
                continue
            }
            if rest.hasPrefix("<!") {
                let searchFrom = html.index(lt, offsetBy: 2)
                if let gt = html[searchFrom..<end].firstIndex(of: ">") {
                    idx = html.index(after: gt)
                } else {
                    break
                }
                continue
            }

            let isClosing = rest.hasPrefix("</")
            let nameStart = html.index(lt, offsetBy: isClosing ? 2 : 1)
            guard nameStart < end, isTagNameStart(html[nameStart]) else {
                raw.append("<")
                idx = html.index(after: lt)
                continue
            }
            var nameEnd = nameStart
            while nameEnd < end && isTagNameChar(html[nameEnd]) {
                nameEnd = html.index(after: nameEnd)
            }
            let tagLower = html[nameStart..<nameEnd].lowercased()
            if !isClosing && skippedElementNames.contains(tagLower) {
                raw.append(" ")
                idx = skipRawOrContainerElement(named: tagLower, in: html, fromAttributesAt: nameEnd)
                continue
            }

            let afterTag = skipTagEnd(in: html, from: nameEnd)
            if !inlineTagNames.contains(tagLower) {
                raw.append(" ")
            }
            idx = afterTag
        }

        let decoded = decodeBasicEntities(raw)
        var normalized = String()
        normalized.reserveCapacity(decoded.utf8.count)
        var pendingSpace = false
        var wroteAny = false
        for ch in decoded {
            if ch.isWhitespace {
                if wroteAny { pendingSpace = true }
            } else {
                if pendingSpace {
                    normalized.append(" ")
                    pendingSpace = false
                }
                normalized.append(ch)
                wroteAny = true
            }
        }
        return normalized
    }

    public static func decodeBasicEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        var result = String()
        result.reserveCapacity(input.utf8.count)
        var idx = input.startIndex
        let end = input.endIndex

        while idx < end {
            guard input[idx] == "&" else {
                result.append(input[idx])
                idx = input.index(after: idx)
                continue
            }
            let afterAmp = input.index(after: idx)
            let isNumeric = afterAmp < end && input[afterAmp] == "#"
            var semi = afterAmp
            if isNumeric {
                semi = input.index(after: semi)
                let isHex = semi < end && (input[semi] == "x" || input[semi] == "X")
                if isHex {
                    semi = input.index(after: semi)
                }
                while semi < end {
                    guard let s = input[semi].unicodeScalars.first, input[semi].unicodeScalars.count == 1 else { break }
                    let v = s.value
                    let valid = isHex
                        ? ((v >= 48 && v <= 57) || (v >= 65 && v <= 70) || (v >= 97 && v <= 102))
                        : (v >= 48 && v <= 57)
                    if !valid { break }
                    semi = input.index(after: semi)
                }
            } else {
                var steps = 0
                let maxNamedLen = 12
                while semi < end && input[semi] != ";" && input[semi] != "&" && !input[semi].isWhitespace && steps < maxNamedLen {
                    semi = input.index(after: semi)
                    steps += 1
                }
            }
            let hasSemicolon = (semi < end && input[semi] == ";")
            let token = String(input[afterAmp..<semi])
            if let decoded = decodeEntityToken(token), hasSemicolon || isNumeric {
                result.append(decoded)
                idx = hasSemicolon ? input.index(after: semi) : semi
            } else {
                result.append("&")
                idx = afterAmp
            }
        }
        return result
    }

    private static let namedEntities: [String: Character] = [
        "nbsp": " ", "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "colon": ":", "tab": "\t", "newline": "\n",
        "ndash": "–", "mdash": "—", "hellip": "…", "lsquo": "‘", "rsquo": "’",
        "ldquo": "“", "rdquo": "”", "sbquo": "‚", "bdquo": "„", "laquo": "«", "raquo": "»",
        "lsaquo": "‹", "rsaquo": "›", "bull": "•", "middot": "·", "deg": "°",
        "copy": "©", "reg": "®", "trade": "™", "sect": "§", "para": "¶",
        "plusmn": "±", "times": "×", "divide": "÷", "minus": "−",
        "frac12": "½", "frac14": "¼", "frac34": "¾",
        "shy": "\u{00AD}", "ensp": " ", "emsp": " ", "thinsp": " ",
        "zwnj": "\u{200C}", "zwj": "\u{200D}", "prime": "′", "Prime": "″",
        "euro": "€", "pound": "£", "yen": "¥", "cent": "¢",
        "Agrave": "À", "Aacute": "Á", "Acirc": "Â", "Atilde": "Ã", "Auml": "Ä", "Aring": "Å", "AElig": "Æ",
        "Ccedil": "Ç", "Egrave": "È", "Eacute": "É", "Ecirc": "Ê", "Euml": "Ë",
        "Igrave": "Ì", "Iacute": "Í", "Icirc": "Î", "Iuml": "Ï", "Ntilde": "Ñ",
        "Ograve": "Ò", "Oacute": "Ó", "Ocirc": "Ô", "Otilde": "Õ", "Ouml": "Ö", "Oslash": "Ø",
        "Ugrave": "Ù", "Uacute": "Ú", "Ucirc": "Û", "Uuml": "Ü", "Yacute": "Ý",
        "agrave": "à", "aacute": "á", "acirc": "â", "atilde": "ã", "auml": "ä", "aring": "å", "aelig": "æ",
        "ccedil": "ç", "egrave": "è", "eacute": "é", "ecirc": "ê", "euml": "ë",
        "igrave": "ì", "iacute": "í", "icirc": "î", "iuml": "ï", "ntilde": "ñ",
        "ograve": "ò", "oacute": "ó", "ocirc": "ô", "otilde": "õ", "ouml": "ö", "oslash": "ø",
        "ugrave": "ù", "uacute": "ú", "ucirc": "û", "uuml": "ü", "yacute": "ý", "yuml": "ÿ", "szlig": "ß",
        "OElig": "Œ", "oelig": "œ", "Scaron": "Š", "scaron": "š", "Yuml": "Ÿ",
        // Extended HTML5 typography, arrows, Greek letters, and math symbols
        "larr": "←", "uarr": "↑", "rarr": "→", "darr": "↓", "harr": "↔", "crarr": "↵",
        "lArr": "⇐", "rArr": "⇒",
        "Alpha": "Α", "Beta": "Β", "Gamma": "Γ", "Delta": "Δ", "Epsilon": "Ε", "Zeta": "Ζ",
        "Eta": "Η", "Theta": "Θ", "Iota": "Ι", "Kappa": "Κ", "Lambda": "Λ", "Mu": "Μ",
        "Nu": "Ν", "Xi": "Ξ", "Omicron": "Ο", "Pi": "Π", "Rho": "Ρ", "Sigma": "Σ",
        "Tau": "Τ", "Upsilon": "Υ", "Phi": "Φ", "Chi": "Χ", "Psi": "Ψ", "Omega": "Ω",
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ε", "zeta": "ζ",
        "eta": "η", "theta": "θ", "iota": "ι", "kappa": "κ", "lambda": "λ", "mu": "μ",
        "nu": "ν", "xi": "ξ", "omicron": "ο", "pi": "π", "rho": "ρ", "sigmaf": "ς", "sigma": "σ",
        "tau": "τ", "upsilon": "υ", "phi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
        "le": "≤", "ge": "≥", "ne": "≠", "equiv": "≡", "approx": "≈", "infin": "∞",
        "sum": "∑", "prod": "∏", "radic": "√", "int": "∫", "part": "∂", "empty": "∅",
        "nabla": "∇", "isin": "∈", "notin": "∉", "cap": "∩", "cup": "∪",
        "sub": "⊂", "sup": "⊃", "sube": "⊆", "supe": "⊇", "oplus": "⊕", "otimes": "⊗",
        "perp": "⊥", "sdot": "⋅", "micro": "µ", "not": "¬", "ordf": "ª", "ordm": "º",
        "sup1": "¹", "sup2": "²", "sup3": "³", "brvbar": "¦", "macr": "¯", "acute": "´",
        "cedil": "¸", "iexcl": "¡", "iquest": "¿",
        "dagger": "†", "Dagger": "‡", "permil": "‰", "loz": "◊",
        "spades": "♠", "clubs": "♣", "hearts": "♥", "diams": "♦",
        "hairsp": " ", "numsp": " ", "puncsp": " ", "lrm": "\u{200E}", "rlm": "\u{200F}"
    ]

    private static func decodeEntityToken(_ token: String) -> Character? {
        if token.hasPrefix("#x") || token.hasPrefix("#X") {
            let trimmed = token.dropFirst(2).drop(while: { $0 == "0" })
            let hex = trimmed.isEmpty && token.count > 2 ? "0" : String(trimmed)
            if hex.count <= 8, let code = UInt32(hex, radix: 16), let scalar = UnicodeScalar(code) {
                return Character(scalar)
            }
            return nil
        }
        if token.hasPrefix("#") {
            let trimmed = token.dropFirst().drop(while: { $0 == "0" })
            let dec = trimmed.isEmpty && token.count > 1 ? "0" : String(trimmed)
            if dec.count <= 10, let code = UInt32(dec, radix: 10), let scalar = UnicodeScalar(code) {
                return Character(scalar)
            }
            return nil
        }
        return namedEntities[token] ?? namedEntities[token.lowercased()]
    }
}
