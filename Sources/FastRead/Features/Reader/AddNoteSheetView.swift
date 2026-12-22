import FastReadCore
import SwiftUI

struct AddNoteDraft: Identifiable {
    let id = UUID()
    let quote: String
    let textOffset: Int?
    let textLength: Int?
}

struct AddNoteSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var quote: String
    @State private var note = ""
    @State private var color: AnnotationColor = .yellow
    let onSave: (String, String, AnnotationColor) -> Void

    init(initialQuote: String, onSave: @escaping (String, String, AnnotationColor) -> Void) {
        _quote = State(initialValue: initialQuote)
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Highlight / Note")
                .font(.headline)

            Picker("Color", selection: $color) {
                ForEach(AnnotationColor.allCases) { item in
                    Text(item.displayName).tag(item)
                }
            }
            .pickerStyle(.segmented)

            VStack(alignment: .leading, spacing: 4) {
                Text("Excerpt / Quote (optional)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Selected text or quote…", text: $quote, axis: .vertical)
                    .lineLimit(2...4)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Note")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $note)
                    .font(.callout)
                    .frame(height: 110)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color.secondary.opacity(0.25))
                    )
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(quote, note, color)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                          note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 400)
    }
}
