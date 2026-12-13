import Foundation

/// 播放器引擎类型。
/// iOS 单内核 AetherEngine（ae-trial 分支替换 KSPlayer；HDR/DV/ISO/超分见报告）；macOS 保留系统/mpv 原状。
enum PlayerEngine: Int, CaseIterable, Identifiable {
    /// 系统 AVPlayer 内核（仅 macOS 可选；iOS 旧存值迁移到 AetherEngine）。
    case system = 0
    /// mpv 内核（仅 macOS）。
    case mpv = 20
    /// AetherEngine 内核（iOS 唯一内核；rawValue 30 沿用旧 KS 存值）。
    case aether = 30

    var id: Int { rawValue }

    /// UI 展示名。
    var title: String {
        switch self {
        case .system:
            return "系统播放器"
        case .mpv:
            return "mpv播放器"
        case .aether:
            return "AetherEngine内核"
        }
    }

    /// 实际可供用户选择的播放器列表：iOS 只剩 AetherEngine；
    /// macOS 为系统 + mpv（mpv 链接时）。
    static var availableEngines: [PlayerEngine] {
        #if os(iOS)
        return isAetherAvailable ? [.aether] : [.system]
        #else
        var engines: [PlayerEngine] = [.system]
        if isMPVAvailable { engines.append(.mpv) }
        return engines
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
    /// AetherEngine 是 iOS 单内核，失败不再跳内核，停在可见错误层
    /// 重试/换源；macOS 保留系统与 mpv 互为回退的原状。
    var fallbackChain: [PlayerEngine] {
        switch self {
        case .aether: return []
        case .system: return [.mpv].filter { Self.availableEngines.contains($0) }
        case .mpv: return [.system].filter { Self.availableEngines.contains($0) }
        }
    }

    static var isMPVAvailable: Bool {
        #if os(macOS) && canImport(Libmpv)
        return true
        #else
        return false
        #endif
    }

    /// 从持久化值恢复播放器选项，并自动兜底到可用引擎。
    /// 旧值 system(0)/已移除的 VLC(10) 在 iOS 不在可用列表/已无此
    /// case，统一迁移到 AetherEngine；macOS 的 system/mpv 存值不变。
    static func fromStoredValue(_ rawValue: Int) -> PlayerEngine {
        guard let engine = PlayerEngine(rawValue: rawValue),
              availableEngines.contains(engine) else {
            return defaultEngine
        }
        return engine
    }
}

/// 视频解码模式
enum VideoDecodeMode: Int, CaseIterable, Identifiable {
    /// 自动策略，优先硬解，失败时用户可切换。
    case auto = 0
    /// 强制硬解。
    case hardware = 1
    /// 强制软解。
    case software = 2
    
    var id: Int { rawValue }
    
    var title: String {
        switch self {
        case .auto:
            return "自动"
        case .hardware:
            return "硬解码"
        case .software:
            return "软解码"
        }
    }
    
    static func fromStoredValue(_ rawValue: Int) -> VideoDecodeMode {
        VideoDecodeMode(rawValue: rawValue) ?? .auto
    }

    /// Apple VideoToolbox 优先；不支持的编码由 mpv 回退，实际状态读取 hwdec-current。
    var mpvHardwareDecodeOption: String {
        self == .software ? "no" : "videotoolbox"
    }
}
