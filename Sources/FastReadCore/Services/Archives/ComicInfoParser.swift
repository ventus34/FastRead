import Foundation

public struct ComicInfo: Sendable, Equatable {
    public struct PageBookmark: Sendable, Equatable {
        public let pageIndex: Int
        public let title: String
    }

    public let title: String?
    public let series: String?
    public let number: String?
    public let volume: String?
    public let summary: String?
    public let author: String?
    public let language: String?
    public let isMangaRTL: Bool
    public let widePageIndices: Set<Int>
    public let bookmarks: [PageBookmark]

    public static func parse(data: Data) -> ComicInfo? {
        let delegate = ComicInfoXMLDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        guard parser.parse() else { return nil }
        return delegate.build()
    }
}

private final class ComicInfoXMLDelegate: NSObject, XMLParserDelegate {
    private var elementStack: [String] = []
    private var buffer = ""

    private var title: String?
    private var series: String?
    private var number: String?
    private var volume: String?
    private var summary: String?
    private var writers: [String] = []
    private var pencillers: [String] = []
    private var languageISO: String?
    private var mangaValue: String?
    private var widePageIndices: Set<Int> = []
    private var bookmarks: [ComicInfo.PageBookmark] = []

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        elementStack.append(local)
        buffer = ""

        if local == "page", let imageAttr = attributeDict["Image"], let pageIndex = Int(imageAttr), pageIndex >= 0 {
            if let typeAttr = attributeDict["Type"]?.lowercased(), typeAttr == "doublepage" {
                widePageIndices.insert(pageIndex)
            }
            if let doubleFlag = attributeDict["DoublePage"]?.lowercased(), doubleFlag == "true" {
                widePageIndices.insert(pageIndex)
            }
            if let bookmark = attributeDict["Bookmark"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !bookmark.isEmpty {
                bookmarks.append(.init(pageIndex: pageIndex, title: bookmark))
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer.append(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = elementName.components(separatedBy: ":").last?.lowercased() ?? elementName.lowercased()
        let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)

        if !text.isEmpty, elementStack.count == 2 {
            switch local {
            case "title": title = text
            case "series": series = text
            case "number": number = text
            case "volume": volume = text
            case "summary": summary = text
            case "writer":
                for name in text.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !name.isEmpty {
                    if !writers.contains(name) { writers.append(name) }
                }
            case "penciller":
                for name in text.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !name.isEmpty {
                    if !pencillers.contains(name) { pencillers.append(name) }
                }
            case "languageiso": languageISO = text
            case "manga": mangaValue = text
            default: break
            }
        }

        _ = elementStack.popLast()
        buffer = ""
    }

    func build() -> ComicInfo {
        var combinedAuthors = writers
        for p in pencillers where !combinedAuthors.contains(p) {
            combinedAuthors.append(p)
        }
        let author = combinedAuthors.isEmpty ? nil : combinedAuthors.joined(separator: ", ")
        let mangaLower = mangaValue?.lowercased() ?? ""
        let isRTL = mangaLower == "yes" || mangaLower == "yesandrighttoleft"

        return ComicInfo(
            title: title,
            series: series,
            number: number,
            volume: volume,
            summary: summary,
            author: author,
            language: languageISO,
            isMangaRTL: isRTL,
            widePageIndices: widePageIndices,
            bookmarks: bookmarks
        )
    }
}
