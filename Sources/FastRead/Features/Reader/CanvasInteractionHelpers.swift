@preconcurrency import AppKit
import FastReadCore
import SwiftUI

struct ImageFilterViewModifier: ViewModifier {
    let filter: ImagePreviewFilter

    func body(content: Content) -> some View {
        switch filter.colorMode {
        case .normal:
            content
                .brightness(filter.brightness)
                .contrast(filter.contrast)
        case .grayscale:
            content
                .saturation(0)
                .brightness(filter.brightness)
                .contrast(filter.contrast)
        case .sepia:
            content
                .saturation(0.25)
                .colorMultiply(Color(red: 0.96, green: 0.89, blue: 0.76))
                .brightness(filter.brightness)
                .contrast(filter.contrast)
        case .darkInvert:
            content
                .colorInvert()
                .brightness(-filter.brightness)
                .contrast(filter.contrast)
        }
    }
}

extension View {
    func applyImagePreviewFilter(_ filter: ImagePreviewFilter) -> some View {
        modifier(ImageFilterViewModifier(filter: filter))
    }
}

struct LoupeTargetInfo {
    let image: NSImage
    let frame: CGRect
}

struct LoupeOverlayView: View {
    let cursorPoint: CGPoint
    let viewportSize: CGSize
    let target: LoupeTargetInfo
    var zoomFactor: CGFloat = 2.0
    private let loupeSize: CGFloat = 216

    var body: some View {
        if let cropped = makeCroppedNSImage() {
            let offsetX = cursorPoint.x + loupeSize / 2 + 24 > viewportSize.width
                ? cursorPoint.x - loupeSize / 2 - 20
                : cursorPoint.x + loupeSize / 2 + 20
            let offsetY = cursorPoint.y - loupeSize / 2 - 20 < 8
                ? cursorPoint.y + loupeSize / 2 + 20
                : cursorPoint.y - loupeSize / 2 - 20

            ZStack {
                Image(nsImage: cropped)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: loupeSize, height: loupeSize)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                // Subtle crosshair
                Path { path in
                    path.move(to: CGPoint(x: loupeSize / 2 - 8, y: loupeSize / 2))
                    path.addLine(to: CGPoint(x: loupeSize / 2 + 8, y: loupeSize / 2))
                    path.move(to: CGPoint(x: loupeSize / 2, y: loupeSize / 2 - 8))
                    path.addLine(to: CGPoint(x: loupeSize / 2, y: loupeSize / 2 + 8))
                }
                .stroke(Color.accentColor.opacity(0.65), lineWidth: 1)

                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text("\(Int((zoomFactor * 100).rounded()))%")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding(8)
                }
            }
            .frame(width: loupeSize, height: loupeSize)
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.8), lineWidth: 1.5)
            )
            .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
            .position(
                x: min(max(loupeSize / 2 + 8, offsetX), max(loupeSize / 2 + 8, viewportSize.width - loupeSize / 2 - 8)),
                y: min(max(loupeSize / 2 + 8, offsetY), max(loupeSize / 2 + 8, viewportSize.height - loupeSize / 2 - 8))
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func makeCroppedNSImage() -> NSImage? {
        guard target.frame.width > 1, target.frame.height > 1,
              let cg = target.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let normX = (cursorPoint.x - target.frame.minX) / target.frame.width
        let normY = (cursorPoint.y - target.frame.minY) / target.frame.height
        guard normX >= 0, normX <= 1, normY >= 0, normY <= 1 else { return nil }

        let displayedPixelsPerPoint = CGFloat(cg.width) / target.frame.width
        let samplePxW = max(16, (loupeSize / zoomFactor) * displayedPixelsPerPoint)
        let samplePxH = max(16, (loupeSize / zoomFactor) * displayedPixelsPerPoint)

        let centerX = normX * CGFloat(cg.width)
        let centerY = normY * CGFloat(cg.height)
        let rawRect = CGRect(
            x: centerX - samplePxW / 2,
            y: centerY - samplePxH / 2,
            width: samplePxW,
            height: samplePxH
        )
        let clamped = rawRect.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height)).integral
        guard !clamped.isEmpty, let sub = cg.cropping(to: clamped) else { return nil }
        return NSImage(cgImage: sub, size: NSSize(width: sub.width, height: sub.height))
    }
}

struct ScrollViewPanHelper: NSViewRepresentable {
    let isPagedMode: Bool
    let clickEdgesToTurnPages: Bool
    let onSpatialStep: (Bool) -> Void
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> PanMonitorView {
        let view = PanMonitorView()
        view.isPagedMode = isPagedMode
        view.clickEdgesToTurnPages = clickEdgesToTurnPages
        view.onSpatialStep = onSpatialStep
        view.onDoubleClick = onDoubleClick
        return view
    }

    func updateNSView(_ nsView: PanMonitorView, context: Context) {
        nsView.isPagedMode = isPagedMode
        nsView.clickEdgesToTurnPages = clickEdgesToTurnPages
        nsView.onSpatialStep = onSpatialStep
        nsView.onDoubleClick = onDoubleClick
    }

    static func dismantleNSView(_ nsView: PanMonitorView, coordinator: ()) {
        nsView.removeMonitor()
    }

    final class PanMonitorView: NSView {
        var isPagedMode = true
        var clickEdgesToTurnPages = false
        var onSpatialStep: ((Bool) -> Void)?
        var onDoubleClick: (() -> Void)?

        nonisolated(unsafe) private var monitor: Any?
        private var isDragging = false
        private var didPanDistance = false
        private var dragStartScreenPoint: NSPoint = .zero
        private var dragStartOrigin: NSPoint = .zero
        private var lastSwipeTurnAt: Date = .distantPast
        private var swipeAccumulatedX: CGFloat = 0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                removeMonitor()
            } else {
                installMonitor()
            }
        }

        deinit {
            if let monitor {
                DispatchQueue.main.async {
                    NSEvent.removeMonitor(monitor)
                }
            }
        }

        fileprivate func removeMonitor() {
            if isDragging {
                isDragging = false
                NSCursor.arrow.set()
                window?.invalidateCursorRects(for: self)
            }
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        private func installMonitor() {
            guard monitor == nil else { return }
            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .scrollWheel]
            monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                self?.handle(event: event) ?? event
            }
        }

        private func handle(event: NSEvent) -> NSEvent? {
            // Always clean up an active drag on mouseUp even if focus moved or a sheet opened.
            if event.type == .leftMouseUp && isDragging {
                isDragging = false
                NSCursor.arrow.set()
                window?.invalidateCursorRects(for: self)
                let wasPan = didPanDistance
                didPanDistance = false
                if wasPan,
                   let hostWindow = window,
                   event.window === hostWindow,
                   NSApp.keyWindow === hostWindow,
                   hostWindow.attachedSheet == nil {
                    return nil
                }
            }

            guard let hostWindow = window,
                  event.window === hostWindow,
                  NSApp.keyWindow === hostWindow,
                  hostWindow.attachedSheet == nil,
                  let scrollView = enclosingScrollView else {
                return event
            }

            let locationInSelf = convert(event.locationInWindow, from: nil)
            let insideCanvas = scrollView.bounds.contains(scrollView.convert(event.locationInWindow, from: nil))

            switch event.type {
            case .leftMouseDown:
                guard insideCanvas, event.clickCount == 1 || event.clickCount == 2 else { return event }
                if let hitView = hostWindow.contentView?.hitTest(event.locationInWindow),
                   hitView is NSControl {
                    return event
                }
                if event.clickCount == 2 {
                    onDoubleClick?()
                    return nil
                }
                if canPan(scrollView: scrollView) {
                    isDragging = true
                    didPanDistance = false
                    dragStartScreenPoint = NSEvent.mouseLocation
                    dragStartOrigin = scrollView.contentView.bounds.origin
                    NSCursor.closedHand.set()
                }
                return event

            case .leftMouseDragged:
                guard isDragging else { return event }
                let nowScreen = NSEvent.mouseLocation
                let dx = nowScreen.x - dragStartScreenPoint.x
                let dy = nowScreen.y - dragStartScreenPoint.y
                if hypot(dx, dy) > 3 {
                    didPanDistance = true
                }
                let clip = scrollView.contentView
                let verticalFactor: CGFloat = clip.isFlipped ? 1 : -1
                let proposed = NSPoint(
                    x: dragStartOrigin.x - dx,
                    y: dragStartOrigin.y + dy * verticalFactor
                )
                let constrained = clip.constrainBoundsRect(NSRect(origin: proposed, size: clip.bounds.size)).origin
                clip.setBoundsOrigin(constrained)
                scrollView.reflectScrolledClipView(clip)
                return nil

            case .leftMouseUp:
                if let hitView = hostWindow.contentView?.hitTest(event.locationInWindow),
                   hitView is NSControl {
                    return event
                }
                if insideCanvas && clickEdgesToTurnPages && isPagedMode && event.clickCount == 1 {
                    let svLoc = scrollView.convert(event.locationInWindow, from: nil)
                    let width = scrollView.bounds.width
                    if width > 120 {
                        if svLoc.x <= width * 0.16 {
                            onSpatialStep?(true)
                            return nil
                        } else if svLoc.x >= width * 0.84 {
                            onSpatialStep?(false)
                            return nil
                        }
                    }
                }
                _ = locationInSelf
                return event

            case .scrollWheel:
                guard insideCanvas, isPagedMode, event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty else {
                    return event
                }
                if event.phase == .began || event.phase == .ended || event.phase == .cancelled {
                    swipeAccumulatedX = 0
                }
                let dx = event.scrollingDeltaX
                let dy = event.scrollingDeltaY
                guard abs(dx) > abs(dy) * 1.4 else { return event }
                if !canPanHorizontally(scrollView: scrollView, deltaX: dx) {
                    if (swipeAccumulatedX > 0 && dx < 0) || (swipeAccumulatedX < 0 && dx > 0) {
                        swipeAccumulatedX = 0
                    }
                    swipeAccumulatedX += dx
                    let now = Date()
                    if abs(swipeAccumulatedX) > 38 && now.timeIntervalSince(lastSwipeTurnAt) > 0.35 {
                        lastSwipeTurnAt = now
                        let stepLeft = swipeAccumulatedX > 0
                        swipeAccumulatedX = 0
                        onSpatialStep?(stepLeft)
                        return nil
                    }
                }
                return event

            default:
                return event
            }
        }

        private func canPan(scrollView: NSScrollView) -> Bool {
            guard let doc = scrollView.documentView else { return false }
            let clipSize = scrollView.contentView.bounds.size
            return doc.bounds.width > clipSize.width + 1 || doc.bounds.height > clipSize.height + 1
        }

        private func canPanHorizontally(scrollView: NSScrollView, deltaX: CGFloat) -> Bool {
            guard let doc = scrollView.documentView else { return false }
            let clip = scrollView.contentView.bounds
            let maxX = max(0, doc.bounds.width - clip.width)
            guard maxX > 2 else { return false }
            if deltaX > 0 {
                return clip.minX > 1
            } else {
                return clip.minX < maxX - 1
            }
        }
    }
}
