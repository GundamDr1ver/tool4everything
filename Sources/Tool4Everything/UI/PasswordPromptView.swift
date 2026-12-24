import SwiftUI

struct PasswordPromptView: View {
    let archiveName: String
    let errorMessage: String?
    let onConfirm: (String) -> Void
    let onCancel: () -> Void

    @State private var password: String = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .foregroundStyle(.orange)
                Text(archiveName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }

            SecureField("输入解压密码", text: $password)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(maxWidth: .infinity)
                .focused($isFocused)
                .onSubmit {
                    if !password.isEmpty {
                        onConfirm(password)
                    }
                }

            if let errorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
            }

            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("取消") {
                    onCancel()
                }
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)

                Button("解压") {
                    onConfirm(password)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(password.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: 276)
        .padding(UIMetrics.windowPadding)
        .fixedSize(horizontal: true, vertical: true)
        .onAppear {
            isFocused = true
        }
    }
}
