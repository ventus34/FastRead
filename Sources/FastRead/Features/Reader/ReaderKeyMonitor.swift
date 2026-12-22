@preconcurrency import AppKit
import FastReadCore
import SwiftUI

@MainActor
final class ReaderWindowBox {
    weak var window: NSWindow?
    weak var illustrationBrowser: IllustrationBrowserState?
    var isPresentingOverlay: Bool = false
    var toggleLoupe: ((Bool) -> Void)?
    var handleEscape: (() -> Bool)?
    var handleExtraKey: ((NSEvent) -> Bool)?
}

struct HostingWindowFinder: NSViewRepresentable {
    let windowBox: ReaderWindowBox

    func makeNSView(context: Context) -> WindowTrackingNSView {
        let view = WindowTrackingNSView()
        view.onWindowChange = { [weak windowBox] win in
            windowBox?.window = win
        }
        return view
    }

    func updateNSView(_ nsView: WindowTrackingNSView, context: Context) {
        if windowBox.window !== nsView.window {
            windowBox.window = nsView.window
        }
    }

    final class WindowTrackingNSView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }
}

@MainActor
enum ReaderKeyMonitorHelper {
    static func install(
        session: ReaderSession,
        box: ReaderWindowBox
    ) -> (keyDown: Any?, keyUp: Any?) {
        let keyDown = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak session, weak box] event in
            guard let session, let box, let hostWindow = box.window else { return event }
            guard event.window === hostWindow,
                  NSApp.keyWindow === hostWindow,
                  hostWindow.attachedSheet == nil,
                  !box.isPresentingOverlay else {
                return event
            }
            if event.keyCode == 53, box.handleEscape?() == true {
                return nil
            }
            if let responder = hostWindow.firstResponder,
               responder is NSText || responder is NSTextField || responder is NSTextView ||
               responder is NSTableView || responder is NSSegmentedControl || responder is NSSlider ||
               responder is NSButton {
                return event
            }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if modifiers.contains(.command) || modifiers.contains(.control) || modifiers.contains(.option) {
                return event
            }

            if let browser = box.illustrationBrowser {
                guard !browser.showsGrid else { return event }
                switch event.keyCode {
                case 123: browser.step(-1)
                case 124: browser.step(1)
                case 49: browser.step(modifiers.contains(.shift) ? -1 : 1)
                default: return event
                }
                return nil
            }

            if session.layout.isContinuousScroll {
                let backwardIsLeft = session.metadata.format == .epubReflowable || session.direction == .leftToRight
                let step: (delta: Int, byPage: Bool)? = switch event.keyCode {
                case 123: (backwardIsLeft ? -1 : 1, true)
                case 124: (backwardIsLeft ? 1 : -1, true)
                case 125: (1, false)
                case 126: (-1, false)
                case 49: (modifiers.contains(.shift) ? -1 : 1, true)
                default: nil
                }
                if let step, session.continuousKeyboardScrollHandler?(step.delta, step.byPage) == true {
                    return nil
                }
            }

            switch event.keyCode {
            case 123: // Left Arrow
                if session.metadata.format == .epubReflowable {
                    session.previousPage()
                } else {
                    session.navigateSpatial(left: true)
                }
                return nil
            case 124: // Right Arrow
                if session.metadata.format == .epubReflowable {
                    session.nextPage()
                } else {
                    session.navigateSpatial(left: false)
                }
                return nil
            case 49: // Space
                if modifiers.contains(.shift) {
                    session.previousPage()
                } else {
                    session.nextPage()
                }
                return nil
            default:
                break
            }

            if box.handleExtraKey?(event) == true {
                return nil
            }

            guard let chars = event.charactersIgnoringModifiers?.lowercased() else { return event }
            switch chars {
            case "d":
                session.toggleDoublePage()
                return nil
            case "r":
                session.toggleReadingDirection()
                return nil
            case "s":
                session.togglePairingShift()
                return nil
            default:
                return event
            }
        }

        let keyUp = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak box] event in
            if event.window === box?.window, event.charactersIgnoringModifiers?.lowercased() == "z" {
                box?.toggleLoupe?(false)
            }
            return event
        }
        return (keyDown, keyUp)
    }

    static func remove(keyDown: inout Any?, keyUp: inout Any?) {
        if let monitor = keyDown {
            NSEvent.removeMonitor(monitor)
            keyDown = nil
        }
        if let upMonitor = keyUp {
            NSEvent.removeMonitor(upMonitor)
            keyUp = nil
        }
    }
}
