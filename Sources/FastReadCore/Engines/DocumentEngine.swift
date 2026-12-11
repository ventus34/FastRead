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

public enum DocumentLoader {
    public static func open(url: URL, includeBookmark: Bool = false) async throws -> LoadedDocument {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let identity = try DocumentIdentity.compute(for: resolved, includeBookmark: includeBookmark)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
            throw DocumentError.fileNotFound(resolved.path)
        }

        if isDir.boolValue {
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
        }

        let ext = resolved.pathExtension.lowercased()
        switch ext {
        case "cbz", "zip":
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

        case "pdf":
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

        case "epub":
            let engine = try EPUBDocumentEngine(url: resolved)
            let illustrations = await engine.illustrations(hideSmallOrnaments: false, hideDuplicates: false)
            if engine.isFixedLayout {
                let wide = await engine.detectWideFixedPages()
                let hasAnyDirectImage = engine.package.spine.contains { $0.directImageAssetPath != nil }
                let caps = ReaderCapabilities.epubFixed(
                    hasTOC: !engine.toc.isEmpty,
                    hasIllustrations: !illustrations.isEmpty,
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
                    illustrationsCount: illustrations.count
                )
            } else {
                let caps = ReaderCapabilities.epubReflowable(
                    hasTOC: !engine.toc.isEmpty,
                    hasIllustrations: !illustrations.isEmpty
                )
                return LoadedDocument(
                    identity: identity,
                    metadata: engine.metadata,
                    capabilities: caps,
                    engine: .epub(engine),
                    toc: engine.toc,
                    widePageIndices: [],
                    illustrationsCount: illustrations.count
                )
            }

        default:
            throw DocumentError.unsupportedFormat(ext.isEmpty ? resolved.lastPathComponent : ext)
        }
    }
}
