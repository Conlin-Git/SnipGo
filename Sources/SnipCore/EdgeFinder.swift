import CoreGraphics
import Foundation

/// 在画面里找颜色边界，用来量间距。坐标为像素，左上角为原点。
public final class EdgeFinder: @unchecked Sendable {
    public let width: Int
    public let height: Int
    private let pixels: [UInt32]

    public init?(_ image: CGImage) {
        let w = image.width, h = image.height
        width = w
        height = h
        var data = [UInt32](repeating: 0, count: w * h)
        let drawn = data.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn, w > 0, h > 0 else { return nil }
        pixels = data
    }

    /// 三个颜色通道里最大的差
    private func differs(_ a: UInt32, _ b: UInt32, _ tolerance: Int) -> Bool {
        abs(Int(a & 0xff) - Int(b & 0xff)) > tolerance || abs(Int(a >> 8 & 0xff) - Int(b >> 8 & 0xff)) > tolerance || abs(Int(a >> 16 & 0xff) - Int(b >> 16 & 0xff)) > tolerance
    }

    /// 从一点向四周走到颜色变化为止，返回这片同色区域在横竖两个方向上的范围（半开区间）
    public func gap(atX x: Int, y: Int, tolerance: Int = 10) -> (x: Range<Int>, y: Range<Int>) {
        let x = min(max(x, 0), width - 1), y = min(max(y, 0), height - 1), start = pixels[y * width + x]
        var left = x, right = x + 1, top = y, bottom = y + 1
        while left > 0, !differs(pixels[y * width + left - 1], start, tolerance) { left -= 1 }
        while right < width, !differs(pixels[y * width + right], start, tolerance) { right += 1 }
        while top > 0, !differs(pixels[(top - 1) * width + x], start, tolerance) { top -= 1 }
        while bottom < height, !differs(pixels[bottom * width + x], start, tolerance) { bottom += 1 }
        return (left..<right, top..<bottom)
    }

    /// 把框收紧到里面的内容：去掉四边与角上同色的空白。整块都是一种颜色时返回 nil
    public func content(in rect: CGRect, tolerance: Int = 10) -> CGRect? {
        let r = rect.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard r.width >= 2, r.height >= 2 else { return nil }
        var x0 = Int(r.minX), x1 = Int(r.maxX), y0 = Int(r.minY), y1 = Int(r.maxY)
        let background = pixels[y0 * width + x0]
        func plain(row y: Int) -> Bool { (x0..<x1).allSatisfy { !differs(pixels[y * width + $0], background, tolerance) } }
        func plain(column x: Int) -> Bool { (y0..<y1).allSatisfy { !differs(pixels[$0 * width + x], background, tolerance) } }
        while y0 < y1, plain(row: y0) { y0 += 1 }
        guard y0 < y1 else { return nil }
        while plain(row: y1 - 1) { y1 -= 1 }
        while plain(column: x0) { x0 += 1 }
        while plain(column: x1 - 1) { x1 -= 1 }
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }
}
