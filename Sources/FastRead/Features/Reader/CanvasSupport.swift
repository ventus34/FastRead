@preconcurrency import AppKit
import FastReadCore
import SwiftUI
import UniformTypeIdentifiers

enum CanvasSupport {
    static let dragTempDirectory: URL = {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("FastReadDrag", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func cleanupStaleDragFiles(maxAge: TimeInterval = 3600) {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-maxAge)
        guard let files = try? fm.contentsOfDirectory(
            at: dragTempDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: []
        ) else { return }
        for file in files {
            let mtime = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if mtime < cutoff {
                try? fm.removeItem(at: file)
            }
        }
    }

    static func clearDragFiles() {
        try? FileManager.default.removeItem(at: dragTempDirectory)
    }

    static func writeTempDragFile(data: Data, suggestedFilename: String) throws -> URL {
        cleanupStaleDragFiles()
        try FileManager.default.createDirectory(at: dragTempDirectory, withIntermediateDirectories: true)
        let rawName = (suggestedFilename as NSString).lastPathComponent
        let safeName = rawName.isEmpty || rawName == "." || rawName == ".." ? "export" : rawName
        let tempURL = dragTempDirectory.appendingPathComponent("\(UUID().uuidString)-\(safeName)")
        try data.write(to: tempURL, options: .atomic)
        return tempURL
    }

    @MainActor
    static func loadDroppedFileURLs(
        from providers: [NSItemProvider],
        onURL: @escaping @MainActor (URL) -> Void
    ) -> Bool {
        var handled = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            handled = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let droppedURL: URL?
                if let data = item as? Data {
                    droppedURL = URL(dataRepresentation: data, relativeTo: nil)
                } else if let url = item as? URL {
                    droppedURL = url
                } else if let nsURL = item as? NSURL {
                    droppedURL = nsURL as URL
                } else {
                    droppedURL = nil
                }
                guard let droppedURL else { return }
                Task { @MainActor in
                    onURL(droppedURL)
                }
            }
        }
        return handled
    }

    static func computeTargetSize(
        contentSize: CGSize,
        availableSize: CGSize,
        layout: ReadingLayout,
        zoomMode: ZoomMode,
        backingScale: CGFloat = 1.0,
        explicitScale: Double? = nil
    ) -> CGSize {
        guard contentSize.width > 0, contentSize.height > 0 else { return availableSize }
        let safeScale = max(1.0, backingScale)
        let naturalPointSize = CGSize(
            width: contentSize.width / safeScale,
            height: contentSize.height / safeScale
        )
        if let explicitScale {
            return CGSize(
                width: naturalPointSize.width * explicitScale,
                height: naturalPointSize.height * explicitScale
            )
        }
        if layout == .webtoon {
            let ratio = availableSize.width / contentSize.width
            return CGSize(width: availableSize.width, height: contentSize.height * ratio)
        }
        switch zoomMode {
        case .fitPage:
            let ratio = min(availableSize.width / contentSize.width, availableSize.height / contentSize.height)
            return CGSize(width: contentSize.width * ratio, height: contentSize.height * ratio)
        case .fitWidth:
            let ratio = availableSize.width / contentSize.width
            return CGSize(width: availableSize.width, height: contentSize.height * ratio)
        case .fitHeight:
            let ratio = availableSize.height / contentSize.height
            return CGSize(width: contentSize.width * ratio, height: availableSize.height)
        case .originalSize:
            return naturalPointSize
        case .custom(let factor):
            return CGSize(
                width: naturalPointSize.width * factor,
                height: naturalPointSize.height * factor
            )
        }
    }

    static func keepRange(
        around center: Int,
        totalPages: Int,
        visible: Set<Int>,
        pinned: [Int] = [],
        radius: Int = 3
    ) -> Set<Int> {
        guard totalPages > 0 else { return [] }
        let lo = max(0, center - radius)
        let hi = min(totalPages - 1, center + radius)
        var keep = Set(lo...hi)
        keep.formUnion(visible)
        keep.formUnion(pinned)
        return keep
    }

    static func buildCroppedImage(from nsImage: NSImage, normRect: CGRect) -> NSImage? {
        guard let cg = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let pxRect = CGRect(
            x: normRect.origin.x * Double(cg.width),
            y: normRect.origin.y * Double(cg.height),
            width: normRect.size.width * Double(cg.width),
            height: normRect.size.height * Double(cg.height)
        ).integral
        guard !pxRect.isEmpty, let cropped = cg.cropping(to: pxRect) else { return nil }
        return NSImage(cgImage: cropped, size: NSSize(width: cropped.width, height: cropped.height))
    }

    @MainActor
    static func toggleDoubleClickZoom(for session: ReaderSession) {
        if session.zoomMode == .originalSize {
            session.zoomMode = (session.layout == .webtoon) ? .fitWidth : .fitPage
        } else {
            session.zoomMode = .originalSize
        }
    }

    @MainActor
    static func copyCGImageToClipboard(_ cgImage: CGImage) {
        let nsImg = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([nsImg])
    }

    @MainActor
    static func resolveExportDirectoryURL(from preferences: AppPreferences = .shared) -> URL? {
        let prefs = preferences.data
        if let bookmark = prefs.lastExportDirectoryBookmark {
            var isStale = false
            if let restored = (try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )) ?? (try? URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )), FileManager.default.fileExists(atPath: restored.path) {
                return restored
            }
        }
        if let path = prefs.lastExportDirectoryPath,
           FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return nil
    }

    @MainActor
    static func saveExportDirectoryBookmark(_ directoryURL: URL, to preferences: AppPreferences = .shared) {
        var data = preferences.data
        data.lastExportDirectoryPath = directoryURL.path
        data.lastExportDirectoryBookmark = (try? directoryURL.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )) ?? (try? directoryURL.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ))
        preferences.data = data
    }
}
