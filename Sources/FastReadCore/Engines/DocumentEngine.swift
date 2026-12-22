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

public struct FolderBook: Identifiable, Sendable, Equatable {
    public let url: URL
    public let relativePath: String
    public let fileSize: UInt64
    public let modificationDate: Date

    public var id: URL { url }
    public var title: String { url.deletingPathExtension().lastPathComponent }
    public var formatLabel: String { url.pathExtension.uppercased() }

    public init(
        url: URL,
        relativePath: String,
        fileSize: UInt64 = 0,
        modificationDate: Date = .distantPast
    ) {
        self.url = url
        self.relativePath = relativePath
        self.fileSize = fileSize
        self.modificationDate = modificationDate
    }
}

public enum DocumentLoader {
    public enum FileKind: String {
        case cbz, zip, cbr, rar, cb7, sevenZip = "7z", pdf, epub
    }

    public static func books(inFolderAt url: URL) async throws -> [FolderBook] {
        try await folderContents(at: url).books
    }

    public static func siblingBooks(for documentURL: URL) async -> [FolderBook] {
        let resolvedDoc = documentURL.standardizedFileURL.resolvingSymlinksInPath()
        let parent = resolvedDoc.deletingLastPathComponent()
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: parent,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var books: [FolderBook] = []
        for item in children {
            guard FileKind(rawValue: item.pathExtension.lowercased()) != nil,
                  let vals = try? item.resourceValues(forKeys: Set(keys)),
                  vals.isRegularFile == true,
                  vals.isSymbolicLink != true else { continue }
            let resolved = item.standardizedFileURL.resolvingSymlinksInPath()
            books.append(
                FolderBook(
                    url: resolved,
                    relativePath: resolved.lastPathComponent,
                    fileSize: UInt64(max(0, vals.fileSize ?? 0)),
                    modificationDate: vals.contentModificationDate ?? .distantPast
                )
            )
        }
        books.sort { NaturalSort.compare($0.relativePath, $1.relativePath) == .orderedAscending }
        return books
    }

    public static func folderContents(at url: URL) async throws -> (books: [FolderBook], hasImages: Bool) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let root = url.standardizedFileURL.resolvingSymlinksInPath()
        guard (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return ([], false) }

        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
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
                books.append(
                    FolderBook(
                        url: resolved,
                        relativePath: relativePath,
                        fileSize: UInt64(max(0, values.fileSize ?? 0)),
                        modificationDate: values.contentModificationDate ?? .distantPast
                    )
                )
            } else if !SupportedImageFormats.shouldIgnoreEntryPath(relativePath) {
                hasImages = true
            }
        }
        books.sort { NaturalSort.compare($0.relativePath, $1.relativePath) == .orderedAscending }
        return (books, hasImages)
    }

    public static func open(url: URL, password: String? = nil, includeBookmark: Bool = false) async throws -> LoadedDocument {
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
            return LoadedDocument(
                identity: identity,
                metadata: engine.metadata,
                capabilities: .imageDocument(hasTOC: !engine.toc.isEmpty),
                engine: .image(engine),
                toc: engine.toc,
                widePageIndices: engine.comicInfoWidePages,
                illustrationsCount: 0
            )
        }

        let ext = resolved.pathExtension.lowercased()
        guard let fileKind = FileKind(rawValue: ext) else {
            throw DocumentError.unsupportedFormat(ext.isEmpty ? resolved.lastPathComponent : ext)
        }

        let identity = try DocumentIdentity.compute(for: url, includeBookmark: includeBookmark)

        switch fileKind {
        case .cbz, .zip, .cbr, .rar, .cb7, .sevenZip:
            let engine = try ImageDocumentEngine(url: resolved)
            return LoadedDocument(
                identity: identity,
                metadata: engine.metadata,
                capabilities: .imageDocument(hasTOC: !engine.toc.isEmpty),
                engine: .image(engine),
                toc: engine.toc,
                widePageIndices: engine.comicInfoWidePages,
                illustrationsCount: 0
            )

        case .pdf:
            let engine = try PDFDocumentEngine(url: resolved, password: password)
            let caps = ReaderCapabilities.pdfDocument(hasTOC: !engine.toc.isEmpty)
            return LoadedDocument(
                identity: identity,
                metadata: engine.metadata,
                capabilities: caps,
                engine: .pdf(engine),
                toc: engine.toc,
                widePageIndices: [],
                illustrationsCount: 0
            )

        case .epub:
            let engine = try EPUBDocumentEngine(url: resolved)
            if engine.isFixedLayout {
                let hasAnyDirectImage = engine.package.spine.contains { $0.directImageAssetPath != nil }
                let caps = ReaderCapabilities.epubFixed(
                    hasTOC: !engine.toc.isEmpty,
                    hasIllustrations: true,
                    allPagesArePureImages: engine.allFixedPagesArePureImages,
                    hasAnyDirectImagePage: hasAnyDirectImage
                )
                return LoadedDocument(
                    identity: identity,
                    metadata: engine.metadata,
                    capabilities: caps,
                    engine: .epub(engine),
                    toc: engine.toc,
                    widePageIndices: [],
                    illustrationsCount: 0
                )
            } else {
                let caps = ReaderCapabilities.epubReflowable(
                    hasTOC: !engine.toc.isEmpty,
                    hasIllustrations: true
                )
                return LoadedDocument(
                    identity: identity,
                    metadata: engine.metadata,
                    capabilities: caps,
                    engine: .epub(engine),
                    toc: engine.toc,
                    widePageIndices: [],
                    illustrationsCount: 0
                )
            }
        }
    }
}
