@preconcurrency import AppKit
import FastReadCore
import SwiftUI

struct ContinuousScrollKeyboardTarget: NSViewRepresentable {
    let session: ReaderSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> TargetView {
        let view = TargetView()
        view.session = session
        return view
    }

    func updateNSView(_ view: TargetView, context: Context) {
        view.reduceMotion = reduceMotion
        if view.session !== session {
            view.session?.unregisterContinuousKeyboardScrollHandler(ownerID: view.ownerID)
            view.session = session
            if view.window != nil {
                view.bindHandler()
            }
        }
    }

    static func dismantleNSView(_ view: TargetView, coordinator: ()) {
        view.session?.unregisterContinuousKeyboardScrollHandler(ownerID: view.ownerID)
    }

    final class TargetView: NSView {
        let ownerID = UUID()
        weak var session: ReaderSession?
        var reduceMotion = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                session?.unregisterContinuousKeyboardScrollHandler(ownerID: ownerID)
            } else {
                bindHandler()
            }
        }

        func bindHandler() {
            session?.registerContinuousKeyboardScrollHandler(ownerID: ownerID) { [weak self] delta, byPage in
                self?.scroll(delta: delta, byPage: byPage) ?? false
            }
        }

        private func scroll(delta: Int, byPage: Bool) -> Bool {
            guard window != nil, let scrollView = enclosingScrollView else { return false }
            let clip = scrollView.contentView
            let direction: CGFloat = clip.isFlipped ? 1 : -1
            let distance = max(48, clip.bounds.height * (byPage ? 0.85 : 0.15))
            let target = clip.constrainBoundsRect(
                clip.bounds.offsetBy(dx: 0, dy: CGFloat(delta) * distance * direction)
            ).origin

            if reduceMotion {
                clip.setBoundsOrigin(target)
                scrollView.reflectScrolledClipView(clip)
            } else {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    clip.animator().setBoundsOrigin(target)
                } completionHandler: { [weak scrollView, weak clip] in
                    Task { @MainActor in
                        if let scrollView, let clip { scrollView.reflectScrolledClipView(clip) }
                    }
                }
            }
            return true
        }
    }
}
