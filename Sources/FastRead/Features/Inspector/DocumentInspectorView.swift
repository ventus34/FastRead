@preconcurrency import AppKit
import FastReadCore
import SwiftUI

struct DocumentInspectorView: View {
    let session: ReaderSession
    @Environment(\.dismiss) private var dismiss
    @State private var info: DocumentTechnicalInfo?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Document Info")
                    .font(.headline)
                Spacer()
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([session.sourceURL])
                }
                .controlSize(.small)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()

            Divider()

            if let info {
                Form {
                    Section("Book & File") {
                        row("Title", info.title)
                        if let author = info.author { row("Author", author) }
                        if let series = info.series {
                            row("Series", info.volume.map { "\(series) · Vol. \($0)" } ?? series)
                        }
                        if let language = info.language { row("Language", language) }
                        row("Format", info.format.displayName)
                        if let epubVersion = info.epubVersion { row("EPUB Spec", epubVersion) }
                        row("Pages / Sections", "\(info.pageCount)")
                        row("File Size", ByteCountFormatter.string(fromByteCount: Int64(clamping: info.fileSizeBytes), countStyle: .file))
                        row("Modified", Date(timeIntervalSince1970: info.modificationTimestamp).formatted(date: .abbreviated, time: .shortened))
                        row("Path", (info.canonicalPath as NSString).abbreviatingWithTildeInPath)
                    }

                    Section("Current Page / Section") {
                        row("Position", info.currentPageLabel)
                        if let dims = info.currentPageDimensions { row("Dimensions", dims) }
                        if let codec = info.currentPageCodec { row("Encoding / Codec", codec) }
                        if let colorSpace = info.currentPageColorSpace { row("Color Space", colorSpace) }
                        if let byteSize = info.currentPageByteSize {
                            row("Asset Size", ByteCountFormatter.string(fromByteCount: Int64(clamping: byteSize), countStyle: .file))
                        }
                        if let wide = info.isCurrentPageWide {
                            row("Wide Spread", wide ? "Yes" : "No")
                        }
                    }

                    if !info.epubEmbeddedFonts.isEmpty {
                        Section("Embedded Fonts (\(info.epubEmbeddedFonts.count))") {
                            ForEach(info.epubEmbeddedFonts, id: \.self) { font in
                                Text(font)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            } else {
                ProgressView("Inspecting document…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 480, height: 520)
        .task {
            info = await session.inspectDocumentInfo()
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 130, alignment: .leading)
            Spacer(minLength: 8)
            Text(value)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .font(.callout)
    }
}
