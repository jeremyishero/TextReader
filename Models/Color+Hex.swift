import SwiftUI

/// 十六进制颜色互转：设置页 ColorPicker 选色 → 存 hex 字符串 → 阅读页还原为 Color。
extension Color {
    /// 从 "RRGGBB" 字符串构造；非法字符回落到护眼黄绿 C7EDCC。
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = Int(cleaned, radix: 16) else {
            self = Color(red: 199/255, green: 237/255, blue: 204/255)
            return
        }
        let r = Double((value >> 16) & 0xFF) / 255
        let g = Double((value >> 8) & 0xFF) / 255
        let b = Double(value & 0xFF) / 255
        self = Color(.sRGB, red: r, green: g, blue: b)
    }

    /// 转成 "RRGGBB" 字符串持久化。ColorPicker 绑定用 UIColor 桥接，避免 Color 直接取分量失败。
    var hexString: String {
        let ui = UIColor(self)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard ui.getRed(&r, green: &g, blue: &b, alpha: &a) else { return "C7EDCC" }
        return String(format: "%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }
}
