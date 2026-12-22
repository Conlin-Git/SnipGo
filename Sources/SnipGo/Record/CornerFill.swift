import CoreVideo

/// 单独采集的窗口四角是透明的，视频没有透明通道，编码后会变黑。
/// 编码前用同一行里最近的不透明颜色补上，看起来像直角窗口。
enum CornerFill {
    /// 只处理 BGRA 画面；直接改原缓冲，四角加起来只有几千个像素
    /// - Parameter content: 窗口在画面中的位置（像素，左上角为原点）；nil 表示占满
    static func fill(_ buffer: CVPixelBuffer, in content: CGRect? = nil) {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let area = content ?? CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        let left = Int(area.minX), top = Int(area.minY), width = Int(area.width), height = Int(area.height), stride = CVPixelBufferGetBytesPerRow(buffer)
        let reach = min(160, width / 3), rows = min(160, height / 3)
        func row(_ y: Int) -> UnsafeMutablePointer<UInt32> { (base + (top + y) * stride).assumingMemoryBound(to: UInt32.self) }
        func opaque(_ pixel: UInt32) -> Bool { pixel >> 24 >= 250 }
        /// 从边上往里补一行；这一行本来就不透明时返回 false
        func patch(_ line: UnsafeMutablePointer<UInt32>, from edge: Int, step: Int) -> Bool {
            guard !opaque(line[edge]), let inside = (1..<reach).first(where: { opaque(line[edge + $0 * step]) }) else { return false }
            // 紧挨着的那一列可能是描边的抗锯齿，再往里取两个像素
            let color = line[edge + min(inside + 2, reach - 1) * step]
            for i in 0..<inside { line[edge + i * step] = color }
            return true
        }
        for (edge, step) in [(left, 1), (left + width - 1, -1)] {
            for y in 0..<rows where !patch(row(y), from: edge, step: step) { break }
            for y in 0..<rows where !patch(row(height - 1 - y), from: edge, step: step) { break }
        }
    }
}
