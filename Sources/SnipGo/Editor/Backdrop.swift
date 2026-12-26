import AppKit
import SwiftUI

/// 背景美化：给截图加底色、留白、圆角和阴影
struct Backdrop: Codable, Equatable, Sendable {
    var preset = 0
    var padding: CGFloat = 48
    var radius: CGFloat = 10
    var shadow = true
    var ratio = Ratio.auto
    /// 图片背景的编号；nil 或图片已被删掉时用预设颜色
    var picture: String?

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

    static func validated(_ data: Data) -> Backdrop? {
        guard let value = try? JSONDecoder().decode(Backdrop.self, from: data),
              (0...160).contains(value.padding), (0...40).contains(value.radius) else { return nil }
        return value
    }

    static var saved: Backdrop {
        get { AppSettings.defaults.data(forKey: SettingsKey.backdrop).flatMap(validated) ?? Backdrop() }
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

    /// 铺满图片、底色或渐变。isDraft：卡片里的小预览，用缩小过的图片
    func fill(_ ctx: CGContext, size: CGSize, isDraft: Bool = false) {
        if let image = picture.flatMap(isDraft ? BackdropPicture.draft : BackdropPicture.image) {
            // 等比放大到铺满，多出的部分裁掉
            let k = max(size.width / CGFloat(image.width), size.height / CGFloat(image.height)), w = CGFloat(image.width) * k, h = CGFloat(image.height) * k
            ctx.saveGState()
            ctx.clip(to: CGRect(origin: .zero, size: size))
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))
            ctx.restoreGState()
            return
        }
        let colors = colors.map(\.cgColor)
        if colors.count > 1, let space = ctx.colorSpace, let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size.height), end: CGPoint(x: size.width, y: 0), options: [])
        } else if let color = colors.first {
            ctx.setFillColor(color)
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// shaped：图片自带透明轮廓（单击选中的窗口），不再另外裁圆角
    func render(_ image: CGImage, size: CGSize, shaped: Bool = false, isDraft: Bool = false) -> (image: CGImage, size: NSSize)? {
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = CGFloat(image.width) / size.width
        let (canvas, content) = layout(for: size)
        let space = AnnotationRenderer.textureColorSpace(image)
        guard let width = Int(exactly: (canvas.width * scale).rounded()), let height = Int(exactly: (canvas.height * scale).rounded()),
              width > 0, height > 0, width <= 400_000_000 / height,
              let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        fill(ctx, size: canvas, isDraft: isDraft)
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
        guard let source, let result = value.render(source.image, size: source.size, shaped: source.shaped, isDraft: true) else { return }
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
            ScrollView { BackdropSwatches(value: $model.value).padding(3) }.frame(height: 100)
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
    static let size = NSSize(width: 312, height: 462)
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
