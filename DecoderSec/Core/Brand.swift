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
        /// Neon emerald from the mark.
        static let neon = SwiftUI.Color(red: 1.00, green: 0.37, blue: 0.64)
        static let neonDim = SwiftUI.Color(red: 0.88, green: 0.27, blue: 0.55)
        static var void: SwiftUI.Color {
            switch ThemeStore.shared.theme {
            case .white: return SwiftUI.Color(red: 0.99, green: 0.97, blue: 0.98)
            case .pink: return SwiftUI.Color(red: 1.00, green: 0.90, blue: 0.94)
            case .black: return SwiftUI.Color(red: 0.05, green: 0.04, blue: 0.06)
            }
        }
        static var surface: SwiftUI.Color {
            ThemeStore.shared.theme == .black
                ? SwiftUI.Color.white.opacity(0.12)
                : SwiftUI.Color.white.opacity(0.72)
        }
        static var surfaceElevated: SwiftUI.Color {
            ThemeStore.shared.theme == .black
                ? SwiftUI.Color.white.opacity(0.18)
                : SwiftUI.Color.white.opacity(0.88)
        }
        static var hairline: SwiftUI.Color {
            ThemeStore.shared.theme == .black
                ? SwiftUI.Color.white.opacity(0.25)
                : SwiftUI.Color.white.opacity(0.85)
        }
        static var secondaryText: SwiftUI.Color {
            ThemeStore.shared.theme == .black
                ? SwiftUI.Color.white.opacity(0.65)
                : SwiftUI.Color(red: 0.54, green: 0.42, blue: 0.50)
        }
        static var primaryText: SwiftUI.Color {
            ThemeStore.shared.theme == .black
                ? SwiftUI.Color.white
                : SwiftUI.Color(red: 0.20, green: 0.13, blue: 0.19)
        }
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

    /// Solid brand panel surface (glass hooks land when we adopt iOS 26-only chrome).
    struct PanelBackground: View {
        var cornerRadius: CGFloat = 14
        @ObservedObject private var themeStore = ThemeStore.shared

        var body: some View {
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Brand.Color.surface.opacity(themeStore.glassOpacity))
                if #available(iOS 26.0, *) {
                    SwiftUI.Color.clear.glassEffect(.clear, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                }
            }
        }
    }
}

struct BrandThemeModifier: ViewModifier {
    @ObservedObject private var themeStore = ThemeStore.shared
    func body(content: Content) -> some View {
        content
            .preferredColorScheme(ThemeStore.shared.theme == .black ? .dark : .light)
            .tint(Brand.Color.neon)
            .background(
                ZStack {
                    Brand.Color.void
                    Circle().fill(SwiftUI.Color(red: 1.0, green: 0.72, blue: 0.85).opacity(0.55))
                        .frame(width: 340, height: 340).blur(radius: 70)
                        .offset(x: 130, y: -300)
                    Circle().fill(SwiftUI.Color(red: 0.79, green: 0.72, blue: 1.0).opacity(0.5))
                        .frame(width: 320, height: 320).blur(radius: 80)
                        .offset(x: -140, y: 260)
                    Circle().fill(SwiftUI.Color(red: 0.68, green: 0.90, blue: 1.0).opacity(0.45))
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

    func brandPanel(cornerRadius: CGFloat = 14) -> some View {
        self
            .background(Brand.PanelBackground(cornerRadius: cornerRadius))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(Brand.Color.hairline, lineWidth: 1)
            )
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
