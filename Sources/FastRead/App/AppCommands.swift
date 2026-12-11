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
    let openIllustrations: () -> Void
    let nextPage: () -> Void
    let previousPage: () -> Void
    let toggleDoublePage: () -> Void
    let toggleDirection: () -> Void
    let togglePairingShift: () -> Void
    let toggleCoverStandalone: () -> Void
    let toggleCropMargins: () -> Void
    let toggleBookmark: () -> Void
    let zoomIn: () -> Void
    let zoomOut: () -> Void
    let resetZoom: () -> Void
    let capabilities: ReaderCapabilities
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
    let activeActions: ReaderWindowActions?

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open…") {
                openDocument()
            }
            .keyboardShortcut("o", modifiers: .command)
        }

        CommandGroup(after: .saveItem) {
            Divider()
            Button("Export Page…") {
                activeActions?.openExportPage()
            }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(activeActions == nil)

            Button("Export Spread…") {
                activeActions?.openExportSpread()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(activeActions?.capabilities.supportsSpreadExport != true)
        }

        CommandMenu("View") {
            Button("Toggle Sidebar") {
                activeActions?.toggleSidebar()
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(activeActions == nil)

            Button("Hide / Show Toolbar & Navigation") {
                activeActions?.toggleChrome()
            }
            .keyboardShortcut("\\", modifiers: .command)
            .disabled(activeActions == nil)

            if activeActions?.capabilities.supportsIllustrations == true {
                Button("Illustrations Only") {
                    activeActions?.openIllustrations()
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])
            }

            Divider()

            Button("Zoom In / Increase Text Size") {
                activeActions?.zoomIn()
            }
            .keyboardShortcut("+", modifiers: .command)
            .disabled(activeActions == nil)

            Button("Zoom Out / Decrease Text Size") {
                activeActions?.zoomOut()
            }
            .keyboardShortcut("-", modifiers: .command)
            .disabled(activeActions == nil)

            Button("Reset Zoom / Text Size") {
                activeActions?.resetZoom()
            }
            .keyboardShortcut("0", modifiers: .command)
            .disabled(activeActions == nil)
        }

        CommandMenu("Reading") {
            Button("Previous Page / Section") {
                activeActions?.previousPage()
            }
            .disabled(activeActions == nil)

            Button("Next Page / Section") {
                activeActions?.nextPage()
            }
            .disabled(activeActions == nil)

            Button("Go to Page…") {
                activeActions?.toggleJumpToPage()
            }
            .keyboardShortcut("g", modifiers: .command)
            .disabled(activeActions == nil)

            Button("Find in Book…") {
                activeActions?.toggleSearch()
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(activeActions?.capabilities.supportsSearch != true)

            Button("Toggle Bookmark") {
                activeActions?.toggleBookmark()
            }
            .keyboardShortcut("b", modifiers: .command)
            .disabled(activeActions == nil)

            Divider()

            Button("Toggle Single / Double Page") {
                activeActions?.toggleDoublePage()
            }
            .disabled(activeActions?.capabilities.supportsDoublePage != true)

            Button("Toggle LTR / RTL Direction") {
                activeActions?.toggleDirection()
            }
            .disabled(activeActions?.capabilities.supportsReadingDirection != true)

            Button("Shift Page Pairing") {
                activeActions?.togglePairingShift()
            }
            .disabled(activeActions?.capabilities.supportsSpreadShift != true)

            Button("Standalone Cover Page") {
                activeActions?.toggleCoverStandalone()
            }
            .disabled(activeActions?.capabilities.supportsDoublePage != true)

            Button("Crop White Margins") {
                activeActions?.toggleCropMargins()
            }
            .disabled(activeActions?.capabilities.supportsMarginCrop != true)
        }
    }
}
