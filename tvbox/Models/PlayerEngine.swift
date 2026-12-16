import Foundation

/// 播放器引擎类型。
/// iOS 单内核 AetherEngine（ae-trial 分支替换 KSPlayer；HDR/DV/ISO/超分见报告）；
/// macOS 保留系统 AVPlayer。mpv 已整套移除（2026-12-16 用户拍板
/// 放弃 macOS 预留），旧存值 20 经 fromStoredValue 迁移到默认内核。
enum PlayerEngine: Int, CaseIterable, Identifiable {
    /// 系统 AVPlayer 内核（macOS 默认；iOS 直播可选、点播旧存值迁移到 AetherEngine）。
    case system = 0
    /// AetherEngine 内核（iOS 唯一点播内核；rawValue 30 沿用旧 KS 存值）。
    case aether = 30

    var id: Int { rawValue }

    /// UI 展示名。
    var title: String {
        switch self {
        case .system:
            return "系统播放器"
        case .aether:
            return "AetherEngine内核"
        }
    }

    /// 实际可供用户选择的播放器列表：iOS 只剩 AetherEngine；
    /// macOS 为系统播放器。
    static var availableEngines: [PlayerEngine] {
        #if os(iOS)
        return isAetherAvailable ? [.aether] : [.system]
        #else
        return [.system]
        #endif
    }

    /// 当前构建产物是否包含 AetherEngine 能力。
    static var isAetherAvailable: Bool {
        #if os(iOS) && canImport(AetherEngine)
        return true
        #else
        return false
        #endif
    }

    /// 默认内核：iOS 为 AetherEngine（对齐 Rex）；macOS 为系统播放器。
    static var defaultEngine: PlayerEngine {
        isAetherAvailable ? .aether : .system
    }

    /// 自动回退链（每集每内核只试一次）。
    /// 现无第二内核可回退：失败停在可见错误层重试/换源。
    /// 保留结构供以后加第二内核时接回。
    var fallbackChain: [PlayerEngine] {
        []
    }

    /// 从持久化值恢复播放器选项，并自动兜底到可用引擎。
    /// 旧值 system(0)/已移除的 VLC(10)/mpv(20) 在 iOS 不在可用
    /// 列表/已无此 case，统一迁移到 AetherEngine；macOS 的
    /// system 存值不变，mpv 存值迁移到系统播放器。
    static func fromStoredValue(_ rawValue: Int) -> PlayerEngine {
        guard let engine = PlayerEngine(rawValue: rawValue),
              availableEngines.contains(engine) else {
            return defaultEngine
        }
        return engine
    }
}
