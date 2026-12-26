import CoreImage
import Vision

/// 抠出主体、拼接多张图
enum ImageCompose {
    private static let context = CIContext()

    /// 去掉背景，只留画面里的主体，并裁到主体大小；没有识别到主体时返回 nil
    static func cutout(_ image: CGImage) async throws -> CGImage? {
        try await Task.detached(priority: .userInitiated) {
            let request = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            try handler.perform([request])
            guard let result = request.results?.first, !result.allInstances.isEmpty else { return nil }
            let buffer = try result.generateMaskedImage(ofInstances: result.allInstances, from: handler, croppedToInstancesExtent: true)
            let ci = CIImage(cvPixelBuffer: buffer)
            return context.createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: AnnotationRenderer.textureColorSpace(image))
        }.value
    }

    /// 用四周的颜色把区域填平：纯色背景看不出痕迹，渐变也能接上。area 为像素坐标，左上角为原点。
    /// reduce 大于 1 时每隔几个像素算一点，结果小几倍，供拖动时预览
    static func fill(_ image: CGImage, area: CGRect, reduce: Int = 1) -> CGImage? {
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let inner = area.integral.intersection(full)
        guard inner.width >= 1, inner.height >= 1 else { return nil }
        let outer = inner.insetBy(dx: -2, dy: -2).intersection(full)
        let space = AnnotationRenderer.textureColorSpace(image), info = CGImageAlphaInfo.premultipliedLast.rawValue
        let step = max(1, reduce), columns = (Int(inner.width) + step - 1) / step, rows = (Int(inner.height) + step - 1) / step
        guard let part = image.cropping(to: outer),
              let source = CGContext(data: nil, width: part.width, height: part.height, bitsPerComponent: 8, bytesPerRow: part.width * 4, space: space, bitmapInfo: info),
              let output = CGContext(data: nil, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: columns * 4, space: space, bitmapInfo: info)
        else { return nil }
        source.draw(part, in: CGRect(x: 0, y: 0, width: part.width, height: part.height))
        guard let from = source.data?.assumingMemoryBound(to: UInt8.self), let to = output.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let w = Int(inner.width), h = Int(inner.height), W = part.width, H = part.height
        let left = Int(inner.minX - outer.minX), top = Int(inner.minY - outer.minY)
        typealias Color = SIMD4<Float>
        func pixel(_ x: Int, _ y: Int) -> Color {
            let i = (min(max(y, 0), H - 1) * W + min(max(x, 0), W - 1)) * 4
            return Color(Float(from[i]), Float(from[i + 1]), Float(from[i + 2]), Float(from[i + 3]))
        }
        // 边上可能正好穿过文字或线条：每一点取附近的中位数，零星的杂色不会拖成条纹
        func edge(_ count: Int, _ at: (Int) -> Color) -> [Color] {
            let raw = (0..<count).map(at), reach = max(4, min(40, count / 6)), step = max(1, reach / 6)
            return (0..<count).map { i in
                let near = stride(from: max(0, i - reach), through: min(count - 1, i + reach), by: step).map { raw[$0] }
                func median(_ c: Int) -> Float { near.map { $0[c] }.sorted()[near.count / 2] }
                return Color(median(0), median(1), median(2), median(3))
            }
        }
        // 贴着图片边缘的那一侧没有可取的颜色，用对面的代替
        let hasTop = top > 0, hasBottom = top + h < H, hasLeft = left > 0, hasRight = left + w < W
        guard hasTop || hasBottom || hasLeft || hasRight else { return nil }
        let up = hasTop ? edge(w) { pixel(left + $0, 0) } : nil, down = hasBottom ? edge(w) { pixel(left + $0, H - 1) } : nil
        let west = hasLeft ? edge(h) { pixel(0, top + $0) } : nil, east = hasRight ? edge(h) { pixel(W - 1, top + $0) } : nil
        // 拖动时每帧都要算：四条边复制成裸指针，各行再分给多个核心，大面积也跟手
        let sides = [up, down, west, east].map { colors in colors.map { list in
            let copy = UnsafeMutablePointer<Color>.allocate(capacity: list.count)
            copy.initialize(from: list, count: list.count)
            return copy
        } }
        defer { sides.forEach { $0?.deallocate() } }
        let (t, b, l, r) = (sides[0], sides[1], sides[2], sides[3])
        DispatchQueue.concurrentPerform(iterations: rows) { row in
            let y = min(row * step + step / 2, h - 1), v = (Float(y) + 1) / Float(h + 1)
            for column in 0..<columns {
                let x = min(column * step + step / 2, w - 1)
                let u = (Float(x) + 1) / Float(w + 1)
                // 离哪条边近就更像哪条边
                var sum = Color.zero, weight: Float = 0
                func add(_ colors: UnsafeMutablePointer<Color>?, _ index: Int, _ distance: Float) {
                    guard let colors else { return }
                    let k = 1 / max(distance, 0.5)
                    sum += colors[index] * k
                    weight += k
                }
                add(t, x, v * Float(h))
                add(b, x, (1 - v) * Float(h))
                add(l, y, u * Float(w))
                add(r, y, (1 - u) * Float(w))
                let c = sum / weight, i = (row * columns + column) * 4
                for n in 0..<4 { to[i + n] = UInt8(min(255, max(0, c[n].rounded()))) }
            }
        }
        return output.makeImage()
    }

    /// 依次拼成一张。宽度（横向时为高度）不同时按最小的对齐，只缩小不放大。
    static func join(_ images: [CGImage], vertical: Bool) -> CGImage? {
        join(sizes: images.map { ($0.width, $0.height) }, vertical: vertical) { images[$0] }
    }

    /// 先按元数据计算输出尺寸，通过预算检查后再逐张解码。
    static func join(sizes inputs: [(width: Int, height: Int)], vertical: Bool, load: (Int) throws -> CGImage) rethrows -> CGImage? {
        guard inputs.count > 1, inputs.allSatisfy({ $0.width > 0 && $0.height > 0 }),
              let side = inputs.map({ vertical ? $0.width : $0.height }).min(), side <= 60_000 else { return nil }
        let sizes = inputs.map { image -> (w: Int, h: Int) in
            let distance = vertical ? image.height : image.width, span = vertical ? image.width : image.height
            // 文件尺寸也可能损坏，先在浮点范围内限到拒绝阈值再转整数。
            let scaled = max(1, Int(min(60_001, (Double(distance) * Double(side) / Double(span)).rounded())))
            return vertical ? (side, scaled) : (scaled, side)
        }
        let width = vertical ? side : sizes.map(\.w).reduce(0, +), height = vertical ? sizes.map(\.h).reduce(0, +) : side
        guard width <= 60_000, height <= 60_000, width * height <= 400_000_000 else { return nil }
        var context: CGContext?
        var x = 0, y = height
        for (i, size) in sizes.enumerated() {
            let drawn = try autoreleasepool { () -> Bool in
                let image = try load(i)
                guard image.width == inputs[i].width, image.height == inputs[i].height else { return false }
                if context == nil {
                    context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: AnnotationRenderer.textureColorSpace(image), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                    context?.interpolationQuality = .high
                }
                guard let context else { return false }
                if vertical { y -= size.h }
                context.draw(image, in: CGRect(x: x, y: vertical ? y : 0, width: size.w, height: size.h))
                if !vertical { x += size.w }
                return true
            }
            if !drawn { return nil }
        }
        return context?.makeImage()
    }
}
