import CryptoKit
import Foundation

public enum DocumentFormat: String, Codable, Sendable, CaseIterable {
    case cbz
    case cbr
    case cb7
    case imageFolder
    case pdf
    case epubFixed
    case epubReflowable

    public var displayName: String {
        switch self {
        case .cbz: return "CBZ"
        case .cbr: return "CBR"
        case .cb7: return "CB7"
        case .imageFolder: return "Image Folder"
        case .pdf: return "PDF"
        case .epubFixed: return "EPUB (Fixed)"
        case .epubReflowable: return "EPUB"
        }
    }

    public var isEPUB: Bool {
        self == .epubFixed || self == .epubReflowable
    }

    public var isPageBased: Bool {
        self != .epubReflowable
    }
}

public struct DocumentMetadata: Codable, Sendable, Equatable {
    public var title: String
    public var author: String?
    public var language: String?
    public var series: String?
    public var volume: String?
    public var summary: String?
    public var format: DocumentFormat
    public var pageCount: Int?
    public var defaultDirection: ReadingDirection
    public var defaultLayout: ReadingLayout

    public init(
        title: String,
        author: String? = nil,
        language: String? = nil,
        series: String? = nil,
        volume: String? = nil,
        summary: String? = nil,
        format: DocumentFormat,
        pageCount: Int? = nil,
        defaultDirection: ReadingDirection = .leftToRight,
        defaultLayout: ReadingLayout = .singlePage
    ) {
        self.title = title
        self.author = author
        self.language = language
        self.series = series
        self.volume = volume
        self.summary = summary
        self.format = format
        self.pageCount = pageCount
        self.defaultDirection = defaultDirection
        self.defaultLayout = defaultLayout
    }
}

public struct DocumentIdentity: Codable, Sendable, Equatable {
    public let canonicalPath: String
    public let fileSize: UInt64
    public let modificationTimestamp: TimeInterval
    public let contentFingerprint: String
    public let legacyContentFingerprint: String?
    public let securityScopedBookmark: Data?

    public init(
        canonicalPath: String,
        fileSize: UInt64,
        modificationTimestamp: TimeInterval,
        contentFingerprint: String,
        legacyContentFingerprint: String? = nil,
        securityScopedBookmark: Data? = nil
    ) {
        self.canonicalPath = canonicalPath
        self.fileSize = fileSize
        self.modificationTimestamp = modificationTimestamp
        self.contentFingerprint = contentFingerprint
        self.legacyContentFingerprint = legacyContentFingerprint
        self.securityScopedBookmark = securityScopedBookmark
    }

    public var stateKey: String {
        canonicalPath
    }

    public var contentKey: String {
        "\(fileSize):\(contentFingerprint)"
    }

    public func matchesContent(of other: DocumentIdentity) -> Bool {
        fileSize == other.fileSize && contentFingerprint == other.contentFingerprint
    }

    public static func compute(
        for url: URL,
        includeBookmark: Bool = false,
        preScannedFolderImages: [FolderAssetProvider.ScannedImage]? = nil
    ) throws -> DocumentIdentity {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
            throw DocumentError.fileNotFound(resolved.path)
        }

        let attrs = try fm.attributesOfItem(atPath: resolved.path)
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0

        let fileSize: UInt64
        let fingerprint: String
        var legacyFingerprint: String?

        if isDir.boolValue {
            let scanned = try preScannedFolderImages ?? FolderAssetProvider.scanImages(in: resolved)
            var hasher = SHA256()
            var totalBytes: UInt64 = 0
            for item in scanned {
                hasher.update(data: Data(item.entry.relativePath.utf8))
                hasher.update(data: Data([0]))
                let sz = item.entry.byteSize
                totalBytes &+= sz
                var leSize = sz.littleEndian
                withUnsafeBytes(of: &leSize) { hasher.update(bufferPointer: $0) }
                var leMtime = item.modificationTimestamp.bitPattern.littleEndian
                withUnsafeBytes(of: &leMtime) { hasher.update(bufferPointer: $0) }
            }
            fileSize = totalBytes
            fingerprint = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        } else {
            let sz = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            fileSize = sz
            fingerprint = try fastFileFingerprint(url: resolved, size: sz)
            if sz > 2 * 65_536 {
                legacyFingerprint = try fastFileFingerprint(url: resolved, size: sz, legacy: true)
            }
        }

        var bookmarkData: Data?
        if includeBookmark {
            let candidates = (resolved.path == url.path) ? [url] : [url, resolved]
            for candidate in candidates {
                if let scoped = try? candidate.bookmarkData(
                    options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                ) {
                    bookmarkData = scoped
                    break
                }
            }
            if bookmarkData == nil {
                for candidate in candidates {
                    if let plain = try? candidate.bookmarkData(
                        options: [],
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil
                    ) {
                        bookmarkData = plain
                        break
                    }
                }
            }
        }

        return DocumentIdentity(
            canonicalPath: resolved.path,
            fileSize: fileSize,
            modificationTimestamp: mtime,
            contentFingerprint: fingerprint,
            legacyContentFingerprint: legacyFingerprint,
            securityScopedBookmark: bookmarkData
        )
    }

    private static func fastFileFingerprint(url: URL, size: UInt64, legacy: Bool = false) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var hasher = SHA256()
        var leSize = size.littleEndian
        withUnsafeBytes(of: &leSize) { hasher.update(bufferPointer: $0) }

        let sampleSize = 65_536
        if size <= UInt64(sampleSize * (legacy ? 2 : 5)) {
            if let all = try handle.readToEnd() {
                hasher.update(data: all)
            }
        } else {
            let maxOffset = size - UInt64(sampleSize)
            let offsets: [UInt64] = legacy ? [0, maxOffset] : [
                0,
                maxOffset / 4,
                maxOffset / 2,
                (maxOffset / 4) * 3,
                maxOffset
            ]
            for offset in offsets {
                try handle.seek(toOffset: offset)
                if let chunk = try handle.read(upToCount: sampleSize) {
                    hasher.update(data: chunk)
                }
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public enum DocumentError: LocalizedError, Sendable, Equatable {
    case fileNotFound(String)
    case unsupportedFormat(String)
    case drmProtected(String)
    case passwordRequired(String)
    case corruptedArchive(String)
    case corruptedDocument(String)
    case missingResource(String)
    case invalidImage(String)
    case pathTraversalDetected(String)
    case symlinkRejected(String)
    case resourceLimitExceeded(String)
    case exportDestinationConflictsWithSource(String)
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "File or folder not found: \(path)"
        case .unsupportedFormat(let ext):
            return "Unsupported document format: \(ext)"
        case .drmProtected(let detail):
            return "This document is protected by DRM or encryption and cannot be opened (\(detail))."
        case .passwordRequired(let name):
            return "This PDF is password-protected: \(name)"
        case .corruptedArchive(let detail):
            return "The archive appears corrupted or invalid: \(detail)"
        case .corruptedDocument(let detail):
            return "Unable to read document: \(detail)"
        case .missingResource(let name):
            return "Missing internal resource: \(name)"
        case .invalidImage(let name):
            return "Invalid or unsupported image data: \(name)"
        case .pathTraversalDetected(let path):
            return "Blocked unsafe path outside document root: \(path)"
        case .symlinkRejected(let path):
            return "Blocked unsafe symbolic link: \(path)"
        case .resourceLimitExceeded(let detail):
            return "Document exceeded safety resource limits: \(detail)"
        case .exportDestinationConflictsWithSource(let path):
            return "Export destination cannot overwrite source file or folder: \(path)"
        case .exportFailed(let detail):
            return "Export failed: \(detail)"
        }
    }
}

public struct TOCItem: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let title: String
    public let locator: ReadingLocator
    public let children: [TOCItem]

    public init(id: String = UUID().uuidString, title: String, locator: ReadingLocator, children: [TOCItem] = []) {
        self.id = id
        self.title = title
        self.locator = locator
        self.children = children
    }
}

public struct BookBookmark: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var title: String
    public var note: String?
    public let locator: ReadingLocator
    public let createdAt: Date

    public init(id: UUID = UUID(), title: String, note: String? = nil, locator: ReadingLocator, createdAt: Date = Date()) {
        self.id = id
        self.title = title
        self.note = note
        self.locator = locator
        self.createdAt = createdAt
    }
}

public struct SearchResult: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let title: String
    public let snippet: String
    public let locator: ReadingLocator
    public let epubMatch: EPUBSearchMatch?
    /// Bounds of individual matching lines in the rendered page, normalized from its top left.
    public let pdfHighlightRects: [CGRect]

    public init(
        id: UUID = UUID(),
        title: String,
        snippet: String,
        locator: ReadingLocator,
        epubMatch: EPUBSearchMatch? = nil,
        pdfHighlightRects: [CGRect] = []
    ) {
        self.id = id
        self.title = title
        self.snippet = snippet
        self.locator = locator
        self.epubMatch = epubMatch
        self.pdfHighlightRects = pdfHighlightRects
    }
}

public struct IllustrationItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let archivePath: String
    public let filename: String
    public let fileExtension: String
    public let chapterIndex: Int
    public let chapterTitle: String
    public let occurrenceIndex: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let byteSize: UInt64
    public let sha256: String
    public let locator: ReadingLocator
    public let pdfObjectRef: String?

    public var pageIndex: Int { chapterIndex }

    public init(
        id: String,
        archivePath: String,
        filename: String,
        fileExtension: String,
        chapterIndex: Int,
        chapterTitle: String,
        occurrenceIndex: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        byteSize: UInt64,
        sha256: String,
        locator: ReadingLocator,
        pdfObjectRef: String? = nil
    ) {
        self.id = id
        self.archivePath = archivePath
        self.filename = filename
        self.fileExtension = fileExtension
        self.chapterIndex = chapterIndex
        self.chapterTitle = chapterTitle
        self.occurrenceIndex = occurrenceIndex
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.byteSize = byteSize
        self.sha256 = sha256
        self.locator = locator
        self.pdfObjectRef = pdfObjectRef
    }

    public var isSmallOrnament: Bool {
        if pixelWidth > 0 && pixelHeight > 0 {
            return (pixelWidth < 200 && pixelHeight < 200) || (Double(pixelWidth) * Double(pixelHeight) < 40_000)
        }
        return byteSize < 4_096
    }
}

public struct DocumentTechnicalInfo: Sendable, Equatable {
    public let title: String
    public let author: String?
    public let series: String?
    public let volume: String?
    public let language: String?
    public let format: DocumentFormat
    public let canonicalPath: String
    public let fileSizeBytes: UInt64
    public let modificationTimestamp: TimeInterval
    public let pageCount: Int
    public let currentPageLabel: String
    public let currentPageDimensions: String?
    public let currentPageColorSpace: String?
    public let currentPageCodec: String?
    public let currentPageByteSize: UInt64?
    public let isCurrentPageWide: Bool?
    public let epubVersion: String?
    public let epubEmbeddedFonts: [String]

    public init(
        title: String,
        author: String? = nil,
        series: String? = nil,
        volume: String? = nil,
        language: String? = nil,
        format: DocumentFormat,
        canonicalPath: String,
        fileSizeBytes: UInt64,
        modificationTimestamp: TimeInterval,
        pageCount: Int,
        currentPageLabel: String,
        currentPageDimensions: String? = nil,
        currentPageColorSpace: String? = nil,
        currentPageCodec: String? = nil,
        currentPageByteSize: UInt64? = nil,
        isCurrentPageWide: Bool? = nil,
        epubVersion: String? = nil,
        epubEmbeddedFonts: [String] = []
    ) {
        self.title = title
        self.author = author
        self.series = series
        self.volume = volume
        self.language = language
        self.format = format
        self.canonicalPath = canonicalPath
        self.fileSizeBytes = fileSizeBytes
        self.modificationTimestamp = modificationTimestamp
        self.pageCount = pageCount
        self.currentPageLabel = currentPageLabel
        self.currentPageDimensions = currentPageDimensions
        self.currentPageColorSpace = currentPageColorSpace
        self.currentPageCodec = currentPageCodec
        self.currentPageByteSize = currentPageByteSize
        self.isCurrentPageWide = isCurrentPageWide
        self.epubVersion = epubVersion
        self.epubEmbeddedFonts = epubEmbeddedFonts
    }
}
