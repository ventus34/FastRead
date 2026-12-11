@preconcurrency import AppKit
import FastReadCore
import SwiftUI
import UniformTypeIdentifiers

@main
struct FastReadApp: App {
    @NSApplicationDelegateAdaptor(FastReadAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.activeReaderActions) private var activeActions

    var body: some Scene {
        WindowGroup(id: "welcome") {
            WelcomeView()
                .onAppear {
                    appDelegate.openDocumentHandler = { url in
                        NSDocumentController.shared.noteNewRecentDocumentURL(url)
                        openWindow(id: "reader", value: url)
                    }
                    appDelegate.flushPendingURLs()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 680, height: 480)
        .commands {
            FastReadCommands(
                openDocument: { openFileOrFolderPanel() },
                activeActions: activeActions
            )
        }

        WindowGroup(id: "reader", for: URL.self) { $documentURL in
            if let url = documentURL {
                ReaderWindowContainer(url: url)
            } else {
                WelcomeView()
            }
        }
        .defaultSize(width: 1180, height: 820)
    }

    @MainActor
    private func openFileOrFolderPanel() {
        let panel = NSOpenPanel()
        panel.title = "Open Book, Comic, PDF, or Image Folder"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        var types: [UTType] = [.pdf, .epub, .folder, .zip]
        if let cbzType = UTType(filenameExtension: "cbz") {
            types.append(cbzType)
        }
        panel.allowedContentTypes = types

        if panel.runModal() == .OK {
            for url in panel.urls {
                NSDocumentController.shared.noteNewRecentDocumentURL(url)
                openWindow(id: "reader", value: url)
            }
        }
    }
}

@MainActor
final class FastReadAppDelegate: NSObject, NSApplicationDelegate {
    var openDocumentHandler: ((URL) -> Void)?
    private var pendingURLs: [URL] = []

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let handler = openDocumentHandler {
                handler(url)
            } else {
                pendingURLs.append(url)
            }
        }
    }

    func flushPendingURLs() {
        guard let handler = openDocumentHandler, !pendingURLs.isEmpty else { return }
        let copy = pendingURLs
        pendingURLs.removeAll()
        for url in copy {
            handler(url)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

extension UTType {
    static let cbz = UTType(filenameExtension: "cbz") ?? .zip
}
