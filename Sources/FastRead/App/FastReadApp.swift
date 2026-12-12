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

        WindowGroup(id: "image-folder", for: URL.self) { $folderURL in
            if let folderURL {
                ReaderWindowContainer(url: folderURL, browseFolder: false)
            } else {
                WelcomeView()
            }
        }
        .defaultSize(width: 1180, height: 820)
    }

    @MainActor
    private func openFileOrFolderPanel() {
        for url in ReaderSourcePicker.choose() {
            openWindow(id: "reader", value: url)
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

@MainActor
enum ReaderSourcePicker {
    static func choose() -> [URL] {
        let panel = NSOpenPanel()
        panel.title = "Open Book or Folder"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.pdf, .epub, .folder, .zip, UTType(filenameExtension: "cbz") ?? .zip]
        return panel.runModal() == .OK ? panel.urls : []
    }
}
