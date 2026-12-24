import SwiftUI
import AppKit

struct ControlCenterView: View {
    @State private var statuses: [ToolActionID: Bool] = QuickActionInstaller.installedStatus()
    @State private var bannerText: String?
    @State private var isErrorBanner: Bool = false

    let onRunActionManually: (ToolActionID) -> Void
    let onClose: () -> Void

    private var allInstalled: Bool {
        ActionRegistry.all.allSatisfy { statuses[$0.id] == true }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "wrench.and.screwdriver.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.tint)
                Text("Tool4Everything")
                    .font(.system(size: 14, weight: .bold))
                Spacer()
                Circle()
                    .fill(allInstalled ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(allInstalled ? "访达快速操作已就绪" : "部分未安装")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 7) {
                ForEach(ActionRegistry.all) { item in
                    HStack(spacing: 8) {
                        Image(systemName: item.systemImageName)
                            .frame(width: 18)
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.menuTitle)
                                .font(.system(size: 12, weight: .medium))
                            Text(item.subtitle)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("试用…") {
                            onRunActionManually(item.id)
                        }
                        .controlSize(.mini)
                    }
                }
            }

            if let bannerText {
                Text(bannerText)
                    .font(.system(size: 11))
                    .foregroundStyle(isErrorBanner ? .red : .green)
            }

            Divider()

            HStack(spacing: 8) {
                Button("重新注册访达菜单") {
                    do {
                        try QuickActionInstaller.installAll()
                        statuses = QuickActionInstaller.installedStatus()
                        isErrorBanner = false
                        bannerText = "✓ 已同步至 ~/Library/Services"
                    } catch {
                        isErrorBanner = true
                        bannerText = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("打开服务目录") {
                    NSWorkspace.shared.open(QuickActionInstaller.servicesDirectory)
                }
                .controlSize(.small)

                Spacer()

                Button("退出") {
                    onClose()
                }
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
            }
        }
        .frame(width: 384)
        .padding(UIMetrics.windowPadding)
        .fixedSize(horizontal: true, vertical: true)
    }
}
