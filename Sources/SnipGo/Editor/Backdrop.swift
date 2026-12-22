import AppKit
import SwiftUI

/// 背景美化：给截图加底色、留白、圆角和阴影
struct Backdrop: Codable, Equatable, Sendable {
    var preset = 0
    var padding: CGFloat = 48
    var radius: CGFloat = 10
    var shadow = true
    var ratio = Ratio.auto

    enum Ratio: String, Codable, CaseIterable, Sendable {
        case auto = "自动", square = "1:1", classic = "4:3", wide = "16:9", tall = "9:16"

        var value: CGFloat? {
            switch self {
            case .auto: return nil
            case .square: return 1
            case .classic: return 4 / 3
            case .wide: return 16 / 9
            case .tall: return 9 / 16
            }
        }
    }

    /// 从左上到右下的渐变；只有一个颜色时为纯色
    static let presets: [(name: String, colors: [String])] = [
        ("暮光", ["#7F5AF0", "#E16BA8"]), ("海面", ["#2B7FFF", "#4FD1C5"]), ("日出", ["#FF7E5F", "#FEB47B"]), ("森林", ["#1D976C", "#93F9B9"]),
        ("葡萄", ["#41295A", "#8E4B9E"]), ("晴空", ["#A1C4FD", "#C2E9FB"]), ("桃子", ["#FFD3A5", "#FD6585"]), ("深空", ["#0F2027", "#2C5364"]),
        ("白色", ["#FFFFFF"]), ("浅灰", ["#E9EBEF"]), ("深灰", ["#1E1F24"]), ("黑色", ["#000000"]),
    ]

    var colors: [NSColor] {
        Self.presets[Self.presets.indices.contains(preset) ? preset : 0].colors.compactMap(AnnotationPalette.color(hex:))
    }

    static var saved: Backdrop {
        get { AppSettings.defaults.data(forKey: SettingsKey.backdrop).flatMap { try? JSONDecoder().decode(Backdrop.self, from: $0) } ?? Backdrop() }
        set { AppSettings.defaults.set(try? JSONEncoder().encode(newValue), forKey: SettingsKey.backdrop) }
    }

    /// 截图放进画布的位置和画布尺寸（pt）
    func layout(for size: CGSize) -> (canvas: CGSize, content: CGRect) {
        var canvas = CGSize(width: size.width + 2 * padding, height: size.height + 2 * padding)
        if let ratio = ratio.value {
            if canvas.width / canvas.height < ratio { canvas.width = (canvas.height * ratio).rounded() }
            else { canvas.height = (canvas.width / ratio).rounded() }
        }
        let origin = CGPoint(x: ((canvas.width - size.width) / 2).rounded(), y: ((canvas.height - size.height) / 2).rounded())
        return (canvas, CGRect(origin: origin, size: size))
    }

    /// 铺满底色或渐变
    func fill(_ ctx: CGContext, size: CGSize) {
        let colors = colors.map(\.cgColor)
        if colors.count > 1, let space = ctx.colorSpace, let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size.height), end: CGPoint(x: size.width, y: 0), options: [])
        } else if let color = colors.first {
            ctx.setFillColor(color)
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// shaped：图片自带透明轮廓（单击选中的窗口），不再另外裁圆角
    func render(_ image: CGImage, size: CGSize, shaped: Bool = false) -> (image: CGImage, size: NSSize)? {
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = CGFloat(image.width) / size.width
        let (canvas, content) = layout(for: size)
        let space = AnnotationRenderer.textureColorSpace(image)
        guard let ctx = CGContext(data: nil, width: Int((canvas.width * scale).rounded()), height: Int((canvas.height * scale).rounded()),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        fill(ctx, size: canvas)
        if shadow {
            // 阴影不受坐标变换影响，按像素给出；留白小时收窄，免得被画布边缘切断
            let blur = min(30, max(6, padding * 0.7))
            ctx.setShadow(offset: CGSize(width: 0, height: -blur * 0.3 * scale), blur: blur * scale, color: CGColor(gray: 0, alpha: 0.42))
        }
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        let corner = shaped ? 0 : min(radius, size.width / 2, size.height / 2)
        if corner > 0 {
            ctx.addPath(CGPath(roundedRect: content, cornerWidth: corner, cornerHeight: corner, transform: nil))
            ctx.clip()
        }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: content)
        ctx.endTransparencyLayer()
        return ctx.makeImage().map { ($0, canvas) }
    }
}

@MainActor
final class BackdropModel: ObservableObject {
    @Published var value = Backdrop.saved {
        didSet {
            guard value != oldValue else { return }
            Backdrop.saved = value
            onChange?(value)
            refresh()
        }
    }
    @Published private(set) var preview: NSImage?
    var onChange: ((Backdrop) -> Void)?
    private var source: (image: CGImage, size: CGSize, shaped: Bool)?

    /// image 可以是缩小过的截图，size 始终是截图的实际尺寸
    func update(_ image: CGImage, size: CGSize, shaped: Bool) {
        source = (image, size, shaped)
        refresh()
    }

    private func refresh() {
        guard let source, let result = value.render(source.image, size: source.size, shaped: source.shaped) else { return }
        preview = NSImage(cgImage: result.image, size: result.size)
    }
}

struct BackdropCardView: View {
    @ObservedObject var model: BackdropModel
    let onClose: () -> Void
    let onCopy: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("背景美化").font(.system(size: 16, weight: .semibold))
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("关闭并去掉背景 Esc")
            }
            Group {
                if let preview = model.preview { Image(nsImage: preview).resizable().scaledToFit() } else { Color.clear }
            }
            .frame(maxWidth: .infinity).frame(height: 150)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(34), spacing: 11), count: 6), spacing: 8) {
                ForEach(Backdrop.presets.indices, id: \.self) { i in
                    Button { model.value.preset = i } label: {
                        RoundedRectangle(cornerRadius: 7)
                            .fill(LinearGradient(colors: Backdrop(preset: i).colors.map(Color.init(nsColor:)), startPoint: .topLeading, endPoint: .bottomTrailing))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
                            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.accentColor, lineWidth: model.value.preset == i ? 2 : 0).padding(-3))
                            .frame(width: 34, height: 26)
                    }
                    .buttonStyle(.plain).help(Backdrop.presets[i].name).accessibilityLabel(Backdrop.presets[i].name)
                }
            }
            slider("留白", value: $model.value.padding, in: 0...160)
            slider("圆角", value: $model.value.radius, in: 0...40)
            Picker("", selection: $model.value.ratio) {
                ForEach(Backdrop.Ratio.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            HStack {
                Toggle("阴影", isOn: $model.value.shadow).toggleStyle(.checkbox)
                Spacer()
                Button("复制", action: onCopy).buttonStyle(.borderedProminent)
            }
        }
        .font(.system(size: 13))
        .padding(16)
        .frame(width: BackdropCard.size.width, height: BackdropCard.size.height)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .windowBackgroundColor)))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func slider(_ title: String, value: Binding<CGFloat>, in range: ClosedRange<CGFloat>) -> some View {
        HStack(spacing: 10) {
            Text(title)
            Slider(value: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = $0.rounded() }), in: range)
            Text("\(Int(value.wrappedValue))").monospacedDigit().foregroundStyle(.secondary).frame(width: 28, alignment: .trailing)
        }
    }
}

/// 贴在选区旁的背景卡片。卡片开着时，复制、保存和钉图都带上背景。
@MainActor
final class BackdropCard: NSView {
    static let size = NSSize(width: 312, height: 420)
    let model = BackdropModel()
    var onClose: (() -> Void)?
    var onCopy: (() -> Void)?
    /// 预览对应的标注版本和选区
    var shown: (revision: Int, selection: CGRect)?

    init() {
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        wantsLayer = true
        layer?.shadowColor = .black
        layer?.shadowOpacity = 0.25
        layer?.shadowRadius = 12
        layer?.shadowOffset = CGSize(width: 0, height: -3)
        let host = NSHostingView(rootView: BackdropCardView(model: model, onClose: { [weak self] in self?.onClose?() }, onCopy: { [weak self] in self?.onCopy?() }))
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError() }
}
