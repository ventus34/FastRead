import FastReadCore
import SwiftUI

struct ImageFilterPopoverView: View {
    @Bindable var session: ReaderSession

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Image & Page Filters")
                    .font(.headline)
                Spacer()
                Button("Reset") {
                    session.imageFilter = .default
                }
                .controlSize(.small)
                .disabled(session.imageFilter.isIdentity)
            }

            HStack {
                Text("Color Mode")
                    .font(.subheadline)
                Spacer()
                Picker("Color Mode", selection: $session.imageFilter.colorMode) {
                    ForEach(ImageColorMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Brightness")
                    Spacer()
                    Text("\(Int((session.imageFilter.brightness * 100).rounded()))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.subheadline)
                Slider(value: $session.imageFilter.brightness, in: -0.4...0.4, step: 0.02)
                    .accessibilityLabel("Brightness")
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Contrast")
                    Spacer()
                    Text("\(Int((session.imageFilter.contrast * 100).rounded()))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.subheadline)
                Slider(value: $session.imageFilter.contrast, in: 0.6...1.6, step: 0.05)
                    .accessibilityLabel("Contrast")
            }

            Text("Exports use unfiltered pages.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 340)
    }
}
