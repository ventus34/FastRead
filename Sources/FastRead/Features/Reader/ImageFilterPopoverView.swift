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
                if !session.imageFilter.isIdentity {
                    Button("Reset") {
                        session.imageFilter = .default
                    }
                    .controlSize(.small)
                }
            }

            Picker("Color Mode", selection: $session.imageFilter.colorMode) {
                ForEach(ImageColorMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)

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
            }

            Text("Non-destructive preview only. Exports always use clean source pages.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 340)
    }
}
