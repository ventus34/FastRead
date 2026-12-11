@preconcurrency import AppKit
import FastReadCore
import SwiftUI

struct PDFReaderCanvasView: View {
    @Bindable var session: ReaderSession
    let onExportPage: (Int) -> Void
    let onExportCurrentSpread: () -> Void

    @State private var renderedPages: [Int: NSImage] = [:]

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(nsColor: .windowBackgroundColor)

                if session.layout == .continuous {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 14) {
                                ForEach(0..<session.totalPages, id: \.self) { idx in
                                    pdfPageView(pageIndex: idx, availableSize: CGSize(width: max(120, geo.size.width - 32), height: max(200, geo.size.height)))
                                        .id(idx)
                                        .onAppear {
                                            renderIfNeeded(pageIndex: idx)
                                            session.currentPageIndex = idx
                                        }
                                }
                            }
                            .padding(.vertical, 12)
                        }
                        .onAppear {
                            proxy.scrollTo(session.currentPageIndex, anchor: .top)
                        }
                    }
                } else if let spread = session.currentSpread {
                    let indices = spread.visualIndices(direction: session.direction)
                    ScrollView([.horizontal, .vertical]) {
                        HStack(spacing: 8) {
                            ForEach(indices, id: \.self) { idx in
                                pdfPageView(
                                    pageIndex: idx,
                                    availableSize: CGSize(
                                        width: indices.count == 2 ? max(120, (geo.size.width - 32) / 2) : max(120, geo.size.width - 20),
                                        height: max(120, geo.size.height - 20)
                                    )
                                )
                            }
                        }
                        .frame(minWidth: geo.size.width, minHeight: geo.size.height)
                    }
                }
            }
        }
        .onChange(of: session.currentSpreadIndex) { _, _ in
            preloadVisible()
        }
        .task {
            preloadVisible()
        }
    }

    @ViewBuilder
    private func pdfPageView(pageIndex: Int, availableSize: CGSize) -> some View {
        if let nsImage = renderedPages[pageIndex] {
            let size = computeTargetSize(imageSize: nsImage.size, availableSize: availableSize)
            Image(nsImage: nsImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size.width, height: size.height)
                .shadow(color: .black.opacity(0.15), radius: 4, y: 1)
                .contextMenu {
                    Button("Export Rendered Page…") { onExportPage(pageIndex) }
                    Button("Export Spread…") { onExportCurrentSpread() }
                    Divider()
                    Button("Copy Rendered Page to Clipboard") {
                        copyPage(pageIndex: pageIndex)
                    }
                    Button(session.effectiveWidePages.contains(pageIndex) ? "Treat as Normal Page" : "Treat as Wide Spread") {
                        session.toggleWideSpreadOverride(for: pageIndex)
                    }
                    Button("Toggle Bookmark") {
                        session.jumpToPage(pageIndex)
                        session.toggleBookmark()
                    }
                }
        } else {
            ZStack {
                Rectangle().fill(Color.secondary.opacity(0.08))
                ProgressView()
            }
            .frame(width: min(availableSize.width, 460), height: min(availableSize.height, 640))
            .onAppear { renderIfNeeded(pageIndex: pageIndex) }
        }
    }

    private func computeTargetSize(imageSize: CGSize, availableSize: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0 else { return availableSize }
        switch session.zoomMode {
        case .fitPage:
            let ratio = min(availableSize.width / imageSize.width, availableSize.height / imageSize.height)
            return CGSize(width: imageSize.width * ratio, height: imageSize.height * ratio)
        case .fitWidth:
            let ratio = availableSize.width / imageSize.width
            return CGSize(width: availableSize.width, height: imageSize.height * ratio)
        case .fitHeight:
            let ratio = availableSize.height / imageSize.height
            return CGSize(width: imageSize.width * ratio, height: availableSize.height)
        case .originalSize:
            return CGSize(width: imageSize.width / 2.0, height: imageSize.height / 2.0)
        case .custom(let factor):
            return CGSize(width: (imageSize.width / 2.0) * factor, height: (imageSize.height / 2.0) * factor)
        }
    }

    private func preloadVisible() {
        let indices = session.currentSpread?.logicalIndices ?? [session.currentPageIndex]
        for idx in indices {
            renderIfNeeded(pageIndex: idx)
        }
        if renderedPages.count > 12 {
            let keep = Set((max(0, session.currentPageIndex - 3)...min(session.totalPages - 1, session.currentPageIndex + 3)))
            renderedPages = renderedPages.filter { keep.contains($0.key) }
        }
    }

    private func renderIfNeeded(pageIndex: Int) {
        guard renderedPages[pageIndex] == nil, case .pdf(let pdfEngine) = session.engine else { return }
        Task {
            do {
                let cg = try await pdfEngine.renderPage(at: pageIndex, dpi: 144.0)
                renderedPages[pageIndex] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            } catch {
                session.errorBannerMessage = error.localizedDescription
            }
        }
    }

    private func copyPage(pageIndex: Int) {
        Task {
            if let cg = try? await session.renderExportImage(forPage: pageIndex, pdfDPI: 300) {
                let nsImg = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([nsImg])
            }
        }
    }
}
