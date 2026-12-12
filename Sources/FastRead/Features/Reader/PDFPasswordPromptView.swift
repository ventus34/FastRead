import SwiftUI

struct PDFPasswordPromptView: View {
    let filename: String
    let errorMessage: String?
    let onUnlock: (String) -> Void

    @State private var password = ""

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.doc")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)

            VStack(spacing: 6) {
                Text("Password Required")
                    .font(.title3.weight(.semibold))
                Text("Enter the password to open \"\(filename)\". Passwords are kept only in memory and never saved.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }

            SecureField("PDF Password", text: $password)
                .textFieldStyle(.roundedBorder)
                .frame(width: 260)
                .onSubmit {
                    if !password.isEmpty { onUnlock(password) }
                }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Button("Unlock PDF") {
                onUnlock(password)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(password.isEmpty)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
