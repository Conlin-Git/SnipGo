import AppKit
import AVKit
import SwiftUI

/// 录完后的剪辑窗口。原录像存在工程里，成片在打开窗口前已经存好，直接关掉不会丢。
@MainActor
final class RecordingEditor: NSObject, NSWindowDelegate {
    private static var editors: [RecordingEditor] = []
    private static let projectLimit = 20

    private static var opening: Set<URL> = []

    static func canQuit() -> Bool { editors.allSatisfy { $0.canCloseProject() } }

    /// 打开录屏：剪过的接着上次的方案改，否则新建工程
    static func show(_ url: URL, info: RecordingInfo = RecordingInfo()) {
        let key = url.standardizedFileURL
        guard opening.insert(key).inserted else { return }
        Task {
            defer { opening.remove(key) }
            do {
                let package = try await RecordingStore.forEditing(url, info: info)
                open(package, url: url)
            } catch {
                CaptureCoordinator.showError("无法打开录屏", error)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    static func open(_ package: RecordingPackage, url: URL) {
        NSApp.activate(ignoringOtherApps: true)
        if let editor = editors.first(where: { $0.model.package.id == package.id }) { editor.window.makeKeyAndOrderFront(nil); return }
        let editor = RecordingEditor(package: package, url: url)
        editors.append(editor)
        editor.window.makeKeyAndOrderFront(nil)
        if opening.count <= 1 { RecordingStore.cleanUp(keeping: projectLimit, except: Set(editors.map(\.model.package.id))) }
    }

    let model: RecordingEditorModel
    private let window: EditorWindow

    private init(package: RecordingPackage, url: URL) {
        model = RecordingEditorModel(package: package, url: url)
        window = EditorWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.model = model
        window.title = url.lastPathComponent
        window.representedURL = url
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.delegate = self
        let host = NSHostingView(rootView: RecordingEditorView(model: model) { [weak window] title, url, edited in
            window?.title = title
            window?.representedURL = url
            window?.isDocumentEdited = edited
        })
        host.sizingOptions = []
        window.contentView = host
        window.contentMinSize = NSSize(width: 820, height: 540)
        window.center()
    }

    private func canCloseProject() -> Bool {
        guard !model.writeNow() else { return true }
        let alert = NSAlert()
        alert.messageText = "剪辑方案未能保存"
        alert.informativeText = "关闭后会丢失本次未写入的修改。请检查磁盘空间和写入权限后再试。"
        alert.addButton(withTitle: "返回剪辑")
        alert.addButton(withTitle: "放弃未写入的修改")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if model.isBusy { NSSound.beep(); return false }
        guard model.isDirty else { return canCloseProject() }
        model.player.pause()
        let alert = NSAlert()
        alert.messageText = "要把改动存进视频吗？"
        alert.informativeText = "不存储时视频保持原样，剪辑方案会留着，下次打开可以接着改。"
        alert.addButton(withTitle: "存储")
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "不存储")
        alert.beginSheetModal(for: window) { [weak self] choice in
            guard let self else { return }
            if choice == .alertFirstButtonReturn { model.save { [weak self] in self?.window.close() } }
            else if choice == .alertThirdButtonReturn, canCloseProject() { window.close() }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        model.close()
        Self.editors.removeAll { $0 === self }
    }
}

/// 剪辑快捷键。正在输入文字时不拦截。
private final class EditorWindow: NSWindow {
    weak var model: RecordingEditorModel?

    private var isTyping: Bool { firstResponder is NSText }

    override func keyDown(with event: NSEvent) {
        guard let model, !model.isBusy, event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { super.keyDown(with: event); return }
        let step = event.modifierFlags.contains(.shift) ? 1.0 : 1.0 / 30
        switch event.keyCode {
        case 49: model.togglePlay()
        case 51, 117: model.deleteSelection()
        case 123: model.player.pause(); model.seek(to: model.playhead - step)
        case 124: model.player.pause(); model.seek(to: model.playhead + step)
        case 1: model.split()
        case 6: model.addZoom()
        case 17: model.addTitle()
        case 53: model.selection = nil
        default: super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard let model, flags.contains(.command), !model.isBusy else { return super.performKeyEquivalent(with: event) }
        switch (event.charactersIgnoringModifiers?.lowercased(), flags) {
        case ("s", .command):
            // 没有改动就不重新导出，也不把现有视频移到废纸篓；成片还没混音、或者已被删掉时仍要能再存一份
            if model.isDirty || model.isUnmixed || !FileManager.default.fileExists(atPath: model.url.path) { model.save() }
            return true
        case ("b", .command): model.split(); return true
        case ("z", .command) where !isTyping: model.undo(); return true
        case ("z", [.command, .shift]) where !isTyping: model.redo(); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }
}

// MARK: - 界面

private struct RecordingEditorView: View {
    @ObservedObject var model: RecordingEditorModel
    let describe: (String, URL, Bool) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                PlayerSurface(player: model.player)
                    .onTapGesture { model.togglePlay() }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                EditorInspector(model: model).frame(width: 264)
            }
            Divider()
            transport
            Timeline(model: model).frame(height: TimelineView.height)
            Divider()
            footer
        }
        .onAppear { refresh() }
        .onChange(of: model.url) { refresh() }
        .onChange(of: model.isDirty) { refresh() }
    }

    private func refresh() { describe(model.url.lastPathComponent, model.url, model.isDirty) }

    private var transport: some View {
        HStack(spacing: 10) {
            Button { model.togglePlay() } label: { Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").frame(width: 18) }
                .help("播放或暂停（空格）")
            Text("\(Self.clock(model.playhead)) / \(Self.clock(model.project.duration))").monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            Button { model.split() } label: { Label("切开", systemImage: "scissors") }.help("在播放头处切开（S 或 ⌘B）")
            Button { model.addZoom() } label: { Label("缩放", systemImage: "plus.magnifyingglass") }.help("在播放头处添加缩放（Z）")
            Button { model.addTitle() } label: { Label("文字", systemImage: "t.square") }.help("在播放头处添加文字（T）")
            Button { model.deleteSelection() } label: { Label("删除", systemImage: "trash") }.help("删除选中的片段、缩放、文字或字幕（⌫）").disabled(model.selection == nil)
            Divider().frame(height: 16)
            Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward") }.help("撤销（⌘Z）").disabled(!model.canUndo)
            Button { model.redo() } label: { Image(systemName: "arrow.uturn.forward") }.help("重做（⇧⌘Z）").disabled(!model.canRedo)
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .disabled(model.isBusy)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let status = model.status {
                Text(status).foregroundStyle(.secondary).lineLimit(1)
                if let progress = model.progress {
                    ProgressView(value: progress).frame(width: 140)
                    Button("取消") { model.cancelJob() }
                }
            } else {
                Text(model.notice ?? "拖动片段可换顺序，拖动选中片段的两端可裁剪").foregroundStyle(model.notice == nil ? .tertiary : .secondary).lineLimit(1)
            }
            Spacer()
            Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([model.url]) }
            Button("导出 GIF") { model.exportGIF() }.disabled(model.isBusy)
            Button("存储") { model.save() }
                .buttonStyle(.borderedProminent)
                .disabled(model.isBusy || !model.isDirty)
                .help("更新视频文件，之前的版本移到废纸篓（⌘S）")
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
    }

    static func clock(_ t: Double) -> String { String(format: "%02d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60)) }
}

private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.allowsVideoFrameAnalysis = false   // 不显示系统的识字按钮
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}
}

private struct Timeline: NSViewRepresentable {
    let model: RecordingEditorModel
    func makeNSView(context: Context) -> TimelineView { TimelineView(model: model) }
    func updateNSView(_ view: TimelineView, context: Context) {}
}

/// 右侧面板：上面是选中项的设置，下面是整段录屏的设置
private struct EditorInspector: View {
    @ObservedObject var model: RecordingEditorModel

    private func bind<T>(_ path: WritableKeyPath<RecordingProject, T>, key: String? = nil) -> Binding<T> {
        Binding { model.project[keyPath: path] } set: { value in model.edit(key) { $0[keyPath: path] = value } }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                selected
                tidy
                zooms
                pointer
                camera
                background
                captions
                if model.hasAudio { sound }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .controlSize(.small)
        .disabled(model.isBusy)
    }

    private func group(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            content()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var selected: some View {
        switch model.selection {
        case .clip(let id):
            if let i = model.project.clips.firstIndex(where: { $0.id == id }) {
                group("选中的片段") {
                    Picker("速度", selection: Binding { model.project.clips[safe: i]?.speed ?? 1 } set: { value in
                        model.edit { if $0.clips.indices.contains(i) { $0.clips[i].speed = value } }
                    }) { ForEach(RecordingProject.speeds, id: \.self) { Text("\($0.formatted()) 倍").tag($0) } }
                    note("时长 \(RecordingEditorView.clock(model.project.clips[i].duration))")
                }
                Divider()
            }
        case .zoom(let id):
            if let i = model.project.zooms.firstIndex(where: { $0.id == id }) {
                let zoom = model.project.zooms[i]
                group("选中的缩放") {
                    HStack {
                        Text("倍数")
                        Slider(value: Binding { zoom.scale } set: { value in model.edit("zoom") { if $0.zooms.indices.contains(i) { $0.zooms[i].scale = value } } }, in: 1.2...4)
                        Text("\(zoom.scale, specifier: "%.1f")×").monospacedDigit()
                    }
                    Toggle("跟随点击和鼠标", isOn: Binding { zoom.center == nil } set: { on in
                        let center = CGPoint(x: 0.5, y: 0.5)
                        model.edit { if $0.zooms.indices.contains(i) { $0.zooms[i].center = on ? nil : center } }
                    })
                    if let center = zoom.center {
                        FocusPad(image: model.thumbnail(at: (zoom.start + zoom.end) / 2), scale: zoom.scale, center: center) { value in
                            model.edit("focus") { if $0.zooms.indices.contains(i) { $0.zooms[i].center = value } }
                        }
                        note("拖动方框选择放大的位置")
                    }
                }
                Divider()
            }
        case .title(let id):
            if let i = model.project.titles.firstIndex(where: { $0.id == id }) {
                group("选中的文字") { TitleEditor(model: model, title: model.project.titles[i]) }
                Divider()
            }
        case .caption(let id):
            if model.project.captions.contains(where: { $0.id == id }) {
                group("选中的字幕") { CaptionField(model: model, id: id) }
                Divider()
            }
        case nil: EmptyView()
        }
    }

    private var tidy: some View {
        group("精简") {
            Menu("去掉空闲片段") {
                ForEach(IdleFinder.Mode.allCases, id: \.self) { mode in Button(mode.title) { model.removeIdle(mode) }.disabled(mode == .silence && !model.hasAudio) }
            }
            .fixedSize()
            note("超过 \(IdleFinder.shortest.formatted()) 秒没有动静的地方会被剪掉，可以撤销。")
        }
    }

    @ViewBuilder private var camera: some View {
        if model.package.info.camera != nil {
            group("摄像头") {
                Toggle("隐藏摄像头", isOn: bind(\.camera.hidden))
                Group {
                    Picker("形状", selection: bind(\.camera.shape)) { ForEach(RecordingProject.Camera.Shape.allCases, id: \.self) { Text($0.title).tag($0) } }
                    HStack {
                        Text("大小")
                        Slider(value: bind(\.camera.size, key: "camera"), in: 0.12...1)
                    }
                    Toggle("左右翻转", isOn: bind(\.camera.mirrored))
                    PlacePad(image: model.thumbnail(at: model.project.locate(model.playhead).source), x: model.project.camera.x, y: model.project.camera.y) { x, y in
                        model.edit("camera") { $0.camera.x = x; $0.camera.y = y }
                    }
                    note("在缩略图上拖动，调整摄像头的位置。")
                }
                .disabled(model.project.camera.hidden)
            }
        }
    }

    private var sound: some View {
        group("声音") {
            Toggle("去掉声音", isOn: bind(\.muted))
            ForEach(0..<model.soundCount, id: \.self) { track in
                HStack {
                    Text(model.soundTitle(track)).frame(width: 62, alignment: .leading)
                    Slider(value: Binding { model.project.volume(track) } set: { value in
                        // 靠近原始大小时吸附，免得差一点点也要重新编码
                        model.edit("volume-\(track)") { $0.setVolume(abs(value - 1) < 0.04 ? 1 : value, track: track) }
                    }, in: 0...2)
                    Text("\(Int((model.project.volume(track) * 100).rounded()))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                }
            }
            .disabled(model.project.muted)
        }
    }

    private var zooms: some View {
        group("缩放") {
            HStack {
                Button("按点击生成") { model.addZoomsFromClicks() }.disabled(model.package.info.clicks.isEmpty)
                Button("全部清除") { model.edit { $0.zooms = [] } }.disabled(model.project.zooms.isEmpty)
            }
            if model.package.info.clicks.isEmpty { note("录制时没有点击，可以在时间线上单击手动添加。") }
        }
    }

    @ViewBuilder private var pointer: some View {
        group("鼠标") {
            if model.package.info.cursor != nil {
                Toggle("隐藏鼠标", isOn: bind(\.cursor.hidden))
                Group {
                    Toggle("平滑移动", isOn: bind(\.cursor.smooth))
                    Toggle("点击时显示圆环", isOn: bind(\.cursor.showsClicks))
                    HStack {
                        Text("大小")
                        Slider(value: bind(\.cursor.size, key: "cursor"), in: 0.5...4)
                        Text("\(model.project.cursor.size, specifier: "%.1f")×").monospacedDigit()
                    }
                }
                .disabled(model.project.cursor.hidden)
            } else {
                note("这段录屏的鼠标已经画在视频里。录制前在选项中打开「录完可调整鼠标」，之后就能在这里调整。")
            }
        }
    }

    private var background: some View {
        group("背景") {
            Toggle("加背景", isOn: Binding { model.project.backdrop != nil } set: { on in
                model.edit { $0.backdrop = on ? Backdrop.saved : nil }   // 先沿用截图背景的设置
            })
            if let backdrop = model.project.backdrop {
                BackdropSwatches(value: Binding { model.project.backdrop ?? backdrop } set: { value in model.edit { $0.backdrop = value } })
                HStack {
                    Text("留白")
                    Slider(value: Binding { backdrop.padding } set: { value in model.edit("padding") { $0.backdrop?.padding = value } }, in: 0...160)
                }
                HStack {
                    Text("圆角")
                    Slider(value: Binding { backdrop.radius } set: { value in model.edit("radius") { $0.backdrop?.radius = value } }, in: 0...40)
                }
            }
        }
    }

    @ViewBuilder private var captions: some View {
        group("字幕") {
            if model.hasAudio {
                Picker("语言", selection: $model.captionLanguage) { ForEach(CaptionMaker.languages, id: \.id) { Text($0.title).tag($0.id) } }
                Button(model.project.captions.isEmpty ? "识别语音生成字幕" : "重新识别") { model.makeCaptions() }
                note("在本机识别，录音不会上传。")
            } else { note("这段录屏没有声音。") }
            if !model.project.captions.isEmpty {
                Toggle("显示在画面上", isOn: bind(\.showsCaptions))
                Picker("字号", selection: bind(\.captionSize)) {
                    Text("小").tag(0)
                    Text("中").tag(1)
                    Text("大").tag(2)
                }
                .pickerStyle(.segmented)
                HStack {
                    Button("导出 SRT") { model.exportSRT() }
                    Button("全部清除") { model.edit { $0.captions = [] } }
                }
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(model.project.captions) { caption in
                        Button { model.show(caption) } label: {
                            HStack(alignment: .top, spacing: 6) {
                                Text(RecordingSession.format(caption.start)).monospacedDigit().foregroundStyle(.secondary)
                                Text(caption.text).multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }
                            .padding(4)
                            .background(model.selection == .caption(caption.id) ? Color.accentColor.opacity(0.35) : .clear, in: .rect(cornerRadius: 4))
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

private struct CaptionField: View {
    @ObservedObject var model: RecordingEditorModel
    let id: UUID

    var body: some View {
        TextField("字幕", text: Binding { model.project.captions.first { $0.id == id }?.text ?? "" } set: { value in
            model.edit("caption-\(id)") { project in
                if let i = project.captions.firstIndex(where: { $0.id == id }) { project.captions[i].text = value }
            }
        }, axis: .vertical)
        .lineLimit(2...4)
        .textFieldStyle(.roundedBorder)
    }
}

/// 选中文字的内容、样式和位置
private struct TitleEditor: View {
    @ObservedObject var model: RecordingEditorModel
    let title: RecordingProject.Title

    private func change(_ key: String? = nil, _ body: @escaping (inout RecordingProject.Title) -> Void) {
        model.edit(key.map { "title-\(title.id)-\($0)" }) { project in
            if let i = project.titles.firstIndex(where: { $0.id == title.id }) { body(&project.titles[i]) }
        }
    }

    var body: some View {
        TextField("文字", text: Binding { title.text } set: { value in change("text") { $0.text = value } }, axis: .vertical).lineLimit(1...4).textFieldStyle(.roundedBorder)
        HStack {
            Text("大小")
            Slider(value: Binding { title.size } set: { value in change("size") { $0.size = value } }, in: 0.03...0.25)
        }
        HStack(spacing: 7) {
            ForEach(AnnotationPalette.colors.map(AnnotationPalette.hex), id: \.self) { hex in
                Button { change { $0.color = hex } } label: {
                    Circle().fill(Color(nsColor: AnnotationPalette.color(hex: hex) ?? .white)).frame(width: 18, height: 18)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.5))
                        .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: title.color == hex ? 2 : 0).padding(-3))
                }
                .buttonStyle(.plain)
            }
        }
        Toggle("加底色", isOn: Binding { title.filled } set: { value in change { $0.filled = value } })
        PlacePad(image: model.thumbnail(at: (title.start + title.end) / 2), x: title.x, y: title.y) { x, y in change("place") { $0.x = x; $0.y = y } }
        Text("在缩略图上拖动，调整文字的位置。").font(.caption).foregroundStyle(.secondary)
    }
}

/// 在缩略图上拖动圆点选位置，靠近中线时吸附
private struct PlacePad: View {
    let image: CGImage?
    let x: Double
    let y: Double
    let changed: (Double, Double) -> Void

    var body: some View {
        ZStack {
            if let image { Image(decorative: image, scale: 1).resizable() } else { Color.black }
            GeometryReader { area in
                let w = area.size.width, h = area.size.height
                Circle().fill(Color.yellow.opacity(0.35)).overlay(Circle().strokeBorder(Color.yellow, lineWidth: 2)).frame(width: 20, height: 20).position(x: x * w, y: (1 - y) * h)
                Color.clear.contentShape(.rect).gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    func snap(_ v: Double) -> Double { let v = min(max(v, 0), 1); return abs(v - 0.5) < 0.02 ? 0.5 : v }
                    changed(snap(drag.location.x / w), snap(1 - drag.location.y / h))
                })
            }
        }
        .aspectRatio(image.map { CGFloat($0.width) / CGFloat($0.height) } ?? 16 / 9, contentMode: .fit)
        .frame(maxHeight: 150)
        .clipShape(.rect(cornerRadius: 6))
    }
}

/// 在缩略图上拖动方框，选择放大的位置
private struct FocusPad: View {
    let image: CGImage?
    let scale: Double
    let center: CGPoint
    let changed: (CGPoint) -> Void

    var body: some View {
        let ratio = image.map { CGFloat($0.width) / CGFloat($0.height) } ?? 16 / 9
        ZStack {
            if let image { Image(decorative: image, scale: 1).resizable() } else { Color.black }
            GeometryReader { area in
                let w = area.size.width, h = area.size.height, half = 0.5 / scale
                let x = min(max(center.x, half), 1 - half), y = min(max(center.y, half), 1 - half)
                Rectangle()
                    .strokeBorder(Color.yellow, lineWidth: 2)
                    .background(Color.yellow.opacity(0.12))
                    .frame(width: w / scale, height: h / scale)
                    .position(x: x * w, y: (1 - y) * h)
                Color.clear.contentShape(.rect).gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    changed(CGPoint(x: min(max(drag.location.x / w, half), 1 - half), y: min(max(1 - drag.location.y / h, half), 1 - half)))
                })
            }
        }
        .aspectRatio(ratio, contentMode: .fit)
        .frame(maxHeight: 180)
        .clipShape(.rect(cornerRadius: 6))
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
