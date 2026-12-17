import AppKit
import SwiftUI

/// 应用与作者信息
enum AppInfo {
    static let name = "SnipGo"
    static let repositoryURL = URL(string: "https://github.com/Conlin-Git/SnipGo")!
    static let issuesURL = URL(string: "https://github.com/Conlin-Git/SnipGo/issues")!
    static let author = "Conlin"
    static let authorGitHub = "Conlin-Git"
    static let authorURL = URL(string: "https://github.com/Conlin-Git")!

    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    static var copyright: String {
        let year = Calendar.current.component(.year, from: Date())
        return "© \(year) \(author)"
    }
}

struct AboutView: View {
    @AppStorage("ConlinAutomaticUpdateChecks") private var automatic = true
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                .resizable()
                .interpolation(.high)
                .frame(width: 112, height: 112)
                .padding(.bottom, 10)

            Text(AppInfo.name)
                .font(.system(size: 26, weight: .semibold))
            Text("版本 \(AppInfo.version)")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            if UpdateSchedule.hosted {
                Text("请从音羽的工具设置中检查更新。").padding(.top, 10)
            } else {
                updateRow.padding(.top, 10)
                Toggle("每天自动检查更新", isOn: $automatic)
                    .onChange(of: automatic) { _, _ in updater.schedule.reschedule() }
            }
            Text("macOS 菜单栏截图工具：截图 · 圈图标注 · 马赛克 · 滚动长图 · 钉图 · 录视频")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 12)

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 16) {
                infoRow("作者:") {
                    Text(AppInfo.author)
                }
                infoRow("GitHub:") {
                    Link("@\(AppInfo.authorGitHub)", destination: AppInfo.authorURL)
                }
                infoRow("项目地址:") {
                    HStack(spacing: 8) {
                        Link(AppInfo.repositoryURL.absoluteString, destination: AppInfo.repositoryURL)
                        Button {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(AppInfo.repositoryURL.absoluteString, forType: .string)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .help("复制项目地址")
                    }
                }
                infoRow("问题反馈:") {
                    Link("GitHub Issues", destination: AppInfo.issuesURL)
                }
            }
            .font(.system(size: 14))
            .padding(.top, 28)

            Text(AppInfo.copyright)
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
                .padding(.top, 30)
        }
        .padding(.horizontal, 60)
        .padding(.top, 32)
        .padding(.bottom, 32)
        .frame(width: 640)
    }

    /// 检查更新按钮与状态
    private var updateRow: some View {
        HStack(spacing: 8) {
            switch updater.state {
            case .checking:
                ProgressView().controlSize(.small)
                Text("正在检查更新…").foregroundStyle(.secondary)
            case .downloading(let p):
                Button("取消") { updater.cancelDownload() }
                ProgressView(value: p).frame(width: 140)
                Text("正在下载 \(Int(p * 100))%").foregroundStyle(.secondary).monospacedDigit()
            case .installing:
                ProgressView().controlSize(.small)
                Text("正在安装，完成后自动重新打开…").foregroundStyle(.secondary)
            case .available(let r):
                Text("发现新版本 \(r.version)").foregroundStyle(.secondary)
                Button("立即更新") { updater.download(r) }
            case .upToDate:
                Text("已是最新版本").foregroundStyle(.secondary)
                Button("检查更新") { updater.check() }
            case .failed(let message):
                Text(message).foregroundStyle(.red).lineLimit(2).frame(maxWidth: 360)
                Button("重试") { updater.check() }
            case .idle:
                Button("检查更新") { updater.check() }
            }
        }
        .font(.system(size: 13))
        .frame(minHeight: 24)
    }

    @ViewBuilder
    private func infoRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        GridRow {
            Text(label)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 130, alignment: .trailing)
                .gridColumnAlignment(.trailing)
            content()
                .gridColumnAlignment(.leading)
        }
    }
}
