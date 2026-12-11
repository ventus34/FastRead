@preconcurrency import AppKit
import FastReadCore
import SwiftUI

enum SidebarTab: String, CaseIterable, Identifiable {
    case thumbnails = "Pages"
    case contents = "Contents"
    case bookmarks = "Bookmarks"

    var id: String { rawValue }
}

struct SidebarView: View {
    @Bindable var session: ReaderSession
    let onOpenExportSelected: (Set<Int>) -> Void
    let onOpenIllustrations: () -> Void

    @State private var selectedTab: SidebarTab = .thumbnails
    @State private var thumbnails: [Int: NSImage] = [:]
    @State private var inFlightThumbnails: Set<Int> = []
    @State private var visibleThumbnailIndices: Set<Int> = []

    var availableTabs: [SidebarTab] {
        var tabs: [SidebarTab] = []
        if session.capabilities.supportsThumbnails {
            tabs.append(.thumbnails)
        }
        if session.capabilities.supportsTOC {
            tabs.append(.contents)
        }
        if session.capabilities.supportsBookmarks {
            tabs.append(.bookmarks)
        }
        return tabs
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $selectedTab) {
                ForEach(availableTabs) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(10)

            Divider()

            switch selectedTab {
            case .thumbnails:
                thumbnailsView
            case .contents:
                tocView
            case .bookmarks:
                bookmarksView
            }

            if session.capabilities.supportsIllustrations {
                Divider()
                Button {
                    onOpenIllustrations()
                } label: {
                    Label("Illustrations Only…", systemImage: "photo.on.rectangle.angled")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .padding(10)
            }
        }
        .onAppear {
            if !availableTabs.contains(selectedTab), let first = availableTabs.first {
                selectedTab = first
            }
        }
    }

    private var thumbnailsView: some View {
        VStack(spacing: 0) {
            if !session.selectedSidebarPageIndices.isEmpty {
                HStack {
                    Text("\(session.selectedSidebarPageIndices.count) selected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Export…") {
                        onOpenExportSelected(session.selectedSidebarPageIndices)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    Button("Clear") {
                        session.selectedSidebarPageIndices.removeAll()
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                Divider()
            }

            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(0..<session.totalPages, id: \.self) { idx in
                        let isCurrent = session.currentSpread?.contains(idx) ?? (session.currentPageIndex == idx)
                        let isSelected = session.selectedSidebarPageIndices.contains(idx)
                        Button {
                            if NSEvent.modifierFlags.contains(.command) {
                                if isSelected {
                                    session.selectedSidebarPageIndices.remove(idx)
                                } else {
                                    session.selectedSidebarPageIndices.insert(idx)
                                }
                            } else if NSEvent.modifierFlags.contains(.shift),
                                      let anchor = session.selectedSidebarPageIndices.min() {
                                let lo = min(anchor, idx)
                                let hi = max(anchor, idx)
                                session.selectedSidebarPageIndices.formUnion(lo...hi)
                            } else {
                                session.jumpToPage(idx)
                            }
                        } label: {
                            VStack(spacing: 4) {
                                ZStack {
                                    if let nsImg = thumbnails[idx] {
                                        Image(nsImage: nsImg)
                                            .resizable()
                                            .aspectRatio(contentMode: .fit)
                                            .frame(height: 136)
                                            .clipShape(RoundedRectangle(cornerRadius: 4))
                                    } else {
                                        RoundedRectangle(cornerRadius: 4)
                                            .fill(Color.secondary.opacity(0.1))
                                            .frame(width: 96, height: 136)
                                            .onAppear { loadThumbnail(for: idx) }
                                    }
                                }
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4)
                                        .stroke(
                                            isSelected ? Color.accentColor : (isCurrent ? Color.primary.opacity(0.75) : Color.clear),
                                            lineWidth: isSelected ? 2.5 : 1.5
                                        )
                                )
                                .onAppear {
                                    visibleThumbnailIndices.insert(idx)
                                    loadThumbnail(for: idx)
                                }
                                .onDisappear {
                                    visibleThumbnailIndices.remove(idx)
                                    pruneOffscreenThumbnailsIfNeeded()
                                }

                                Text("Page \(idx + 1)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(isCurrent ? .primary : .secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(10)
            }
        }
    }

    private var tocView: some View {
        List(session.toc, children: \.optionalChildren) { item in
            Button {
                session.applyLocator(item.locator)
            } label: {
                Text(item.title)
                    .font(.callout)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
        }
        .listStyle(.sidebar)
    }

    private var bookmarksView: some View {
        Group {
            if session.bookmarks.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "bookmark")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                    Text("No Bookmarks")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text("Press ⌘B to bookmark the current position.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .padding()
            } else {
                List {
                    ForEach(session.bookmarks) { bm in
                        HStack {
                            Button {
                                session.applyLocator(bm.locator)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bm.title)
                                        .font(.callout)
                                    Text(bm.createdAt, style: .date)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .buttonStyle(.plain)
                            Spacer()
                            Button {
                                session.removeBookmark(bm)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private func pruneOffscreenThumbnailsIfNeeded() {
        let maxViewResidentThumbnails = 120
        guard thumbnails.count > maxViewResidentThumbnails else { return }
        for key in Array(thumbnails.keys) where !visibleThumbnailIndices.contains(key) {
            thumbnails.removeValue(forKey: key)
            if thumbnails.count <= maxViewResidentThumbnails / 2 {
                break
            }
        }
    }

    private func loadThumbnail(for index: Int) {
        guard thumbnails[index] == nil, !inFlightThumbnails.contains(index) else { return }
        inFlightThumbnails.insert(index)
        Task {
            defer { inFlightThumbnails.remove(index) }
            let cg: CGImage?
            switch session.engine {
            case .image(let img):
                cg = try? await img.thumbnail(at: index, maxPixelSize: 220)
            case .pdf(let pdf):
                cg = try? await pdf.thumbnail(at: index, maxPixelSize: 220)
            case .epub(let epub):
                cg = try? await epub.fixedImageThumbnail(atSpineIndex: index, maxPixelSize: 220)
            }
            if let cg {
                thumbnails[index] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                pruneOffscreenThumbnailsIfNeeded()
            }
        }
    }
}

private extension TOCItem {
    var optionalChildren: [TOCItem]? {
        children.isEmpty ? nil : children
    }
}
