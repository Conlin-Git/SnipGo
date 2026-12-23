import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 贴纸面板：全部表情和自己添加的图片
final class StampPicker: HUDBackgroundView {
    static let size = NSSize(width: 372, height: 300)

    init(onPick: @escaping (StampChoice) -> Void, onClose: @escaping () -> Void) {
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        layer?.backgroundColor = ToolbarStyle.background.cgColor
        layer?.borderColor = ToolbarStyle.border.cgColor
        layer?.cornerRadius = 14
        let host = NSHostingView(rootView: StampPickerView(onPick: onPick, onClose: onClose) { [weak self] in self?.window })
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError() }
}

private struct StampPickerView: View {
    let onPick: (StampChoice) -> Void
    let onClose: () -> Void
    let window: () -> NSWindow?
    @State private var showsPictures = false
    @State private var pictures: [StickerImage] = []
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Picker("", selection: $showsPictures) {
                    Text("表情").tag(false)
                    Text("我的图片").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                if showsPictures { Button("添加图片…", action: add) }
                Button(action: onClose) { Image(systemName: "xmark") }.buttonStyle(.plain).help("关闭")
            }
            if showsPictures { gallery } else { emojis }
        }
        .padding(12)
        .environment(\.colorScheme, .dark)
        .task {
            // 最多几十张图，读取放在后台；等待时刚添加的排在前面
            let saved = await Task.detached(priority: .userInitiated) { StickerStore.all() }.value
            pictures += saved.filter { !pictures.contains($0) }
        }
    }

    private var emojis: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(30), spacing: 4), count: 10), alignment: .leading, spacing: 4, pinnedViews: .sectionHeaders) {
                ForEach(EmojiCatalog.groups, id: \.title) { group in
                    Section {
                        ForEach(group.items, id: \.self) { emoji in
                            Button { onPick(.emoji(emoji)) } label: { Text(emoji).font(.system(size: 21)).frame(width: 30, height: 30).contentShape(.rect) }
                                .buttonStyle(.plain)
                        }
                    } header: {
                        Text(group.title).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 3).background(Color(white: 0.06))
                    }
                }
            }
        }
    }

    @ViewBuilder private var gallery: some View {
        if let problem { Text(problem).font(.caption).foregroundStyle(.orange) }
        if pictures.isEmpty {
            Text("还没有图片贴纸。\n添加公司标志、签名或常用图标后，可以在每张截图里直接使用。")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(64), spacing: 6), count: 5), spacing: 6) {
                    ForEach(pictures, id: \.id) { picture in
                        Button { onPick(.picture(picture)) } label: {
                            Image(decorative: picture.image, scale: 1).resizable().scaledToFit().padding(6).frame(width: 64, height: 64)
                                .background(Color.white.opacity(0.08), in: .rect(cornerRadius: 8)).contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .contextMenu { Button("删除") { StickerStore.remove(picture); pictures.removeAll { $0 == picture } } }
                    }
                }
            }
        }
    }

    private func add() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.message = "选择要当作贴纸的图片，透明背景的 PNG 效果最好"
        if let level = window()?.level { panel.level = NSWindow.Level(rawValue: level.rawValue + 1) }   // 盖在截图遮罩上面
        guard panel.runModal() == .OK else { return }
        problem = nil
        for url in panel.urls {
            guard pictures.count < StickerStore.maximum else { problem = "最多保存 \(StickerStore.maximum) 张，右键可以删除不用的"; break }
            do { pictures.insert(try StickerStore.add(url), at: 0) } catch { problem = "「\(url.lastPathComponent)」\(error.localizedDescription)" }
        }
        window()?.makeKeyAndOrderFront(nil)
    }
}
