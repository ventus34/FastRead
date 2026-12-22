import FastReadCore
import SwiftUI

struct SettingsView: View {
    @Bindable private var preferences = AppPreferences.shared

    var body: some View {
        Form {
            Section("Reading Defaults") {
                Picker("Default Layout", selection: $preferences.data.defaultLayout) {
                    ForEach(ReadingLayout.allCases, id: \.self) { layout in
                        Text(layout.displayName).tag(layout)
                    }
                }

                Toggle("Treat Cover Page as Standalone in Double Mode", isOn: $preferences.data.defaultCoverStandalone)
                Toggle("Lock Uniform Margin Crop by Default", isOn: $preferences.data.defaultUniformMarginCrop)
                Toggle("Click Left / Right Page Edges to Turn Pages", isOn: $preferences.data.clickEdgesToTurnPages)
            }

            Section("Session & Windows") {
                Toggle("Reopen Last Open Books on Launch", isOn: $preferences.data.reopenLastSession)
            }

            Section("Export Defaults") {
                Picker("Default Export Format", selection: $preferences.data.lastExportFormat) {
                    Text("PNG").tag(ExportImageFormat.png)
                    Text("JPEG").tag(ExportImageFormat.jpeg)
                    Text("TIFF").tag(ExportImageFormat.tiff)
                }
                .pickerStyle(.segmented)

                HStack {
                    Text("JPEG Quality")
                    Slider(value: $preferences.data.lastExportJPEGQuality, in: 0.4...1.0, step: 0.02)
                    Text("\(Int((preferences.data.lastExportJPEGQuality * 100).rounded()))%")
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }

                Picker("Default PDF Export DPI", selection: $preferences.data.lastExportPDFDPI) {
                    Text("72 DPI").tag(72.0)
                    Text("150 DPI").tag(150.0)
                    Text("300 DPI").tag(300.0)
                    Text("600 DPI").tag(600.0)
                }
            }

            Section {
                HStack {
                    Spacer()
                    Button("Reset Preferences to Defaults") {
                        preferences.resetToDefaults()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 400)
    }
}
