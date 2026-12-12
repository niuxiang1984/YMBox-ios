import SwiftUI

/// 默认跟随系统；手动选择会跨启动、跨窗口保存。
///
/// 纯黑模式已删除（用户 2026-12-12）：`.pureBlack` 仅保留解码
/// 旧存储值，启动时由 `AppAppearanceModifier` 迁移为 `.dark`，
/// 不出现在可选列表里。
enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark
    /// 旧版纯黑（已删除，仅迁移解码用）。
    case pureBlack

    static var allCases: [AppAppearance] { [.system, .light, .dark] }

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

    /// 是否为旧版纯黑存储值（待迁移为深色）。
    var isPureBlack: Bool { self == .pureBlack }
}
