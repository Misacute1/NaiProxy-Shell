import Combine
import SwiftUI

enum AppTheme: String, CaseIterable, Identifiable {
    case white, pink, black
    var id: String { rawValue }
    var label: String {
        switch self {
        case .white: return "白"
        case .pink: return "粉"
        case .black: return "黑"
        }
    }
}

final class ThemeStore: ObservableObject {
    static let shared = ThemeStore()
    @Published var theme: AppTheme {
        didSet { UserDefaults.standard.set(theme.rawValue, forKey: "decoder.theme") }
    }
    @Published var glassOpacity: Double {
        didSet { UserDefaults.standard.set(glassOpacity, forKey: "decoder.glassOpacity") }
    }
    private init() {
        theme = AppTheme(rawValue: UserDefaults.standard.string(forKey: "decoder.theme") ?? "") ?? .white
        let saved = UserDefaults.standard.object(forKey: "decoder.glassOpacity") as? Double
        glassOpacity = saved ?? 0.82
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
