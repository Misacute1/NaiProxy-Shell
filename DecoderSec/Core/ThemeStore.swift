import Combine
import SwiftUI
import UIKit

final class ThemeStore: ObservableObject {
    static let shared = ThemeStore()
    @Published var glassOpacity: Double {
        didSet { UserDefaults.standard.set(glassOpacity, forKey: "decoder.glassOpacity") }
    }
    private init() {
        let saved = UserDefaults.standard.object(forKey: "decoder.glassOpacity") as? Double
        glassOpacity = saved ?? 0.82
    }
}

// MARK: - 莫奈配色系统（自动取色 + 手动微调 + 预设）

struct RGBColor: Codable, Equatable {
    var r: Double, g: Double, b: Double
    var color: Color { Color(red: r, green: g, blue: b) }
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    init(hex: UInt32) {
        r = Double((hex >> 16) & 0xFF) / 255
        g = Double((hex >> 8) & 0xFF) / 255
        b = Double(hex & 0xFF) / 255
    }
    init(_ c: Color) {
        var rr: CGFloat = 0, gg: CGFloat = 0, bb: CGFloat = 0, aa: CGFloat = 0
        UIColor(c).getRed(&rr, green: &gg, blue: &bb, alpha: &aa)
        r = Double(rr); g = Double(gg); b = Double(bb)
    }
    /// HSB 调整：保证强调色够鲜艳、明度适中，按钮上好看。
    func vivid() -> RGBColor {
        var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0, a: CGFloat = 0
        UIColor(red: r, green: g, blue: b, alpha: 1).getHue(&h, saturation: &s, brightness: &v, alpha: &a)
        s = max(s, 0.45); v = min(max(v, 0.55), 0.92)
        var rr: CGFloat = 0, gg: CGFloat = 0, bb: CGFloat = 0
        UIColor(hue: h, saturation: s, brightness: v, alpha: 1).getRed(&rr, green: &gg, blue: &bb, alpha: &a)
        return RGBColor(Double(rr), Double(gg), Double(bb))
    }
    func darkened(_ f: Double = 0.82) -> RGBColor { RGBColor(r * f, g * f, b * f) }
    func mixed(with o: RGBColor, _ f: Double) -> RGBColor {
        RGBColor(r + (o.r - r) * f, g + (o.g - g) * f, b + (o.b - b) * f)
    }
    func lightened(_ f: Double = 0.55) -> RGBColor {
        RGBColor(r + (1 - r) * f, g + (1 - g) * f, b + (1 - b) * f)
    }
}

struct Palette: Codable, Equatable {
    var primary: RGBColor
    var secondary: RGBColor
    var accent: RGBColor
    static let fallback = Palette(primary: RGBColor(hex: 0xF6C6DA),
                                  secondary: RGBColor(hex: 0xC9B8F2),
                                  accent: RGBColor(hex: 0xFF5FA2))
}

struct PalettePreset: Identifiable {
    let id: String
    let label: String
    let palette: Palette
    static let all: [PalettePreset] = [
        .init(id: "softPink", label: "柔粉", palette: Palette(
            primary: RGBColor(hex: 0xF6C6DA), secondary: RGBColor(hex: 0xF2A7C3), accent: RGBColor(hex: 0xFF5FA2))),
        .init(id: "waterLily", label: "睡莲蓝", palette: Palette(
            primary: RGBColor(hex: 0xB8D4EA), secondary: RGBColor(hex: 0x8FB8D8), accent: RGBColor(hex: 0x3E8EDE))),
        .init(id: "lavender", label: "薰衣草紫", palette: Palette(
            primary: RGBColor(hex: 0xD8C8F2), secondary: RGBColor(hex: 0xB79CED), accent: RGBColor(hex: 0x8B5CF6))),
        .init(id: "garden", label: "花园绿", palette: Palette(
            primary: RGBColor(hex: 0xBFE3C6), secondary: RGBColor(hex: 0x8FD0A0), accent: RGBColor(hex: 0x2FA84F))),
    ]
}

enum PaletteMode: String, Codable { case auto, manual, preset }

final class PaletteStore: ObservableObject {
    static let shared = PaletteStore()
    @Published private(set) var palette: Palette
    @Published private(set) var mode: PaletteMode
    @Published private(set) var presetID: String?

    private init() {
        let d = UserDefaults.standard
        mode = PaletteMode(rawValue: d.string(forKey: "decoder.palette.mode") ?? "") ?? .auto
        presetID = d.string(forKey: "decoder.palette.preset")
        if let data = d.data(forKey: "decoder.palette"),
           let p = try? JSONDecoder().decode(Palette.self, from: data) {
            palette = p
        } else {
            palette = .fallback
        }
        if mode == .auto { refreshAuto() }
    }

    private func persist() {
        let d = UserDefaults.standard
        d.set(mode.rawValue, forKey: "decoder.palette.mode")
        d.set(presetID, forKey: "decoder.palette.preset")
        if let data = try? JSONEncoder().encode(palette) { d.set(data, forKey: "decoder.palette") }
    }

    /// 换壁纸后调用：自动模式下重新取色。
    func wallpaperChanged() { if mode == .auto { refreshAuto() } }

    func restoreAuto() {
        mode = .auto; presetID = nil
        refreshAuto(); persist()
    }

    func applyPreset(_ preset: PalettePreset) {
        mode = .preset; presetID = preset.id; palette = preset.palette; persist()
    }

    /// 手动微调强调色（按钮/选中态），主色辅色跟随派生。
    func setAccent(_ color: Color) {
        let accent = RGBColor(color).vivid()
        mode = .manual; presetID = nil
        palette = Palette(primary: accent.lightened(0.62),
                          secondary: accent.lightened(0.35),
                          accent: accent)
        persist()
    }

    private func refreshAuto() {
        if let img = BackgroundStore.shared.image, let p = Self.extract(from: img) {
            palette = p
        } else {
            palette = .fallback
        }
        persist()
    }

    /// 采样壁纸像素，按色相分桶聚类，取主色/辅助色/强调色。
    static func extract(from image: UIImage) -> Palette? {
        let side = 48
        let size = CGSize(width: side, height: side)
        let renderer = UIGraphicsImageRenderer(size: size)
        let small = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        guard let cg = small.cgImage,
              let data = cg.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data) else { return nil }
        let bpp = cg.bitsPerPixel / 8
        let bpr = cg.bytesPerRow
        guard bpp >= 3 else { return nil }

        struct Bucket { var r = 0.0, g = 0.0, b = 0.0, w = 0.0 }
        var buckets = [Bucket](repeating: Bucket(), count: 12)
        var gray = Bucket()
        for y in 0..<side {
            for x in 0..<side {
                let off = y * bpr + x * bpp
                let r = Double(ptr[off]) / 255, g = Double(ptr[off + 1]) / 255, b = Double(ptr[off + 2]) / 255
                var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0, a: CGFloat = 0
                UIColor(red: r, green: g, blue: b, alpha: 1).getHue(&h, saturation: &s, brightness: &v, alpha: &a)
                if s < 0.12 || v < 0.08 || v > 0.98 {
                    gray.r += r; gray.g += g; gray.b += b; gray.w += 1
                } else {
                    let idx = min(11, Int(h * 12))
                    let w = 0.3 + Double(s)
                    buckets[idx].r += r * w; buckets[idx].g += g * w; buckets[idx].b += b * w; buckets[idx].w += w
                }
            }
        }
        let ranked = buckets.enumerated().filter { $0.element.w > 0 }
            .sorted { $0.element.w > $1.element.w }
        guard let top = ranked.first else { return nil }
        func avg(_ bk: Bucket) -> RGBColor { RGBColor(bk.r / bk.w, bk.g / bk.w, bk.b / bk.w) }
        let primary = avg(top.element)
        // 辅助色：与主色色相差 >= 2 桶的次大桶，没有就用主色派生
        let second = ranked.first { abs($0.offset - top.offset) >= 2 && abs($0.offset - top.offset) <= 10 }
        let secondary = second.map { avg($0.element) } ?? primary.lightened(0.3)
        return Palette(primary: primary.lightened(0.25),
                       secondary: secondary.lightened(0.2),
                       accent: primary.vivid())
    }
}

enum ProxyMode: String, CaseIterable, Identifiable {
    case rule, global, direct
    var id: String { rawValue }
    var label: String {
        switch self {
        case .rule: return "规则"
        case .global: return "全局"
        case .direct: return "直连"
        }
    }
}

final class ProxyModeStore: ObservableObject {
    static let shared = ProxyModeStore()
    @Published var mode: ProxyMode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "decoder.proxyMode") }
    }
    private init() {
        mode = ProxyMode(rawValue: UserDefaults.standard.string(forKey: "decoder.proxyMode") ?? "") ?? .global
    }
}
