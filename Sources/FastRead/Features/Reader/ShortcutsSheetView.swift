import SwiftUI

struct ShortcutsSheetView: View {
    @Environment(\.dismiss) private var dismiss

    private let sections: [(title: String, items: [(key: String, label: String)])] = [
        ("Navigation", [
            ("← / →", "Spatial previous / next page (respects LTR / RTL)"),
            ("↑ / ↓", "Smooth scroll in Continuous / Webtoon mode"),
            ("Space / ⇧ Space", "Next / Previous page"),
            ("Page Down / Page Up", "Next / Previous page or scroll step"),
            ("Home / End", "Jump to start / end of book"),
            ("⌘ [ / ⌘ ]", "Back / Forward in jump history"),
            ("⌘ G", "Go to page or section"),
            ("⌃ ⌘ [ / ⌃ ⌘ ]", "Previous / Next book in folder")
        ]),
        ("Reading Modes & View", [
            ("1 / 2 / 3 / 4", "Single / Double / Continuous / Webtoon layout"),
            ("D", "Toggle Single / Double page"),
            ("R", "Toggle LTR / RTL reading direction"),
            ("S", "Shift page pairing"),
            ("F", "Toggle Full Screen"),
            ("⌘ + / ⌘ - / ⌘ 0", "Zoom or text size in, out, reset"),
            ("0 / W / H", "Fit Page / Fit Width / Fit Height"),
            ("Hold Z", "200% Magnifier Loupe under cursor"),
            ("⌘ \\", "Hide / Show toolbar and navigation bar"),
            ("⌘ ⇧ T", "Toggle Sidebar")
        ]),
        ("Search, Notes & Export", [
            ("⌘ F", "Find in book"),
            ("⌘ B", "Toggle bookmark"),
            ("⌘ ⇧ H / ⌘ ⇧ N", "Highlight selection / Add note"),
            ("⌘ ⇧ I", "Illustrations Only (EPUB & PDF)"),
            ("⌘ I", "Document technical info"),
            ("⌘ E / ⌘ ⇧ E", "Export page / Export spread"),
            ("⌘ ⌥ E", "Quick save original to last folder"),
            ("⌘ ⇧ C", "Quick copy current page or spread"),
            ("Esc", "Close search, gallery, or overlays")
        ])
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Keyboard Shortcuts")
                    .font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(sections, id: \.title) { section in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(section.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(section.items, id: \.key) { item in
                                HStack {
                                    Text(item.label)
                                        .font(.callout)
                                    Spacer()
                                    Text(item.key)
                                        .font(.caption.monospaced().weight(.medium))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
                                }
                            }
                        }
                    }
                }
                .padding(18)
            }
        }
        .frame(width: 500, height: 540)
    }
}
