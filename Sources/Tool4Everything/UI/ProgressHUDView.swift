import SwiftUI

@MainActor
final class ProgressHUDModel: ObservableObject {
    enum Phase {
        case running
        case succeeded
        case failed
    }

    @Published var progress: Double = 0.02
    @Published var message: String = "准备处理…"
    @Published var phase: Phase = .running
}

struct ProgressHUDView: View {
    @ObservedObject var model: ProgressHUDModel
    let onCancelOrClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                statusIcon
                Text(model.message)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(model.phase == .failed ? Color.red : Color.primary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if model.phase == .running {
                    Text("\(Int((model.progress * 100).rounded()))%")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if model.phase == .running {
                ProgressView(value: min(1.0, max(0.0, model.progress)), total: 1.0)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
            }

            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(model.phase == .running ? "取消" : "关闭") {
                    onCancelOrClose()
                }
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
            }
        }
        .frame(width: 304)
        .padding(UIMetrics.windowPadding)
        .fixedSize(horizontal: true, vertical: true)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch model.phase {
        case .running:
            ProgressView()
                .controlSize(.small)
                .frame(width: 15, height: 15)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.system(size: 15))
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.system(size: 15))
        }
    }
}
