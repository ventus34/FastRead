@preconcurrency import AppKit
import FastReadCore
import SwiftUI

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
        let tempURL = dragTempDirectory.appendingPathComponent("\(UUID().uuidString)-\(suggestedFilename)")
        try data.write(to: tempURL, options: .atomic)
        return tempURL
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
    static func resolveExportDirectoryURL() -> URL? {
        let prefs = AppPreferences.shared.data
        if let bookmark = prefs.lastExportDirectoryBookmark {
            var isStale = false
            if let restored = try? URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ), FileManager.default.fileExists(atPath: restored.path) {
                return restored
            }
        }
        if let path = prefs.lastExportDirectoryPath,
           FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return nil
    }
}
