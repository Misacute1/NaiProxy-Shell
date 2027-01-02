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
        /// 强调色固定粉色（白底黑字不变）。此前跟随壁纸取色，
        /// 壁纸偏蓝时整页强调色变蓝，不是夜夜要的粉。
        static var neon: SwiftUI.Color { SwiftUI.Color(red: 1.0, green: 0.37, blue: 0.63) }
        static var neonDim: SwiftUI.Color { SwiftUI.Color(red: 0.85, green: 0.28, blue: 0.52) }
        static var void: SwiftUI.Color { .white }
        static var surface: SwiftUI.Color { SwiftUI.Color.white.opacity(0.55) }
        static var surfaceElevated: SwiftUI.Color { SwiftUI.Color.white.opacity(0.72) }
        static var hairline: SwiftUI.Color { neon.opacity(0.35) }
        static var secondaryText: SwiftUI.Color { SwiftUI.Color(red: 0.42, green: 0.42, blue: 0.45) }
        static var primaryText: SwiftUI.Color { .black }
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

    /// Wallpaper-sampled Monet glass surface shared by cards and controls.
    struct PanelBackground: View {
        var cornerRadius: CGFloat = 14
        @ObservedObject private var themeStore = ThemeStore.shared
        @ObservedObject private var paletteStore = PaletteStore.shared

        var body: some View {
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .opacity(0.55)
                if #available(iOS 26.0, *) {
                    SwiftUI.Color.clear.glassEffect(.clear, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                }
            }
        }
    }
}

struct BrandGlyph: View {
    let symbol: String
    var size: CGFloat = 42

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
            .foregroundStyle(Brand.Color.neon)
            .frame(width: size, height: size)
            .background {
                Circle()
                    .fill(.ultraThinMaterial)
                    .overlay(Circle().fill(Brand.Color.neon.opacity(0.12)))
                    .overlay(Circle().strokeBorder(.white.opacity(0.58), lineWidth: 0.8))
            }
            .accessibilityHidden(true)
    }
}

struct BrandThemeModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .preferredColorScheme(.light)
            .tint(Brand.Color.neon)
            .background(SwiftUI.Color.white.ignoresSafeArea())
    }
}

extension View {
    func brandTheme() -> some View {
        modifier(BrandThemeModifier())
    }

    func brandPanel(cornerRadius: CGFloat = 14) -> some View {
        self
            .background(Brand.PanelBackground(cornerRadius: cornerRadius))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.9), Brand.Color.hairline.opacity(0.45), SwiftUI.Color.black.opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
            )
            .shadow(color: SwiftUI.Color.black.opacity(0.06), radius: 14, x: 0, y: 6)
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
