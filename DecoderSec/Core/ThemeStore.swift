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
