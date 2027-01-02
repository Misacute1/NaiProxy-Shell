import Combine
import SwiftUI
import UIKit

final class ThemeStore: ObservableObject {
    static let shared = ThemeStore()
    @Published var glassOpacity: Double {
        didSet {
            let clamped = min(1.0, max(0.15, glassOpacity))
            if clamped != glassOpacity { glassOpacity = clamped; return }
            UserDefaults.standard.set(glassOpacity, forKey: "decoder.glassOpacity")
        }
    }
    private init() {
        let saved = UserDefaults.standard.object(forKey: "decoder.glassOpacity") as? Double
        glassOpacity = min(1.0, max(0.15, saved ?? 0.82))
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

    /// 换壁纸后调用：回到自动取色并立即重新提取，
    /// 不管之前卡在预设还是手动，换壁纸就变色。
    func wallpaperChanged() {
        mode = .auto; presetID = nil
        refreshAuto()
    }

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
    /// 显式 RGBA 上下文保证字节序，不依赖 renderer 默认格式。
    static func extract(from image: UIImage) -> Palette? {
        let side = 64
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let ctx = CGContext(
            data: &pixels, width: side, height: side,
            bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cg = image.cgImage else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))

        struct Bucket { var r = 0.0, g = 0.0, b = 0.0, w = 0.0, satW = 0.0 }
        var buckets = [Bucket](repeating: Bucket(), count: 12)
        for i in 0..<(side * side) {
            let off = i * 4
            let a = Double(pixels[off + 3]) / 255
            guard a > 0.05 else { continue }
            let r = min(1, Double(pixels[off]) / 255 / a)
            let g = min(1, Double(pixels[off + 1]) / 255 / a)
            let b = min(1, Double(pixels[off + 2]) / 255 / a)
            var h: CGFloat = 0, sat: CGFloat = 0, v: CGFloat = 0, alpha: CGFloat = 0
            UIColor(red: r, green: g, blue: b, alpha: 1)
                .getHue(&h, saturation: &sat, brightness: &v, alpha: &alpha)
            guard sat >= 0.08, v >= 0.05, v <= 0.99 else { continue }
            let idx = min(11, Int(h * 12))
            // 饱和度平方加权：鲜艳色说了算，不被大片淡色背景淹没。
            let w = 0.1 + Double(sat) * Double(sat) * 2
            buckets[idx].r += r * w; buckets[idx].g += g * w; buckets[idx].b += b * w
            buckets[idx].w += w; buckets[idx].satW += Double(sat) * w
        }
        let ranked = buckets.enumerated().filter { $0.element.w > 0 }
            .sorted { $0.element.w > $1.element.w }
        guard let top = ranked.first else { return nil }
        func avg(_ bk: Bucket) -> RGBColor { RGBColor(bk.r / bk.w, bk.g / bk.w, bk.b / bk.w) }
        let primary = avg(top.element)
        let second = ranked.first { abs($0.offset - top.offset) >= 2 && abs($0.offset - top.offset) <= 10 }
        let secondary = second.map { avg($0.element) } ?? primary.lightened(0.3)
        // 强调色取平均饱和度最高的桶，按钮色跟壁纸走得更明显。
        // A few saturated noise pixels (icon, watermark) used to win
        // the accent outright; require a real share of the image.
        let vividCandidates = ranked.filter { $0.element.w >= top.element.w * 0.08 }
        let vividBucket = vividCandidates.max {
            ($0.element.satW / $0.element.w) < ($1.element.satW / $1.element.w)
        } ?? top
        return Palette(primary: primary.lightened(0.15),
                       secondary: secondary.lightened(0.1),
                       accent: avg(vividBucket.element).vivid())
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
        mode = ProxyMode(rawValue: UserDefaults.standard.string(forKey: "decoder.proxyMode") ?? "") ?? .rule
    }
}
