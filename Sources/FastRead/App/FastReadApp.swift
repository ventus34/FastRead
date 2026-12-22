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
                    registerHandlers()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 720, height: 500)
        .commands {
            FastReadCommands(
                openDocument: { openFileOrFolderPanel() },
                openWelcomeWindow: { openWindow(id: "welcome") },
                activeActions: activeActions
            )
        }

        WindowGroup(id: "reader", for: URL.self) { $documentURL in
            Group {
                if let url = documentURL {
                    ReaderWindowContainer(url: url)
                } else {
                    WelcomeView()
                }
            }
            .onAppear {
                registerHandlers()
            }
        }
        .defaultSize(width: 1180, height: 820)

        WindowGroup(id: "image-folder", for: URL.self) { $folderURL in
            Group {
                if let folderURL {
                    ReaderWindowContainer(url: folderURL, browseFolder: false)
                } else {
                    WelcomeView()
                }
            }
            .onAppear {
                registerHandlers()
            }
        }
        .defaultSize(width: 1180, height: 820)

        Settings {
            SettingsView()
        }
    }

    @MainActor
    private func registerHandlers() {
        appDelegate.openDocumentHandler = { url, formatHint in
            if formatHint == .imageFolder {
                openWindow(id: "image-folder", value: url)
            } else {
                openWindow(id: "reader", value: url)
            }
        }
        appDelegate.openWelcomeHandler = {
            openWindow(id: "welcome")
        }
        appDelegate.flushPendingURLs()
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
    var openDocumentHandler: ((URL, DocumentFormat?) -> Void)?
    var openWelcomeHandler: (() -> Void)?
    private var pendingURLs: [(URL, DocumentFormat?)] = []
    private var didLaunchWithExternalURLs = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = true
        CanvasSupport.cleanupStaleDragFiles()

        // Support CLI invocations like `fastread book.pdf`
        let cliArgs = CommandLine.arguments.dropFirst()
        var cliURLs: [URL] = []
        for arg in cliArgs where !arg.hasPrefix("-") {
            let expanded = (arg as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            if FileManager.default.fileExists(atPath: url.path) {
                cliURLs.append(url)
            }
        }

        if !cliURLs.isEmpty {
            didLaunchWithExternalURLs = true
            for url in cliURLs {
                enqueueOpen(url, formatHint: nil)
            }
        } else if AppPreferences.shared.data.reopenLastSession {
            // Defer to the next main RunLoop turn so Finder open-URL events on cold launch set `didLaunchWithExternalURLs` first.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.didLaunchWithExternalURLs else { return }
                    let prefs = AppPreferences.shared.data
                    for path in prefs.lastOpenDocumentPaths {
                        var targetURL = URL(fileURLWithPath: path)
                        if let bookmark = prefs.lastOpenDocumentBookmarks[path] {
                            var stale = false
                            if let resolved = try? URL(
                                resolvingBookmarkData: bookmark,
                                options: [.withSecurityScope],
                                relativeTo: nil,
                                bookmarkDataIsStale: &stale
                            ) {
                                targetURL = resolved
                            }
                        }
                        if FileManager.default.fileExists(atPath: targetURL.path) {
                            self.enqueueOpen(targetURL, formatHint: prefs.lastOpenDocumentFormats[path])
                        }
                    }
                }
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        didLaunchWithExternalURLs = true
        for url in urls {
            enqueueOpen(url, formatHint: nil)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            openWelcomeHandler?()
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let activeSessions = ActiveSessionRegistry.shared.activeSessions()
        var paths: [String] = []
        var bookmarks: [String: Data] = [:]
        var formats: [String: DocumentFormat] = [:]
        for session in activeSessions {
            let path = session.identity.canonicalPath
            if !paths.contains(path) {
                paths.append(path)
            }
            if let bm = session.identity.securityScopedBookmark {
                bookmarks[path] = bm
            }
            formats[path] = session.metadata.format
        }
        var prefs = AppPreferences.shared.data
        prefs.lastOpenDocumentPaths = paths
        prefs.lastOpenDocumentBookmarks = bookmarks
        prefs.lastOpenDocumentFormats = formats
        AppPreferences.shared.data = prefs
        AppPreferences.shared.flushNow()
        CanvasSupport.clearDragFiles()

        Task { @MainActor in
            await ActiveSessionRegistry.shared.flushAllNow()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func flushPendingURLs() {
        guard let handler = openDocumentHandler, !pendingURLs.isEmpty else { return }
        let copy = pendingURLs
        pendingURLs.removeAll()
        for item in copy {
            handler(item.0, item.1)
        }
    }

    private func enqueueOpen(_ url: URL, formatHint: DocumentFormat?) {
        if let handler = openDocumentHandler {
            handler(url, formatHint)
        } else {
            pendingURLs.append((url, formatHint))
        }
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
        var types: [UTType] = [.pdf, .epub, .folder, .zip]
        for ext in ["cbz", "cbr", "rar", "cb7", "7z"] {
            if let ut = UTType(filenameExtension: ext) {
                types.append(ut)
            }
        }
        panel.allowedContentTypes = types
        return panel.runModal() == .OK ? panel.urls : []
    }
}
