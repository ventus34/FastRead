@preconcurrency import AppKit
import FastReadCore
import SwiftUI

struct TypographyPopoverView: View {
    @Bindable var session: ReaderSession
    private let systemFamilies: [String] = NSFontManager.shared.availableFontFamilies.sorted()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Typography")
                        .font(.headline)
                    Spacer()
                    Picker("Scope", selection: $session.usePerDocumentTypography) {
                        Text("Global").tag(false)
                        Text("This Book").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 150)
                }

                // Theme swatches
                VStack(alignment: .leading, spacing: 6) {
                    Text("Theme")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        ForEach(ReaderTheme.allCases) { theme in
                            Button {
                                session.typography.theme = theme
                            } label: {
                                VStack(spacing: 4) {
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(swatchColor(for: theme))
                                        .frame(width: 44, height: 28)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6)
                                                .stroke(session.typography.theme == theme ? Color.accentColor : Color.secondary.opacity(0.35), lineWidth: session.typography.theme == theme ? 2 : 1)
                                        )
                                    Text(theme.displayName)
                                        .font(.caption2)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Divider()

                // Font family & publisher style override
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Override Publisher Styles", isOn: $session.typography.overridePublisherStyles)
                    Toggle("Two-Column Paginated View", isOn: $session.typography.twoColumnPaginated)
                        .disabled(session.layout == .continuous)

                    HStack {
                        Text("Font")
                            .frame(width: 90, alignment: .leading)
                        Picker("Font", selection: Binding(
                            get: { session.typography.fontFamily ?? "__publisher__" },
                            set: { session.typography.fontFamily = ($0 == "__publisher__") ? nil : $0 }
                        )) {
                            Text("Publisher Default").tag("__publisher__")
                            Divider()
                            ForEach(systemFamilies, id: \.self) { family in
                                Text(family).tag(family)
                            }
                        }
                        .labelsHidden()
                    }
                }

                Divider()

                sliderRow(
                    title: "Font Size",
                    value: $session.typography.fontSize,
                    range: 12...36,
                    step: 1,
                    display: "\(Int(session.typography.fontSize)) pt"
                )
                sliderRow(
                    title: "Line Height",
                    value: $session.typography.lineHeight,
                    range: 1.1...2.2,
                    step: 0.05,
                    display: String(format: "%.2f", session.typography.lineHeight)
                )
                sliderRow(
                    title: "Paragraph Gap",
                    value: $session.typography.paragraphSpacing,
                    range: 0...32,
                    step: 2,
                    display: "\(Int(session.typography.paragraphSpacing)) px"
                )
                sliderRow(
                    title: "Margins",
                    value: $session.typography.horizontalMargin,
                    range: 16...120,
                    step: 4,
                    display: "\(Int(session.typography.horizontalMargin)) px"
                )
                sliderRow(
                    title: "Column Width",
                    value: $session.typography.maxColumnWidth,
                    range: 420...1000,
                    step: 20,
                    display: "\(Int(session.typography.maxColumnWidth)) px"
                )

                HStack {
                    Text("Alignment")
                        .frame(width: 90, alignment: .leading)
                    Picker("", selection: $session.typography.alignment) {
                        ForEach(TextAlignmentMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Toggle("Hyphenation", isOn: $session.typography.hyphenation)

                HStack {
                    Spacer()
                    Button("Reset to Defaults") {
                        session.typography = .default
                    }
                    .controlSize(.small)
                }
            }
            .padding(16)
        }
        .frame(width: 340, height: 480)
    }

    private func sliderRow(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        display: String
    ) -> some View {
        HStack {
            Text(title)
                .font(.caption)
                .frame(width: 90, alignment: .leading)
            Slider(value: value, in: range, step: step)
            Text(display)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .trailing)
        }
    }

    private func swatchColor(for theme: ReaderTheme) -> Color {
        switch theme {
        case .system: return Color(nsColor: .windowBackgroundColor)
        case .paper: return Color(red: 0.98, green: 0.97, blue: 0.95)
        case .sepia: return Color(red: 0.96, green: 0.93, blue: 0.85)
        case .dark: return Color(red: 0.12, green: 0.12, blue: 0.13)
        case .oled: return .black
        }
    }
}
