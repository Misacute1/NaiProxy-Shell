//
//  Brand.swift
//  DecoderSec
//
//  decoder sec. brand tokens — OLED black + neon emerald, expressive type.
//

import SwiftUI

enum Brand {
    static let displayName = BrandIdentity.displayName
    static let shortName = BrandIdentity.shortName
    static let legalName = BrandIdentity.legalName
    static let tagline = BrandIdentity.tagline

    enum Color {
        /// 莫奈配色强调色（按钮/选中态/图标色）。
        static var neon: SwiftUI.Color { PaletteStore.shared.palette.accent.color }
        static var neonDim: SwiftUI.Color { PaletteStore.shared.palette.accent.darkened().color }
        static var void: SwiftUI.Color { PaletteStore.shared.palette.primary.lightened(0.66).color }
        static var surface: SwiftUI.Color { PaletteStore.shared.palette.primary.lightened(0.55).color.opacity(0.72) }
        static var surfaceElevated: SwiftUI.Color { PaletteStore.shared.palette.primary.lightened(0.82).color.opacity(0.88) }
        static var hairline: SwiftUI.Color { PaletteStore.shared.palette.accent.color.opacity(0.35) }
        static var secondaryText: SwiftUI.Color { PaletteStore.shared.palette.accent.darkened(0.62).mixed(with: RGBColor(0.45,0.42,0.45), 0.45).color }
        static var primaryText: SwiftUI.Color { SwiftUI.Color(red: 0.20, green: 0.13, blue: 0.19) }
        static let danger = SwiftUI.Color(red: 1.0, green: 0.35, blue: 0.35)
    }

    enum Font {
        /// Wordmark / hero — rounded display, not default Inter-like UI.
        static func display(_ size: CGFloat) -> SwiftUI.Font {
            .system(size: size, weight: .semibold, design: .rounded)
        }
        /// Status, chips, technical chrome.
        static func mono(_ size: CGFloat, weight: SwiftUI.Font.Weight = .medium) -> SwiftUI.Font {
            .system(size: size, weight: weight, design: .monospaced)
        }
        static func body(_ size: CGFloat = 16) -> SwiftUI.Font {
            .system(size: size, weight: .regular, design: .rounded)
        }
        static func callout(_ size: CGFloat = 14) -> SwiftUI.Font {
            .system(size: size, weight: .medium, design: .rounded)
        }
    }

    /// Fully transparent liquid glass (夜夜定版「我要全透明」):
    /// clear glass only — no white veil / frosted fill covering
    /// the wallpaper. Pre-iOS 26 falls back to a whisper of
    /// white so the shape still reads.
    struct PanelBackground: View {
        var cornerRadius: CGFloat = 14

        var body: some View {
            ZStack {
                if #available(iOS 26.0, *) {
                    SwiftUI.Color.clear.glassEffect(.clear, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                } else {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(SwiftUI.Color.white.opacity(0.10))
                }
                // Specular top edge — the liquid-glass highlight line.
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(LinearGradient(colors: [SwiftUI.Color.white.opacity(0.85), SwiftUI.Color.white.opacity(0.10)],
                                           startPoint: .top, endPoint: .bottom), lineWidth: 1)
            }
        }
    }
}

struct BrandThemeModifier: ViewModifier {
    @ObservedObject private var themeStore = ThemeStore.shared
    @ObservedObject private var paletteStore = PaletteStore.shared
    func body(content: Content) -> some View {
        content
            .preferredColorScheme(.light)
            .tint(Brand.Color.neon)
            .background(
                ZStack {
                    Brand.Color.void
                    Circle().fill(paletteStore.palette.primary.color.opacity(0.55))
                        .frame(width: 340, height: 340).blur(radius: 70)
                        .offset(x: 130, y: -300)
                    Circle().fill(paletteStore.palette.secondary.color.opacity(0.5))
                        .frame(width: 320, height: 320).blur(radius: 80)
                        .offset(x: -140, y: 260)
                    Circle().fill(paletteStore.palette.accent.color.opacity(0.30))
                        .frame(width: 240, height: 240).blur(radius: 70)
                        .offset(x: 150, y: 180)
                }
                .ignoresSafeArea()
            )
    }
}

extension View {
    func brandTheme() -> some View {
        modifier(BrandThemeModifier())
    }

    /// Interactive clear liquid glass for buttons/capsules:
    /// press gives the liquid-glass interaction feedback
    /// (夜夜定版「按钮全透明液态玻璃 + 交互效果」), not a
    /// static translucent fill.
    func interactiveGlass(cornerRadius: CGFloat = 16) -> some View {
        modifier(InteractiveGlassModifier(shape: .rounded(cornerRadius)))
    }

    func interactiveGlassCapsule() -> some View {
        modifier(InteractiveGlassModifier(shape: .capsule))
    }

    func brandPanel(cornerRadius: CGFloat = 14) -> some View {
        self
            .background(Brand.PanelBackground(cornerRadius: cornerRadius))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(LinearGradient(colors: [SwiftUI.Color.white.opacity(0.9), Brand.Color.hairline],
                                           startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
            )
            .shadow(color: PaletteStore.shared.palette.accent.color.opacity(0.14), radius: 16, x: 0, y: 8)
    }
}

struct NeonGlow: ViewModifier {
    var radius: CGFloat = 12
    var opacity: Double = 0.4

    func body(content: Content) -> some View {
        content
            .shadow(color: Brand.Color.neon.opacity(opacity), radius: radius, x: 0, y: 0)
            .shadow(color: Brand.Color.neon.opacity(opacity * 0.35), radius: radius * 1.8, x: 0, y: 0)
    }
}

extension View {
    func neonGlow(radius: CGFloat = 12, opacity: Double = 0.4) -> some View {
        modifier(NeonGlow(radius: radius, opacity: opacity))
    }
}


struct InteractiveGlassModifier: ViewModifier {
    enum ShapeKind { case rounded(CGFloat), capsule }
    var shape: ShapeKind

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            switch shape {
            case .rounded(let radius):
                content.glassEffect(.clear.interactive(),
                                    in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            case .capsule:
                content.glassEffect(.clear.interactive(), in: Capsule())
            }
        } else {
            switch shape {
            case .rounded(let radius):
                content.background(SwiftUI.Color.white.opacity(0.12),
                                   in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            case .capsule:
                content.background(SwiftUI.Color.white.opacity(0.12), in: Capsule())
            }
        }
    }
}
