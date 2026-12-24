import SwiftUI

enum SplitPreset: String, CaseIterable, Identifiable {
    case none = "不分卷"
    case mb10 = "10 MB"
    case mb100 = "100 MB"
    case mb500 = "500 MB"
    case gb2 = "2 GB"
    case custom = "自定义"

    var id: String { rawValue }

    func sizeInMB(customText: String) -> Int? {
        switch self {
        case .none: return nil
        case .mb10: return 10
        case .mb100: return 100
        case .mb500: return 500
        case .gb2: return 2048
        case .custom:
            let val = Int(customText.trimmingCharacters(in: .whitespaces)) ?? 0
            return val > 0 ? val : nil
        }
    }
}

struct ArchiveCompressView: View {
    let itemSummary: String
    let onConfirm: (ArchiveCompressOptions) -> Void
    let onCancel: () -> Void

    @State private var format: ArchiveFormat = .sevenZip
    @State private var password: String = ""
    @State private var splitPreset: SplitPreset = .none
    @State private var customSplitMB: String = "50"
    @State private var errorHint: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "archivebox.fill")
                    .foregroundStyle(.tint)
                Text("压缩 · \(itemSummary)")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text(".\(format.fileExtension)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            // Full-width edge-aligned 5-format segmented bar
            HStack(spacing: 3) {
                ForEach(ArchiveFormat.allCases) { fmt in
                    let isSelected = (format == fmt)
                    Button {
                        format = fmt
                    } label: {
                        Text(fmt.displayName)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(isSelected ? Color.accentColor : Color.clear)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )

            HStack(spacing: 8) {
                Text("加密")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, alignment: .leading)
                SecureField("密码 (留空不加密)", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
            }

            HStack(spacing: 8) {
                Text("分卷")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, alignment: .leading)

                Menu {
                    ForEach(SplitPreset.allCases) { preset in
                        Button(preset.rawValue) {
                            splitPreset = preset
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(splitPreset.rawValue)
                            .font(.system(size: 12))
                        Spacer(minLength: 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .controlSize(.small)
                .frame(maxWidth: .infinity)

                if splitPreset == .custom {
                    HStack(spacing: 4) {
                        TextField("MB", text: $customSplitMB)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .frame(width: 56)
                        Text("MB")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let errorHint {
                Text(errorHint)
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

                Button("开始压缩") {
                    submit()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: 324)
        .padding(UIMetrics.windowPadding)
        .fixedSize(horizontal: true, vertical: true)
    }

    private func submit() {
        if splitPreset == .custom {
            guard let mb = Int(customSplitMB.trimmingCharacters(in: .whitespaces)), mb >= 1 else {
                errorHint = "请输入 >= 1 的分卷大小 (MB)"
                return
            }
            onConfirm(ArchiveCompressOptions(format: format, password: password, splitSizeMB: mb))
            return
        }
        let splitMB = splitPreset.sizeInMB(customText: customSplitMB)
        onConfirm(ArchiveCompressOptions(format: format, password: password, splitSizeMB: splitMB))
    }
}
