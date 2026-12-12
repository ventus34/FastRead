@preconcurrency import AppKit
import FastReadCore
import SwiftUI

struct TypographyPopoverView: View {
    @Bindable var session: ReaderSession
    @Environment(\.colorScheme) private var colorScheme
    private static let systemFamilies = NSFontManager.shared.availableFontFamilies.sorted()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Typography").font(.headline)
                Spacer(minLength: 0)
                scopePicker
            }
            .padding(16)

            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    themePicker
                    Divider()
                    fontPicker

                    slider("Font Size", $session.typography.fontSize, in: 10...40, step: 1,
                           display: "\(Int(session.typography.fontSize)) pt")
                    slider("Line Height", $session.typography.lineHeight, in: 1.1...2.2, step: 0.05,
                           display: session.typography.lineHeight.formatted(.number.precision(.fractionLength(2))))
                    slider("Paragraph Gap", $session.typography.paragraphSpacing, in: 0...32, step: 2,
                           display: "\(Int(session.typography.paragraphSpacing)) px")

                    Divider()
                    slider("Side Margins", $session.typography.horizontalMargin, in: 16...120, step: 4,
                           display: "\(Int(session.typography.horizontalMargin)) px")
                    slider("Column Width", $session.typography.maxColumnWidth, in: 420...1000, step: 20,
                           display: "\(Int(session.typography.maxColumnWidth)) px")

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Alignment").font(.subheadline.weight(.medium))
                        Picker("Alignment", selection: $session.typography.alignment) {
                            ForEach(TextAlignmentMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        Toggle("Two Columns in Page View", isOn: $session.typography.twoColumnPaginated)
                            .disabled(session.layout == .continuous)
                        Toggle("Hyphenation", isOn: $session.typography.hyphenation)
                        Toggle("Override Publisher Styles", isOn: $session.typography.overridePublisherStyles)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            .frame(height: 388)
            Divider()
            HStack {
                Spacer()
                Button("Reset to Defaults") { session.typography = .default }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
        }
        .frame(width: 356)
    }

    private var scopePicker: some View {
        HStack(spacing: 2) {
            scopeButton("Global", perBook: false)
            scopeButton("This Book", perBook: true)
        }
        .padding(2)
        .background(.secondary.opacity(0.14), in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Settings Scope")
    }

    private func scopeButton(_ title: LocalizedStringKey, perBook: Bool) -> some View {
        let selected = session.usePerDocumentTypography == perBook
        return Button {
            session.usePerDocumentTypography = perBook
        } label: {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(selected ? Color.accentColor.opacity(0.25) : .clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var themePicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Theme").font(.subheadline.weight(.medium))
            HStack(spacing: 8) {
                ForEach(ReaderTheme.allCases) { theme in
                    let palette = EPUBReaderPalette(theme: theme, systemIsDark: colorScheme == .dark)
                    let selected = session.typography.theme == theme
                    Button {
                        session.typography.theme = theme
                    } label: {
                        VStack(spacing: 5) {
                            Text("Aa")
                                .font(.system(.body, design: .serif).weight(.medium))
                                .foregroundStyle(Color(nsColor: palette.foregroundColor))
                                .frame(maxWidth: .infinity)
                                .frame(height: 32)
                                .background(Color(nsColor: palette.backgroundColor), in: RoundedRectangle(cornerRadius: 6))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 6)
                                        .strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.35),
                                                      lineWidth: selected ? 2 : 1)
                                }
                            Text(theme.displayName).font(.caption)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(theme.displayName)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private var fontPicker: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Font").font(.subheadline.weight(.medium))
            Picker("Font", selection: $session.typography.fontFamily) {
                Text("Publisher Default").tag(nil as String?)
                Divider()
                ForEach(Self.systemFamilies, id: \.self) { family in
                    Text(family).tag(Optional(family))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func slider(
        _ title: String, _ value: Binding<Double>, in range: ClosedRange<Double>, step: Double, display: String
    ) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(display)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline)
            Slider(value: value, in: range, step: step)
                .accessibilityLabel(title)
                .accessibilityValue(display)
        }
    }
}
