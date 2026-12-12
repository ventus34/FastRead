import Foundation

public enum DocumentEngineKind: Sendable {
    case image(ImageDocumentEngine)
    case pdf(PDFDocumentEngine)
    case epub(EPUBDocumentEngine)
}

public struct LoadedDocument: Sendable {
    public let identity: DocumentIdentity
    public let metadata: DocumentMetadata
    public let capabilities: ReaderCapabilities
    public let engine: DocumentEngineKind
    public let toc: [TOCItem]
    public let widePageIndices: Set<Int>
    public let illustrationsCount: Int
}

public struct FolderBook: Identifiable, Sendable {
    public let url: URL
    public let relativePath: String

    public var id: URL { url }
    public var title: String { url.deletingPathExtension().lastPathComponent }
    public var formatLabel: String { url.pathExtension.uppercased() }
}

public enum DocumentLoader {
    private enum FileKind: String {
        case cbz, zip, pdf, epub
    }

    public static func books(inFolderAt url: URL) async throws -> [FolderBook] {
        try await folderContents(at: url).books
    }

    public static func folderContents(at url: URL) async throws -> (books: [FolderBook], hasImages: Bool) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let root = url.standardizedFileURL.resolvingSymlinksInPath()
        guard (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return ([], false) }

        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let files = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { throw DocumentError.fileNotFound(root.path) }

        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        var books: [FolderBook] = []
        var hasImages = false
        while let file = files.nextObject() as? URL {
            try Task.checkCancellation()
            let isBook = FileKind(rawValue: file.pathExtension.lowercased()) != nil
            let isImage = !hasImages && SupportedImageFormats.isImagePath(file.path)
            guard isBook || isImage, let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            let resolved = file.standardizedFileURL.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(rootPrefix) else { continue }
            let relativePath = String(resolved.path.dropFirst(rootPrefix.count))
            if isBook {
                books.append(FolderBook(url: resolved, relativePath: relativePath))
            } else if !SupportedImageFormats.shouldIgnoreEntryPath(relativePath) {
                hasImages = true
            }
        }
        books.sort { NaturalSort.compare($0.relativePath, $1.relativePath) == .orderedAscending }
        return (books, hasImages)
    }

    public static func open(url: URL, includeBookmark: Bool = false) async throws -> LoadedDocument {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
            throw DocumentError.fileNotFound(resolved.path)
        }

        if isDir.boolValue {
            let scanned = try FolderAssetProvider.scanImages(in: resolved)
            let identity = try DocumentIdentity.compute(
                for: url,
                includeBookmark: includeBookmark,
                preScannedFolderImages: scanned
            )
            let engine = try ImageDocumentEngine(url: resolved, preScannedFolderImages: scanned)
            let wide = await engine.detectWidePages()
            return LoadedDocument(
                identity: identity,
                metadata: engine.metadata,
                capabilities: .imageDocument,
                engine: .image(engine),
                toc: [],
                widePageIndices: wide,
                illustrationsCount: 0
            )
        }

        let identity = try DocumentIdentity.compute(for: url, includeBookmark: includeBookmark)

        let ext = resolved.pathExtension.lowercased()
        switch FileKind(rawValue: ext) {
        case .cbz, .zip:
            let engine = try ImageDocumentEngine(url: resolved)
            let wide = await engine.detectWidePages()
            return LoadedDocument(
                identity: identity,
                metadata: engine.metadata,
                capabilities: .imageDocument,
                engine: .image(engine),
                toc: [],
                widePageIndices: wide,
                illustrationsCount: 0
            )

        case .pdf:
            let engine = try PDFDocumentEngine(url: resolved)
            let wide = await engine.detectWidePages()
            let caps = ReaderCapabilities.pdfDocument(hasTOC: !engine.toc.isEmpty)
            return LoadedDocument(
                identity: identity,
                metadata: engine.metadata,
                capabilities: caps,
                engine: .pdf(engine),
                toc: engine.toc,
                widePageIndices: wide,
                illustrationsCount: 0
            )

        case .epub:
            let engine = try EPUBDocumentEngine(url: resolved)
            let illustrationsCount = await engine.illustrationReferenceCount()
            let hasIllustrations = illustrationsCount > 0
            if engine.isFixedLayout {
                let wide = await engine.detectWideFixedPages()
                let hasAnyDirectImage = engine.package.spine.contains { $0.directImageAssetPath != nil }
                let caps = ReaderCapabilities.epubFixed(
                    hasTOC: !engine.toc.isEmpty,
                    hasIllustrations: hasIllustrations,
                    allPagesArePureImages: engine.allFixedPagesArePureImages,
                    hasAnyDirectImagePage: hasAnyDirectImage
                )
                return LoadedDocument(
                    identity: identity,
                    metadata: engine.metadata,
                    capabilities: caps,
                    engine: .epub(engine),
                    toc: engine.toc,
                    widePageIndices: wide,
                    illustrationsCount: illustrationsCount
                )
            } else {
                let caps = ReaderCapabilities.epubReflowable(
                    hasTOC: !engine.toc.isEmpty,
                    hasIllustrations: hasIllustrations
                )
                return LoadedDocument(
                    identity: identity,
                    metadata: engine.metadata,
                    capabilities: caps,
                    engine: .epub(engine),
                    toc: engine.toc,
                    widePageIndices: [],
                    illustrationsCount: illustrationsCount
                )
            }

        case nil:
            throw DocumentError.unsupportedFormat(ext.isEmpty ? resolved.lastPathComponent : ext)
        }
    }
}
