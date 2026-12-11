import SwiftUI

/// 默认跟随系统；手动选择会跨启动、跨窗口保存。
///
/// 纯黑深色有两种入口且保持同步（见 `AppearanceSettingsView` 与
/// `AppAppearanceModifier`）：本枚举的 `.pureBlack` 选项，以及独立开关
/// `@AppStorage(AppTheme.pureBlackStorageKey)`（"ym_pure_black_dark"，
/// 首页背景据此决定是否纯黑底）。开关单独开启时，深色模式下同样纯黑。
enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark
    /// 深色 + 纯黑背景。
    case pureBlack

    static let storageKey = "app_appearance"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        case .pureBlack: return "纯黑"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark, .pureBlack: return .dark
        }
    }

    /// 是否为纯黑深色选项。
    var isPureBlack: Bool { self == .pureBlack }
}
