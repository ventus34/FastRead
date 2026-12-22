import FastReadCore
import SwiftUI

@MainActor
struct ReaderWindowActions {
    let toggleSidebar: () -> Void
    let toggleChrome: () -> Void
    let toggleSearch: () -> Void
    let toggleJumpToPage: () -> Void
    let openExportPage: () -> Void
    let openExportSpread: () -> Void
    let quickExportOriginal: () -> Void
    let quickCopyCurrent: () -> Void
    let toggleIllustrations: () -> Void
    let openDocumentInfo: () -> Void
    let openShortcuts: () -> Void
    let goBack: () -> Void
    let goForward: () -> Void
    let nextPage: () -> Void
    let previousPage: () -> Void
    let setLayout: (ReadingLayout) -> Void
    let toggleDoublePage: () -> Void
    let toggleDirection: () -> Void
    let togglePairingShift: () -> Void
    let toggleCoverStandalone: () -> Void
    let toggleCropMargins: () -> Void
    let toggleUniformCropMargins: () -> Void
    let toggleBookmark: () -> Void
    let addHighlight: (_ withNote: Bool) -> Void
    let openNextSiblingBook: () -> Void
    let openPreviousSiblingBook: () -> Void
    let zoomIn: () -> Void
    let zoomOut: () -> Void
    let resetZoom: () -> Void
    let setZoomMode: (ZoomMode) -> Void
    let capabilities: ReaderCapabilities
    let canBrowseIllustrations: Bool
    let isBrowsingIllustrations: Bool
    let canGoBack: Bool
    let canGoForward: Bool
    let hasNextSiblingBook: Bool
    let hasPreviousSiblingBook: Bool
    let canQuickSaveOriginal: Bool
    let isCropEnabled: Bool
    let isUniformCropEnabled: Bool
}

private struct ActiveReaderActionsKey: FocusedValueKey {
    typealias Value = ReaderWindowActions
}

extension FocusedValues {
    var activeReaderActions: ReaderWindowActions? {
        get { self[ActiveReaderActionsKey.self] }
        set { self[ActiveReaderActionsKey.self] = newValue }
    }
}

struct FastReadCommands: Commands {
    let openDocument: @MainActor () -> Void
    let openWelcomeWindow: @MainActor () -> Void
    let activeActions: ReaderWindowActions?
    private var isReadingBook: Bool { activeActions?.isBrowsingIllustrations == false }
    private var isBrowsingIllustrations: Bool { activeActions?.isBrowsingIllustrations == true }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open…") {
                openDocument()
            }
            .keyboardShortcut("o", modifiers: .command)

            Button("Show Welcome Window") {
                openWelcomeWindow()
            }
            .keyboardShortcut("w", modifiers: [.command, .option])
        }

        CommandGroup(after: .saveItem) {
            Divider()
            Button("Export Page…") {
                activeActions?.openExportPage()
            }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(!isReadingBook)

            Button("Export Spread…") {
                activeActions?.openExportSpread()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(!isReadingBook || activeActions?.capabilities.supportsSpreadExport != true)

            Button("Quick Save Original") {
                activeActions?.quickExportOriginal()
            }
            .keyboardShortcut("e", modifiers: [.command, .option])
            .disabled(!isReadingBook || activeActions?.canQuickSaveOriginal != true)

            Button("Copy Current Page / Spread") {
                activeActions?.quickCopyCurrent()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(!isReadingBook)
        }

        CommandMenu("View") {
            Button("Toggle Sidebar") {
                activeActions?.toggleSidebar()
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(!isReadingBook)

            Button("Hide / Show Toolbar & Navigation") {
                activeActions?.toggleChrome()
            }
            .keyboardShortcut("\\", modifiers: .command)
            .disabled(activeActions == nil)

            if activeActions?.canBrowseIllustrations == true {
                Button(isBrowsingIllustrations ? "Back to Book" : "Illustrations Only") {
                    activeActions?.toggleIllustrations()
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])
            }

            Button("Document Info…") {
                activeActions?.openDocumentInfo()
            }
            .keyboardShortcut("i", modifiers: .command)
            .disabled(activeActions == nil)

            Divider()

            Button("Zoom In / Increase Text Size") {
                activeActions?.zoomIn()
            }
            .keyboardShortcut("=", modifiers: .command)
            .disabled(!isReadingBook)

            Button("Zoom Out / Decrease Text Size") {
                activeActions?.zoomOut()
            }
            .keyboardShortcut("-", modifiers: .command)
            .disabled(!isReadingBook)

            Button("Reset Zoom / Text Size") {
                activeActions?.resetZoom()
            }
            .keyboardShortcut("0", modifiers: .command)
            .disabled(!isReadingBook)

            if activeActions?.capabilities.supportsZoom == true {
                Divider()
                Button("Fit Page") { activeActions?.setZoomMode(.fitPage) }
                    .disabled(!isReadingBook)
                Button("Fit Width") { activeActions?.setZoomMode(.fitWidth) }
                    .disabled(!isReadingBook)
                Button("Fit Height") { activeActions?.setZoomMode(.fitHeight) }
                    .disabled(!isReadingBook)
            }
        }

        CommandMenu("Reading") {
            Button("Back in History") {
                activeActions?.goBack()
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(!isReadingBook || activeActions?.canGoBack != true)

            Button("Forward in History") {
                activeActions?.goForward()
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(!isReadingBook || activeActions?.canGoForward != true)

            Divider()

            Button(isBrowsingIllustrations ? "Previous Illustration" : "Previous Page / Section") {
                activeActions?.previousPage()
            }
            .disabled(activeActions == nil)

            Button(isBrowsingIllustrations ? "Next Illustration" : "Next Page / Section") {
                activeActions?.nextPage()
            }
            .disabled(activeActions == nil)

            Button("Go to Page…") {
                activeActions?.toggleJumpToPage()
            }
            .keyboardShortcut("g", modifiers: .command)
            .disabled(!isReadingBook)

            Button("Find in Book…") {
                activeActions?.toggleSearch()
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(!isReadingBook || activeActions?.capabilities.supportsSearch != true)

            Divider()

            Button("Toggle Bookmark") {
                activeActions?.toggleBookmark()
            }
            .keyboardShortcut("b", modifiers: .command)
            .disabled(!isReadingBook)

            Button("Highlight Selection") {
                activeActions?.addHighlight(false)
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .disabled(!isReadingBook || activeActions?.capabilities.supportsTypography != true)

            Button("Add Note…") {
                activeActions?.addHighlight(true)
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(!isReadingBook)

            Divider()

            Button("Previous Book in Folder") {
                activeActions?.openPreviousSiblingBook()
            }
            .keyboardShortcut("[", modifiers: [.command, .control])
            .disabled(!isReadingBook || activeActions?.hasPreviousSiblingBook != true)

            Button("Next Book in Folder") {
                activeActions?.openNextSiblingBook()
            }
            .keyboardShortcut("]", modifiers: [.command, .control])
            .disabled(!isReadingBook || activeActions?.hasNextSiblingBook != true)

            Divider()

            Button("Single Page") { activeActions?.setLayout(.singlePage) }
                .disabled(!isReadingBook)

            Button("Double Page") { activeActions?.setLayout(.doublePage) }
                .disabled(!isReadingBook || activeActions?.capabilities.supportsDoublePage != true)

            Button("Continuous Scroll") { activeActions?.setLayout(.continuous) }
                .disabled(!isReadingBook || activeActions?.capabilities.supportsContinuous != true)

            Button("Webtoon (Long-Strip)") { activeActions?.setLayout(.webtoon) }
                .disabled(!isReadingBook || activeActions?.capabilities.supportsWebtoon != true)

            Divider()

            Button("Toggle LTR / RTL Direction") {
                activeActions?.toggleDirection()
            }
            .disabled(!isReadingBook || activeActions?.capabilities.supportsReadingDirection != true)

            Button("Shift Page Pairing") {
                activeActions?.togglePairingShift()
            }
            .disabled(!isReadingBook || activeActions?.capabilities.supportsSpreadShift != true)

            Button("Standalone Cover Page") {
                activeActions?.toggleCoverStandalone()
            }
            .disabled(!isReadingBook || activeActions?.capabilities.supportsDoublePage != true)

            Button("Crop White Margins") {
                activeActions?.toggleCropMargins()
            }
            .disabled(!isReadingBook || activeActions?.capabilities.supportsMarginCrop != true)

            Button("Lock Uniform Margin Crop") {
                activeActions?.toggleUniformCropMargins()
            }
            .disabled(!isReadingBook || activeActions?.capabilities.supportsMarginCrop != true || activeActions?.isCropEnabled != true)
        }

        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts…") {
                activeActions?.openShortcuts()
            }
            .keyboardShortcut("/", modifiers: .command)
        }
    }
}
