import SwiftUI
import ImageIO
import CryptoKit

#if os(macOS)
import AppKit
#endif

/// 配置键定义 - 对应 Android 版 HawkConfig.java
struct HawkConfig {
    static let API_URL = "api_url"
    static let HOME_API = "home_api"
    static let HOME_REC = "home_rec"
    static let PLAY_TYPE = "play_type"
    static let PLAY_TYPE_VOD = "play_type_vod"
    static let PLAY_TYPE_LIVE = "play_type_live"
    /// KSPlayer 单内核一次性迁移标记（旧存值自动切 KSPlayer）。
    static let PLAY_KS_DEFAULT_MIGRATED = "play_ks_default_migrated"
    static let SEARCH_VIEW = "search_view"
    static let LIVE_API_URL = "live_api_url"
    /// 直播跟随点播源开关（默认开，对齐 Android 跟随点播源卡）：
    /// 开=直播用点播配置里的直播地址，关=用单独直播订阅。
    /// 旧数据无此键时按直播地址是否为空迁移（空=跟随）。
    static let LIVE_FOLLOW_VOD = "live_follow_vod"
    static let PARSE_WEBVIEW = "parse_webview"
    static let IJK_CODEC = "ijk_codec"
    static let RENDER_TYPE = "render_type"
    static let PLAY_SCALE = "play_scale"
    /// 画面比例（0 原始/1 16:9/2 4:3/3 21:9，与画面适配方式
    /// PLAY_SCALE 两组并存可组合；直播 LIVE_SCALE 独立不动）。
    static let PLAY_ASPECT_RATIO = "play_aspect_ratio"
    static let PLAY_SPEED = "play_speed"
    static let PLAY_VOLUME = "play_volume"
    static let PLAY_DECODE_MODE = "play_decode_mode"
    static let PLAY_TIME_STEP = "play_time_step"
    static let HOME_REC_STYLE = "home_rec_style"
    static let HISTORY_NUM = "history_num"
    static let SEARCH_HISTORY = "search_history"
    /// 默认启动页：0 点播（首页）/ 1 直播，对齐 Android 默认启动页。
    static let DEFAULT_START_PAGE = "default_start_page"
    /// 跳过片头秒数（0 关闭，0...300）。
    static let PLAY_SKIP_INTRO = "play_skip_intro_seconds"
    /// 跳过片尾秒数（0 关闭，0...300）：距尾达此值自动切集。
    static let PLAY_SKIP_OUTRO = "play_skip_outro_seconds"
    /// 自动连播开关（默认开）：关则播完停住，手动下一集不受影响。
    static let PLAY_AUTO_NEXT = "play_auto_next"
    /// 音乐播放页自动打开（默认开，对齐 Android music_auto_open_page）：
    /// 纯音频内容起播自动进音频模式。
    static let MUSIC_AUTO_OPEN_PAGE = "music_auto_open_page"
    /// M3U8 净化去广告（临时默认关：2026-12-12 真机全资源
    /// 起播失败，恢复直连可播后再逐项恢复默认开）。
    static let M3U8_PURIFY = "m3u8_purify"
    /// 预缓冲到本地文件 Beta（临时默认关，见 M3U8_PURIFY）：
    /// 所有资源经本地代理落盘缓存（HLS 分片/直链稀疏块），
    /// 暂停继续预拉到上限。
    static let PREBUFFER_FILE = "prebuffer_to_file"
    /// Wi-Fi 落盘缓存上限 MB（256/512/1024/2048/4096/8192，默认 2048）。
    static let PREBUFFER_WIFI_LIMIT_MB = "prebuffer_wifi_limit_mb"
    /// 蜂窝落盘缓存上限 MB（同档，默认 1024）。
    static let PREBUFFER_CELLULAR_LIMIT_MB = "prebuffer_cellular_limit_mb"
    /// 关闭播放器时清空视频缓存（默认开）：返回退出删
    /// 全部影视资源缓存（不含 TMDB/弹幕/图片缓存），
    /// 彻底关闭 App 下次启动清，切后台不删。切集删
    /// 上一集不受此开关控制（始终删，预载下一集保留）。
    static let PREBUFFER_CLEAR_ON_CLOSE = "prebuffer_clear_on_close"
    /// 预载下一集（临时默认关，见 M3U8_PURIFY）。
    static let PRELOAD_NEXT_EPISODE = "preload_next_episode"
    /// 进入详情后预加载：0 始终开启 / 1 仅 Wi-Fi / 2 始终关闭
    /// （临时默认 2，见 M3U8_PURIFY）。
    static let DETAIL_PRELOAD_MODE = "detail_preload_mode"
    /// 拖动时预览画面（默认开，对齐 Rex 进度预览组）。
    static let SEEK_PREVIEW_THUMBNAIL = "seek_preview_thumbnail"
    /// 长按倍速（2...4，默认 3；倍速档位对齐 Rex 最高 4 倍。
    /// KS 2.3.4 代码层不钳倍速：FFmpeg 引擎 timePitch 上限 32，
    /// AVPlayer 引擎直写 player.rate，>2 倍取决于流的
    /// canPlayFastForward，Rex 同内核已提供 4 倍档）。
    static let PLAY_LONG_PRESS_SPEED = "play_long_press_speed"
    /// 无痕模式（默认关）：开启不写播放历史。
    static let PREF_INCOGNITO = "pref_incognito_mode"
    /// 禁用手势控制（默认关）：亮度/音量竖滑失效，横滑进度保留。
    static let PREF_DISABLE_GESTURES = "pref_disable_gesture_control"
    /// 双击两侧快进快退（默认开）：关则双击任意位置暂停/播放。
    static let PLAY_DOUBLE_TAP_SEEK = "play_double_tap_seek"
    /// 上滑进后台自动画中画（默认开）。
    static let PLAY_AUTO_PIP_BACKGROUND = "play_auto_pip_background"
    /// 暂停进后台回播放界面自动播放（默认开）。
    static let PLAY_AUTO_RESUME_FOREGROUND = "play_auto_resume_foreground"
    /// 导航栏隐藏直播（默认关）：底栏/侧栏直播入口隐藏。
    static let PREF_HIDE_LIVE_TAB = "pref_hide_live_tab"
    /// 收藏页布局列数：2 双列 / 3 三列（默认三列，对齐 Android）。
    static let PREF_FAVORITES_COLUMNS = "pref_favorites_columns"
    /// 弹幕开关（播放器内开关同键，默认开，对齐 Android）。
    static let DANMAKU_ON = "player_danmaku_on"
    /// 弹幕 API 地址（手填优先于配置顶层 danmaku 字段，空则用配置/内置）。
    static let DANMAKU_API = "player_danmaku_api"
    /// 弹幕透明度（0.1...1，默认 1，对齐 Android）。
    static let DANMAKU_ALPHA = "player_danmaku_alpha"
    /// 弹幕字号缩放（0.6...2，默认 0.8，对齐 Android）。
    static let DANMAKU_SIZE = "player_danmaku_size"
    /// 弹幕速度倍率（默认 1.5，对齐 Android）。
    static let DANMAKU_SPEED = "player_danmaku_speed"
    /// 弹幕最大行数（1...15，默认 3，对齐 Android）。
    static let DANMAKU_MAX_LINE = "player_danmaku_max_line"
    /// 弹幕随机颜色（默认关，对齐 Android DANMU_RANDOM_COLOR）。
    static let DANMAKU_RANDOM_COLOR = "player_danmaku_random_color"
    /// 花式弹幕（默认开，对齐 Android DANMAKU_FANCY）。
    static let DANMAKU_FANCY = "player_danmaku_fancy"
    /// 花式弹幕比例（%，0...100，默认 30；样式权重等比缩放）。
    static let DANMAKU_FANCY_RATIO = "player_danmaku_fancy_ratio"
    /// 弹幕图标（默认开，对齐 Android DANMAKU_ICON；花式关时不生效）。
    static let DANMAKU_ICON = "player_danmaku_icon"
    /// 弹幕行距倍率（0.8...2，默认 1；轨道高=字号×1.35×倍率）。
    static let DANMAKU_LINE_SPACING = "player_danmaku_line_spacing"
    /// 弹幕间距（pt，0...120，默认 24；同轨前条尾部+间距
    /// 完全离开右边缘后才放下一条）。
    static let DANMAKU_SPACING = "player_danmaku_spacing"
    /// 字幕样式（借鉴 Arcane 字幕设置形态）：字号档/底距/背景浓度。
    static let SUBTITLE_SIZE = "player_subtitle_size"
    static let SUBTITLE_BOTTOM = "player_subtitle_bottom"
    static let SUBTITLE_BG = "player_subtitle_bg"
    /// 第二字幕延迟（秒）。
    static let SUBTITLE_DELAY = "player_subtitle_delay"
    /// assrt 在线字幕 token（用户自填，空则只查迅雷）。
    static let ASSRT_TOKEN = "player_assrt_token"
    /// 直播显示时间（默认关，对齐 Android 偏好设置）。
    static let LIVE_SHOW_TIME = "live_show_time"
    /// 直播显示网速（默认关；网速采样未接通时仅存开关）。
    static let LIVE_SHOW_SPEED = "live_show_speed"
    /// 直播换台反转（默认关）：上下滑/横滑换台方向取反。
    static let LIVE_REVERSE = "live_reverse_channel"
    /// 直播跨选分类（默认关）：换台到组边界是否跨分组循环。
    static let LIVE_CROSS_GROUP = "live_cross_group"
    /// 直播超时换源秒数（5/10/15/20/25/30，默认 10）。
    static let LIVE_TIMEOUT = "live_connect_timeout"
    /// 直播画面比例（0 默认/1 16:9/2 4:3/3 填充/4 原始/5 裁剪）。
    static let LIVE_SCALE = "live_player_scale"
    /// 上次观看直播频道标识（分组名@@频道名）。
    static let LIVE_LAST_CHANNEL = "live_last_channel"
}

/// 设置值读取（集中默认值与钳制，消费点统一走这里，避免各处默认不一致）。
/// 写入侧用 `@AppStorage(HawkConfig.xxx)` 绑同一键，默认值须与此处一致。
enum AppSettings {
    /// 历史记录上限（条）：30 / 50 / 100，默认 30，对齐 Android。
    static var historyLimit: Int {
        let stored = UserDefaults.standard.integer(forKey: HawkConfig.HISTORY_NUM)
        return [30, 50, 100].contains(stored) ? stored : 30
    }

    /// 默认启动页是否为直播（默认点播）。
    static var defaultStartPageIsLive: Bool {
        UserDefaults.standard.integer(forKey: HawkConfig.DEFAULT_START_PAGE) == 1
    }

    /// 跳过片头秒数（0 关闭，钳制 0...300）。
    static var skipIntroSeconds: Int {
        min(max(UserDefaults.standard.integer(forKey: HawkConfig.PLAY_SKIP_INTRO), 0), 300)
    }

    /// 跳过片尾秒数（0 关闭，钳制 0...300）。
    static var skipOutroSeconds: Int {
        min(max(UserDefaults.standard.integer(forKey: HawkConfig.PLAY_SKIP_OUTRO), 0), 300)
    }

    // 片头片尾按剧保存（倍速全局 PLAY_SPEED）：剧名→[片头,片尾]，
    // 未设过的剧用全局默认（设置页滑杆），换资源/换集保留。
    private static let skipMarksKey = "play_skip_marks_by_show"
    static func skipMarks(show: String) -> (intro: Int, outro: Int) {
        let key = show.trimmingCharacters(in: .whitespaces)
        if !key.isEmpty,
           let dict = UserDefaults.standard.dictionary(forKey: skipMarksKey),
           let pair = dict[key] as? [Int], pair.count == 2 {
            return (min(max(pair[0], 0), 300), min(max(pair[1], 0), 300))
        }
        return (0, 0)
    }
    // 倍速：设置页 PLAY_SPEED 为全局默认，播放页按剧覆盖。
    private static let rateByShowKey = "play_rate_by_show"
    static func playbackRate(show: String) -> Double {
        let key = show.trimmingCharacters(in: .whitespaces)
        if !key.isEmpty,
           let dict = UserDefaults.standard.dictionary(forKey: rateByShowKey),
           let value = dict[key] as? Double, value > 0 {
            return value
        }
        let global = UserDefaults.standard.double(forKey: HawkConfig.PLAY_SPEED)
        return global > 0 ? global : 1
    }
    static func setPlaybackRate(show: String, rate: Double) {
        let key = show.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, rate > 0 else { return }
        var dict = UserDefaults.standard.dictionary(forKey: rateByShowKey) ?? [:]
        dict[key] = rate
        UserDefaults.standard.set(dict, forKey: rateByShowKey)
    }
    // 画面适配+比例按剧保存（与片头片尾同口径以剧名为键）：
    // 剧名→[填充档, 比例档]；未设过的剧用旧全局值作首次默认
    // （设置页仍改全局默认），播放页设置只写本剧。
    private static let aspectByShowKey = "play_aspect_by_show"
    static func playAspect(show: String) -> (scale: Int, ratio: Int) {
        let key = show.trimmingCharacters(in: .whitespaces)
        if !key.isEmpty,
           let dict = UserDefaults.standard.dictionary(forKey: aspectByShowKey),
           let pair = dict[key] as? [Int], pair.count == 2 {
            return (pair[0], pair[1])
        }
        return (UserDefaults.standard.integer(forKey: HawkConfig.PLAY_SCALE),
                UserDefaults.standard.integer(forKey: HawkConfig.PLAY_ASPECT_RATIO))
    }
    static func setPlayAspect(show: String, scale: Int, ratio: Int) {
        let key = show.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return }
        var dict = UserDefaults.standard.dictionary(forKey: aspectByShowKey) ?? [:]
        dict[key] = [scale, ratio]
        UserDefaults.standard.set(dict, forKey: aspectByShowKey)
    }
    static func setSkipMarks(show: String, intro: Int, outro: Int) {
        let key = show.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return }
        var dict = UserDefaults.standard.dictionary(forKey: skipMarksKey) ?? [:]
        dict[key] = [min(max(intro, 0), 300), min(max(outro, 0), 300)]
        UserDefaults.standard.set(dict, forKey: skipMarksKey)
    }

    /// 自动连播（默认开，与接通前恒开行为一致）。
    static var autoPlayNext: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: HawkConfig.PLAY_AUTO_NEXT) == nil
            ? true
            : defaults.bool(forKey: HawkConfig.PLAY_AUTO_NEXT)
    }

    /// 直播跟随点播源：无存值时由调用方按直播地址空否迁移，
    /// 这里只读已落盘的开关（默认开）。
    static var liveFollowVod: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: HawkConfig.LIVE_FOLLOW_VOD) == nil
            ? true
            : defaults.bool(forKey: HawkConfig.LIVE_FOLLOW_VOD)
    }

    /// 音乐播放页自动打开（默认开）。
    static var musicAutoOpenPage: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: HawkConfig.MUSIC_AUTO_OPEN_PAGE) == nil
            ? true
            : defaults.bool(forKey: HawkConfig.MUSIC_AUTO_OPEN_PAGE)
    }

    /// 播放安全模式迁移（2026-12-12）：预缓冲代理/去广告净化/
    /// 详情预加载/预载下一集叠加致真机全资源 avformat 打不开，
    /// 且 fail-open 回退的原地址已被预载提前消费。一次性把四项
    /// 强制关（覆盖此前默认开期间可能落盘的 true），开关保留，
    /// 用户确认直连可播后可手动逐项打开验证。
    private static let playbackSafeModeKey = "playback_safe_mode_20261212"
    private static func applyPlaybackSafeModeIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: playbackSafeModeKey) else { return }
        defaults.set(true, forKey: playbackSafeModeKey)
        defaults.set(false, forKey: HawkConfig.M3U8_PURIFY)
        defaults.set(false, forKey: HawkConfig.PREBUFFER_FILE)
        defaults.set(false, forKey: HawkConfig.PRELOAD_NEXT_EPISODE)
        defaults.set(2, forKey: HawkConfig.DETAIL_PRELOAD_MODE)
    }

    /// M3U8 净化去广告（临时默认关，见播放安全模式）。
    static var m3u8Purify: Bool {
        applyPlaybackSafeModeIfNeeded()
        return UserDefaults.standard.bool(forKey: HawkConfig.M3U8_PURIFY)
    }

    private static func boolDefaultTrue(_ key: String) -> Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: key) == nil
            ? true
            : defaults.bool(forKey: key)
    }

    /// 预缓冲到本地文件 Beta（临时默认关，见播放安全模式）。
    static var prebufferToFile: Bool {
        applyPlaybackSafeModeIfNeeded()
        return UserDefaults.standard.bool(forKey: HawkConfig.PREBUFFER_FILE)
    }

    /// 关闭播放器时清空视频缓存（默认开）。
    static var prebufferClearOnClose: Bool {
        boolDefaultTrue(HawkConfig.PREBUFFER_CLEAR_ON_CLOSE)
    }

    /// 预载下一集（临时默认关，见播放安全模式）。
    static var preloadNextEpisode: Bool {
        applyPlaybackSafeModeIfNeeded()
        return UserDefaults.standard.bool(forKey: HawkConfig.PRELOAD_NEXT_EPISODE)
    }

    /// 缓冲上限档位 MB。
    static let prebufferLimitOptionsMB = [256, 512, 1024, 2048, 4096, 8192]

    static func prebufferLimitTitle(_ mb: Int) -> String {
        mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB"
    }

    /// Wi-Fi 缓冲上限 MB（默认 2048）。
    static var prebufferWifiLimitMB: Int {
        let stored = UserDefaults.standard.integer(forKey: HawkConfig.PREBUFFER_WIFI_LIMIT_MB)
        return prebufferLimitOptionsMB.contains(stored) ? stored : 2048
    }

    /// 蜂窝网络缓冲上限 MB（默认 1024）。
    static var prebufferCellularLimitMB: Int {
        let stored = UserDefaults.standard.integer(forKey: HawkConfig.PREBUFFER_CELLULAR_LIMIT_MB)
        return prebufferLimitOptionsMB.contains(stored) ? stored : 1024
    }

    /// 上滑进后台自动画中画（默认开）。
    static var autoPiPOnBackground: Bool {
        boolDefaultTrue(HawkConfig.PLAY_AUTO_PIP_BACKGROUND)
    }

    /// 暂停进后台回播放界面自动播放（默认开）。
    static var autoResumeOnForeground: Bool {
        boolDefaultTrue(HawkConfig.PLAY_AUTO_RESUME_FOREGROUND)
    }

    /// 拖动时预览画面（默认开）。
    static var seekPreviewThumbnail: Bool {
        boolDefaultTrue(HawkConfig.SEEK_PREVIEW_THUMBNAIL)
    }

    /// 进入详情后预加载：0 始终开启 / 1 仅 Wi-Fi / 2 始终关闭
    /// （临时默认 2，见播放安全模式）。
    static var detailPreloadMode: Int {
        applyPlaybackSafeModeIfNeeded()
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: HawkConfig.DETAIL_PRELOAD_MODE) != nil
        else { return 2 }
        let stored = defaults.integer(forKey: HawkConfig.DETAIL_PRELOAD_MODE)
        return (0...2).contains(stored) ? stored : 2
    }

    /// 无痕模式（默认关）。
    static var incognitoMode: Bool {
        UserDefaults.standard.bool(forKey: HawkConfig.PREF_INCOGNITO)
    }

    /// 导航栏隐藏直播（默认关）。
    static var hideLiveTab: Bool {
        UserDefaults.standard.bool(forKey: HawkConfig.PREF_HIDE_LIVE_TAB)
    }

    /// 长按倍速（AE 视频上限 2x：默认 2，钳制 1...2，不显示假 3x/4x）。
    static var longPressSpeed: Double {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: HawkConfig.PLAY_LONG_PRESS_SPEED) != nil else { return 2 }
        return min(max(defaults.double(forKey: HawkConfig.PLAY_LONG_PRESS_SPEED), 1), 2)
    }
}

/// 仅用于错误提示和日志展示，避免把 URL 中的凭据直接暴露给用户。
enum SensitiveURLRedactor {
    private static let sensitiveQueryNames: Set<String> = [
        "accesskey", "accesstoken", "apikey", "auth", "authorization",
        "code", "cookie", "credential", "key", "password", "passwd", "pwd",
        "secret", "session", "sessionid", "sig", "sign", "signature", "ticket",
        "token", "xamzcredential", "xamzsignature"
    ]
    private static let sensitiveQueryFragments = [
        "auth", "cookie", "credential", "password", "secret", "session",
        "signature", "token"
    ]

    static func redact(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let authorityRedacted = redactAuthority(in: trimmed)
        guard var components = URLComponents(string: authorityRedacted) else {
            return authorityRedacted
        }

        var changed = authorityRedacted != trimmed
        if components.user != nil || components.password != nil {
            components.user = nil
            components.password = nil
            changed = true
        }
        if let items = components.queryItems {
            let redactedItems = items.map { item -> URLQueryItem in
                let normalizedName = item.name
                    .lowercased()
                    .filter { $0.isLetter }
                guard isSensitiveQueryName(normalizedName), item.value != nil else {
                    return item
                }
                changed = true
                return URLQueryItem(name: item.name, value: "REDACTED")
            }
            components.queryItems = redactedItems
        }
        if components.fragment != nil {
            components.fragment = nil
            changed = true
        }
        return changed ? (components.string ?? authorityRedacted) : trimmed
    }

    static func containsSensitiveData(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return redact(trimmed) != trimmed
    }

    private static func isSensitiveQueryName(_ normalizedName: String) -> Bool {
        sensitiveQueryNames.contains(normalizedName)
            || sensitiveQueryFragments.contains(where: normalizedName.contains)
    }

    private static func redactAuthority(in value: String) -> String {
        guard let schemeRange = value.range(of: "://") else { return value }
        let authorityStart = schemeRange.upperBound
        let suffix = value[authorityStart...]
        let authorityEnd = suffix.firstIndex(where: { "/?#".contains($0) }) ?? value.endIndex
        let authority = value[authorityStart..<authorityEnd]
        guard let atIndex = authority.lastIndex(of: "@") else { return value }
        return String(value[..<authorityStart]) + String(value[value.index(after: atIndex)...])
    }
}

/// 通用 Swift 扩展
extension String {
    /// 移除 HTML 标签
    var stripHTML: String {
        replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    /// 是否为有效 URL
    var isValidURL: Bool {
        guard let url = URL(string: self) else { return false }
        return url.scheme == "http" || url.scheme == "https"
    }
}

extension Date {
    /// 格式化日期显示
    var displayString: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM/dd HH:mm"
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter.string(from: self)
    }
    
    var timeString: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: self)
    }
    
    /// 首页日期显示
    var homeDateString: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy/MM/dd EEEE HH:mm:ss"
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter.string(from: self)
    }
}

extension Int {
    /// 播放时长格式化
    var durationString: String {
        let hours = self / 3600
        let minutes = (self % 3600) / 60
        let seconds = self % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

extension Double {
    /// 播放时长格式化
    var durationString: String {
        Int(self).durationString
    }
}

// MARK: - Design System (Merged from DesignSystem.swift)

/// 全局主题：种子色（默认红 #D02020，可在外观设置中自定义）驱动主色与渐变。
///
/// `primary` 直接读 UserDefaults，不是响应式状态；需要随种子色变化重绘的
/// 视图应同时绑定 `@AppStorage(AppTheme.seedColorStorageKey)` 触发刷新。
struct AppTheme {
    /// 种子色在 UserDefaults 中的键（值为 6 位十六进制 RGB，如 "D02020"）。
    static let seedColorStorageKey = "ym_seed_color_hex"
    /// 默认种子色：种子红 #D02020。
    static let defaultSeedColorHex = "D02020"

    /// 当前种子色十六进制值；存储值缺失或非法时回退默认红。
    static var seedColorHex: String {
        let stored = UserDefaults.standard.string(forKey: seedColorStorageKey) ?? ""
        return normalizedSeedColorHex(stored) ?? defaultSeedColorHex
    }

    /// 主色：当前种子色。
    static var primary: Color { Color(hex: seedColorHex) }

    /// 主渐变（种子红系：深 → 种子 → 浅），供整页背景等大面积使用。
    static var primaryGradient: LinearGradient {
        LinearGradient(
            colors: [shadedPrimary(0.62), shadedPrimary(0.85), primary],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    /// 强调渐变（种子红系：种子 → 提亮），供按钮、徽标等小面积使用。
    static var accentGradient: LinearGradient {
        LinearGradient(
            colors: [primary, lightenedPrimary(0.28)],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    static let background = Color("ThemeBackground")
    static let glassBackgroud = Color.primary.opacity(0.1)
    static let cardRadius: CGFloat = 16
    static let glassRadius: CGFloat = 20

    // MARK: 首页布局规格（对齐 Android 实测值，供首页批次引用）

    /// 横向货架卡片宽度。
    static let shelfCardWidth: CGFloat = 110
    /// 横向货架卡片间距。
    static let shelfSpacing: CGFloat = 12
    /// 页面左右边距。
    static let pageHorizontalMargin: CGFloat = 16
    /// 网格列数。
    static let gridColumnCount = 3
    /// 网格横向间距。
    static let gridHorizontalSpacing: CGFloat = 12
    /// 网格纵向间距。
    static let gridVerticalSpacing: CGFloat = 16

    // MARK: 种子色派生

    /// 规范化种子色：去 `#`、转大写，仅接受 6 位十六进制 RGB。
    static func normalizedSeedColorHex(_ raw: String) -> String? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        guard cleaned.count == 6,
              cleaned.allSatisfy({ $0.isHexDigit }) else { return nil }
        return cleaned
    }

    /// 种子色按比例压暗（factor < 1）或提亮（factor > 1，钳制到 1）。
    static func shadedPrimary(_ factor: Double) -> Color {
        let (r, g, b) = seedComponents
        return Color(
            .sRGB,
            red: min(1, r * factor),
            green: min(1, g * factor),
            blue: min(1, b * factor),
            opacity: 1
        )
    }

    /// 种子色向白色混合提亮（amount 为白色占比 0...1）。
    static func lightenedPrimary(_ amount: Double) -> Color {
        let (r, g, b) = seedComponents
        let t = min(max(amount, 0), 1)
        return Color(
            .sRGB,
            red: r + (1 - r) * t,
            green: g + (1 - g) * t,
            blue: b + (1 - b) * t,
            opacity: 1
        )
    }

    private static var seedComponents: (red: Double, green: Double, blue: Double) {
        var value: UInt64 = 0
        Scanner(string: seedColorHex).scanHexInt64(&value)
        return (
            Double((value >> 16) & 0xFF) / 255,
            Double((value >> 8) & 0xFF) / 255,
            Double(value & 0xFF) / 255
        )
    }
}

extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let a, r, g, b: UInt64
        switch hex.count {
        case 3: // RGB (12-bit)
            (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6: // RGB (24-bit)
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8: // ARGB (32-bit)
            (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            (a, r, g, b) = (1, 1, 1, 0)
        }
        self.init(
            .sRGB,
            red: Double(r) / 255,
            green: Double(g) / 255,
            blue: Double(b) / 255,
            opacity: Double(a) / 255
        )
    }
}

// 玻璃拟态基础组件
struct GlassBackground: ViewModifier {
    var cornerRadius: CGFloat = AppTheme.glassRadius
    
    func body(content: Content) -> some View {
        content
            #if os(iOS)
            .background(.ultraThinMaterial)
            #else
            .background(VisualEffectView().opacity(0.85))
            #endif
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .stroke(Color.primary.opacity(0.15), lineWidth: 0.5)
                    .allowsHitTesting(false)
            )
            .shadow(color: Color.black.opacity(0.3), radius: 10, x: 0, y: 5)
    }
}

#if os(macOS)
struct VisualEffectView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .withinWindow
        view.state = .active
        view.material = .underWindowBackground
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
#endif

extension View {
    func glassCard(cornerRadius: CGFloat = AppTheme.glassRadius) -> some View {
        self.modifier(GlassBackground(cornerRadius: cornerRadius))
    }
}

// MARK: - Image URL

extension URL {
    /// 统一解析海报 URL，处理协议缺失和已知防盗链域名
    static func posterURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        
        var absolute = trimmed
        if absolute.hasPrefix("//") {
            absolute = "https:\(absolute)"
        }
        
        guard let originalURL = URL(string: absolute),
              ["http", "https"].contains(originalURL.scheme?.lowercased() ?? ""),
              let host = originalURL.host?.lowercased() else {
            return nil
        }
        
        // 部分源图片域名有防盗链，直接访问会 403，走代理兜底
        if host == "img.picbf.com",
           !SensitiveURLRedactor.containsSensitiveData(absolute) {
            var components = URLComponents(string: "https://images.weserv.nl/")
            components?.queryItems = [URLQueryItem(name: "url", value: absolute)]
            return components?.url
        }
        
        return originalURL
    }
}

// MARK: - Cached Async Image

/// 自定义异步图片加载组件
/// AsyncImage 不支持自定义 header，许多图片服务器需要 Referer/User-Agent 才能正常返回图片
/// 此组件通过自定义 URLSession 发起请求，解决海报永远加载不出来的问题
struct CachedAsyncImage<Content: View, Placeholder: View>: View {
    let url: URL?
    /// 解码长边上限（像素）：卡片 420 默认，Hero/详情大图须传大值，
    /// 否则 w1280/original 高清图也被降采样成 420px 糊图（真机反馈）。
    var maxPixelSize: CGFloat = 420
    /// URL 切换时保留旧图直到新图就绪（同一片内站点图→TMDB
    /// 高清图不闪空白）；列表卡片默认关，避免复用时串图。
    /// 跨片复用必须靠调用方 .id(片身份) 隔离，否则旧图会冒充
    /// 新片（Hero 借图 bug，用户 2026-12-12 报告）。
    var keepPreviousOnURLChange: Bool = false
    /// 本片预取/低清图候选（站点图、备选图）：高清图未就绪时
    /// 先显示已缓存的本片预取图垫底，无缓存则空着占位，
    /// 绝不借其他片的图。
    var previewURLs: [URL] = []
    @ViewBuilder let content: (Image) -> Content
    @ViewBuilder let placeholder: () -> Placeholder
    
    @State private var loadedImage: PlatformImage?
    
    init(
        url: URL?,
        maxPixelSize: CGFloat = 420,
        keepPreviousOnURLChange: Bool = false,
        previewURLs: [URL] = [],
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.url = url
        self.maxPixelSize = maxPixelSize
        self.keepPreviousOnURLChange = keepPreviousOnURLChange
        self.previewURLs = previewURLs
        self.content = content
        self.placeholder = placeholder
        // 首帧同步命中内存缓存：旧版 loadedImage 恒 nil 起步、
        // 靠 .task 异步回填，缓存命中也要闪一帧占位（进详情/
        // 切 Hero 明显）。同 URL 低档位缓存（卡片 540）也先顶上，
        // 高清图就绪再无闪烁替换；高清未缓存时用本片预取图
        // 垫底，都没有就空着，绝不借其他片的图。
        // 主图已落盘时不拿低清预览垫底：冷启动磁盘高清
        // 直接上屏，避免先模糊再变清（用户闪退重进反馈）。
        _loadedImage = State(initialValue:
            Self.cachedImage(url: url, maxPixelSize: maxPixelSize)
            ?? (url.map { ImageLoader.hasDiskData(url: $0) } == true
                ? nil
                : Self.cachedPreview(previewURLs: previewURLs,
                                     excluding: url)))
    }

    /// 本片预取图缓存命中（任一档位），排除与主图相同的 URL。
    static func cachedPreview(previewURLs: [URL], excluding mainURL: URL?) -> PlatformImage? {
        for preview in previewURLs where preview != mainURL {
            if let hit = cachedImage(url: preview, maxPixelSize: 1600) {
                return hit
            }
        }
        return nil
    }

    static func cachedImage(url: URL?, maxPixelSize: CGFloat) -> PlatformImage? {
        guard let url else { return nil }
        let tiers: [CGFloat] = [1600, 1280, 1200, 800, 540, 420]
        if let exact = ImageCache.shared.get(
            forKey: url.absoluteString + "|" + String(Int(maxPixelSize))) {
            return exact
        }
        for tier in tiers where tier != maxPixelSize {
            if let hit = ImageCache.shared.get(
                forKey: url.absoluteString + "|" + String(Int(tier))) {
                return hit
            }
        }
        return nil
    }
    
    var body: some View {
        Group {
            if let image = loadedImage {
                #if os(macOS)
                content(Image(nsImage: image))
                #else
                content(Image(uiImage: image))
                #endif
            } else {
                placeholder()
            }
        }
        .task(id: (url?.absoluteString ?? "") + "|" + String(Int(maxPixelSize))) {
            await loadImage()
        }
        // 不在 onDisappear 清空 loadedImage：列表滚动复用时会闪回占位图。
        // 内存由 ImageCache(NSCache) 在压力下自动回收，@State 随视图身份释放。
    }
    
    private func loadImage() async {
        guard let url = url else {
            // 无主图时只留本片预取图，没有就空着。
            loadedImage = Self.cachedPreview(previewURLs: previewURLs, excluding: nil)
            return
        }
        if Self.cachedImage(url: url, maxPixelSize: maxPixelSize) == nil {
            if keepPreviousOnURLChange, loadedImage != nil {
                // 同一片内换高清图：旧图（本片站点/预取图）垫底。
            } else if !ImageLoader.hasDiskData(url: url) {
                // 本片预取图垫底，无缓存空着，不借其他片图。
                // 主图已落盘则等磁盘高清，不先上低清预览。
                loadedImage = Self.cachedPreview(previewURLs: previewURLs, excluding: url)
            }
        }
        let cacheKey = url.absoluteString + "|" + String(Int(maxPixelSize))
        if let cached = ImageCache.shared.get(forKey: cacheKey) {
            loadedImage = cached
            return
        }
        // 低清先行：高清未缓存且无垫底图时，并发主动加载本片
        // 低清预览（w780/w500）先上屏，高清到了再替换。旧版
        // 预览只查缓存、从不主动下，冷启动只能等 w1280 全图。
        if loadedImage == nil, !ImageLoader.hasDiskData(url: url),
           let preview = previewURLs.first(where: { $0 != url }) {
            Task { @MainActor in
                if let image = try? await ImageLoader.shared.load(
                    url: preview, maxPixelSize: 800),
                   loadedImage == nil, !Task.isCancelled {
                    loadedImage = image
                }
            }
        }

        do {
            let image = try await ImageLoader.shared.load(url: url, maxPixelSize: maxPixelSize)
            guard !Task.isCancelled else { return }
            ImageCache.shared.set(image, forKey: cacheKey)
            loadedImage = image
        } catch {
            guard !Task.isCancelled else { return }
            if !keepPreviousOnURLChange {
                loadedImage = Self.cachedPreview(previewURLs: previewURLs, excluding: url)
            }
        }
    }
}

// MARK: - Platform Image Type
#if os(macOS)
typealias PlatformImage = NSImage
#else
import UIKit
typealias PlatformImage = UIImage
#endif

// MARK: - Image Loader

/// 使用自定义 URLSession 加载图片，支持自定义请求头
@MainActor
final class ImageLoader {
    static let shared = ImageLoader()

    private static let memoryCacheCapacity = 32 * 1024 * 1024
    private static let diskCacheCapacity = 300 * 1024 * 1024
    static let maximumImagePayloadBytes = 20 * 1024 * 1024
    
    private let session: URLSession
    private let urlCache: URLCache
    /// 同 URL+档位在途请求合并：Hero 三页/取色/卡片/详情常同图
    /// 并发，旧版各下各的抢连接。
    private var inFlight: [String: Task<PlatformImage, Error>] = [:]
    private let thumbnailMaxPixelSize: CGFloat = 420
    
    init(configuration: URLSessionConfiguration = .default) {
        let config = (configuration.copy() as? URLSessionConfiguration) ?? configuration
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.httpMaximumConnectionsPerHost = 6
        let cache = Self.makeURLCache()
        config.urlCache = cache
        config.requestCachePolicy = .useProtocolCachePolicy
        self.urlCache = cache
        self.session = URLSession(configuration: config)
    }

    static func imageCacheDirectory(fileManager: FileManager = .default) throws -> URL {
        try fileManager.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        .appendingPathComponent("TVBox/ImageCache", isDirectory: true)
    }

    private static func makeURLCache(fileManager: FileManager = .default) -> URLCache {
        do {
            let directory = try imageCacheDirectory(fileManager: fileManager)
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: nil
            )
            return URLCache(
                memoryCapacity: memoryCacheCapacity,
                diskCapacity: diskCacheCapacity,
                diskPath: directory.path
            )
        } catch {
            return URLCache(
                memoryCapacity: memoryCacheCapacity,
                diskCapacity: 0,
                diskPath: nil
            )
        }
    }
    
    private static let maxImageRetries = 1
    private static let imageRetryDelay: TimeInterval = 1.0
    
    /// CatVod may return a desktop client's virtual imageProxy URL. Fetch its
    /// original image ourselves instead of depending on that client's listener.
    nonisolated static func makeImageRequest(url: URL) throws -> URLRequest {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            throw ImageLoadError.invalidURL
        }
        var imageURL = url
        var sourceHeaders: [String: String] = [:]
        let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if url.path == "/imageProxy", ["localhost", "127.0.0.1", "::1"].contains(host ?? "") {
            guard url.user == nil, url.password == nil,
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let items = components.queryItems, items.count <= 16,
                  items.filter({ $0.name == "url" }).count == 1,
                  items.filter({ $0.name == "customHeaders" }).count <= 1,
                  let address = items.first(where: { $0.name == "url" })?.value,
                  address.utf8.count <= 8192, let target = URL(string: address),
                  ["http", "https"].contains(target.scheme?.lowercased() ?? ""),
                  target.host != nil else { throw ImageLoadError.invalidURL }
            let targetHost = target.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            guard !(target.path == "/imageProxy" && ["localhost", "127.0.0.1", "::1"].contains(targetHost ?? "")) else {
                throw ImageLoadError.invalidURL
            }
            imageURL = target
            if let rawHeaders = items.first(where: { $0.name == "customHeaders" })?.value {
                guard rawHeaders.utf8.count <= 32_768,
                      let data = rawHeaders.data(using: .utf8),
                      let headers = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
                    throw ImageLoadError.invalidURL
                }
                sourceHeaders = SourceSubtitleParser.safeHeaders(headers)
            }
        }
        let prepared: (url: URL, authorization: String?)
        do {
            prepared = try NetworkManager.prepareURL(from: imageURL.absoluteString)
        } catch {
            throw ImageLoadError.invalidURL
        }
        var request = URLRequest(url: prepared.url)
        // 海报 URL 内容不变：强制走磁盘缓存。旧版 useProtocolCachePolicy
        // 下无缓存头的站点图每次重启都重下，Hero/详情大图最明显。
        request.cachePolicy = .returnCacheDataElseLoad
        request.httpMethod = "GET"
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        if let host = prepared.url.host {
            request.setValue("https://\(host)/", forHTTPHeaderField: "Referer")
        }
        for (name, value) in sourceHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let authorization = prepared.authorization {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    func load(url: URL, maxPixelSize: CGFloat = 420) async throws -> PlatformImage {
        let key = url.absoluteString + "|" + String(Int(maxPixelSize))
        if let cached = ImageCache.shared.get(forKey: key) { return cached }
        if let task = inFlight[key] {
            let image = try await task.value
            try Task.checkCancellation()
            return image
        }
        let task = Task<PlatformImage, Error> { [weak self] in
            guard let self else { throw ImageLoadError.invalidData }
            let image = try await self.loadUncached(url: url, maxPixelSize: maxPixelSize)
            ImageCache.shared.set(image, forKey: key)
            return image
        }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        let image = try await task.value
        try Task.checkCancellation()
        return image
    }

    /// 预取队列：最多 3 路并发，余下按优先级排队（数值大
    /// 先下：Hero 当前页 3 > 邻页 2 > 卡片 1 > 后台 0）；
    /// 可见图 load 不走此队列直接抢连接。旧版预取无上限，
    /// 同 host 连接（6）被邻页预取占满，当前大海报反而等。
    private var prefetchQueue: [(url: URL, maxPixelSize: CGFloat,
                                 priority: Int, seq: Int,
                                 group: String)] = []
    private var activePrefetches = 0
    private var prefetchSeq = 0

    /// 预取到内存+磁盘缓存（Hero 前后页/详情头图/search
    /// 图预热），失败静默。已排队同图只升优先级不重复入队。
    func prefetch(urls: [URL], maxPixelSize: CGFloat, priority: Int = 0,
                  group: String = "") {
        for url in urls {
            let key = url.absoluteString + "|" + String(Int(maxPixelSize))
            guard ImageCache.shared.get(forKey: key) == nil,
                  inFlight[key] == nil else { continue }
            if let index = prefetchQueue.firstIndex(where: {
                $0.url == url && $0.maxPixelSize == maxPixelSize
            }) {
                if priority > prefetchQueue[index].priority {
                    prefetchQueue[index].priority = priority
                }
                if prefetchQueue[index].group.isEmpty {
                    prefetchQueue[index].group = group
                }
                continue
            }
            prefetchSeq += 1
            prefetchQueue.append((url, maxPixelSize, priority, prefetchSeq, group))
        }
        pumpPrefetchQueue()
    }

    /// 取消排队中不在保留集内的预取（窗口外过期项，借鉴
    /// 261124 窗口外下载取消）。只取消未开始的排队项：
    /// 已在飞的可能与可见图 load 合并，取消会误伤上屏图。
    /// keys 为 "url|档位"；只取消同 group 的排队项，不误伤
    /// search 图预热/卡片/详情轮播等其它来源的排队预取。
    func cancelQueuedPrefetches(group: String, keeping keys: Set<String>) {
        prefetchQueue.removeAll {
            $0.group == group
                && !keys.contains($0.url.absoluteString + "|"
                                  + String(Int($0.maxPixelSize)))
        }
    }

    private func pumpPrefetchQueue() {
        while activePrefetches < 3, !prefetchQueue.isEmpty {
            var best = 0
            for index in prefetchQueue.indices.dropFirst() {
                let candidate = prefetchQueue[index]
                let current = prefetchQueue[best]
                if candidate.priority > current.priority
                    || (candidate.priority == current.priority
                        && candidate.seq < current.seq) {
                    best = index
                }
            }
            let item = prefetchQueue.remove(at: best)
            activePrefetches += 1
            Task(priority: .utility) { [weak self] in
                _ = try? await self?.load(url: item.url,
                                          maxPixelSize: item.maxPixelSize)
                await MainActor.run {
                    self?.activePrefetches -= 1
                    self?.pumpPrefetchQueue()
                }
            }
        }
    }

    // MARK: 自有磁盘图片缓存
    //
    // URLCache 落盘受响应头/容量淘汰/进程崩溃未刷盘影响，
    // 高清大海报显示过却没真落盘，闪退重进只能重下、先出
    // 低清预览。改为自有文件缓存：下载解码成功后先写盘
    // 再返回上屏，冷启动直接读文件零网络。目录独立于
    // PrebufferCache，影视缓存清理（退出删/启动清理）绝不
    // 碰它；仅设置里手动清图片缓存才删。

    nonisolated static var diskDataDirectory: URL {
        let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent(
            "TVBox/ImageDataCache", isDirectory: true)
    }

    nonisolated private static func diskDataFile(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return diskDataDirectory.appendingPathComponent(name)
    }

    /// 主图是否已落盘（按与 load 相同的 URL 变换口径）。
    nonisolated static func hasDiskData(url: URL) -> Bool {
        guard let prepared = try? makeImageRequest(url: url).url
        else { return false }
        return FileManager.default.fileExists(
            atPath: diskDataFile(for: prepared).path)
    }

    nonisolated private static func readDiskData(
        for url: URL) async -> Data? {
        let file = diskDataFile(for: url)
        return await Task.detached(priority: .userInitiated) {
            try? Data(contentsOf: file)
        }.value
    }

    nonisolated private static func storeDiskData(
        _ data: Data, for url: URL) async {
        let file = diskDataFile(for: url)
        await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try? fm.createDirectory(
                at: diskDataDirectory,
                withIntermediateDirectories: true)
            // 原子写：崩溃不留半截文件冒充缓存。
            try? data.write(to: file, options: .atomic)
            pruneDiskDataIfNeeded()
        }.value
    }

    /// 超 300MB 按最旧优先淘汰（写盘后顺带检查）。
    nonisolated private static func pruneDiskDataIfNeeded() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: diskDataDirectory,
            includingPropertiesForKeys: [
                .fileSizeKey, .contentModificationDateKey])
        else { return }
        var files: [(url: URL, size: Int, date: Date)] = []
        var total = 0
        for item in items {
            let values = try? item.resourceValues(forKeys: [
                .fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            total += size
            files.append((item, size,
                          values?.contentModificationDate ?? .distantPast))
        }
        guard total > diskCacheCapacity else { return }
        for file in files.sorted(by: { $0.date < $1.date }) {
            if total <= diskCacheCapacity { break }
            try? fm.removeItem(at: file.url)
            total -= file.size
        }
    }

    nonisolated static func diskDataUsage() -> Int {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: diskDataDirectory,
            includingPropertiesForKeys: [.fileSizeKey])
        else { return 0 }
        return items.reduce(0) {
            $0 + ((try? $1.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }

    private func loadUncached(url: URL, maxPixelSize: CGFloat = 420) async throws -> PlatformImage {
        var request = try Self.makeImageRequest(url: url)
        // 磁盘文件缓存命中：本地读+解码，零网络。
        if let preparedURL = request.url,
           let data = await Self.readDiskData(for: preparedURL) {
            if let image = try await Self.decodeImage(
                data: data, maxPixelSize: maxPixelSize) {
                return image
            }
            // 坏文件删掉走网络重下，不钉死。
            try? FileManager.default.removeItem(
                at: Self.diskDataFile(for: preparedURL))
        }
        // 大图（Hero/详情）优先于分区小图抢连接。
        if maxPixelSize >= 800 { request.networkServiceType = .responsiveData }
        var lastError: Error = ImageLoadError.invalidData
        let totalAttempts = Self.maxImageRetries + 1
        
        for attempt in 0..<totalAttempts {
            do {
                try Task.checkCancellation()
                
                let requestDelegate = ProtectedRequestDelegate(
                    originalURL: request.url,
                    maximumResponseBytes: Self.maximumImagePayloadBytes
                )
                let data: Data
                let response: URLResponse
                do {
                    (data, response) = try await session.data(
                        for: request,
                        delegate: requestDelegate
                    )
                } catch {
                    if requestDelegate.didRejectOversizedResponse {
                        throw ImageLoadError.responseTooLarge
                    }
                    throw error
                }
                
                if let httpResponse = response as? HTTPURLResponse,
                   !(200...299).contains(httpResponse.statusCode) {
                    let error = ImageLoadError.httpError(httpResponse.statusCode)
                    if Self.isRetryableImageError(error, statusCode: httpResponse.statusCode),
                       attempt < totalAttempts - 1 {
                        lastError = error
                        try await Task.sleep(nanoseconds: UInt64(Self.imageRetryDelay * 1_000_000_000))
                        continue
                    }
                    throw error
                }

                try Self.validateImagePayload(
                    expectedContentLength: response.expectedContentLength,
                    actualByteCount: data.count
                )
                
                guard let image = try await Self.decodeImage(
                    data: data,
                    maxPixelSize: maxPixelSize
                ) else {
                    throw ImageLoadError.invalidData
                }
                // 先落盘再上屏：显示过的高清图必然已在磁盘，
                // 闪退/杀进程重进直接本地命中，不靠 URLCache
                // 的响应头与异步刷盘。
                if let preparedURL = request.url {
                    await Self.storeDiskData(data, for: preparedURL)
                }
                return image
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if error.isNetworkConnectionError && attempt < totalAttempts - 1 {
                    try? await Task.sleep(nanoseconds: UInt64(Self.imageRetryDelay * 1_000_000_000))
                    continue
                }
                if attempt >= totalAttempts - 1 { throw error }
            }
        }
        
        throw lastError
    }
    
    private static func isRetryableImageError(_ error: Error, statusCode: Int) -> Bool {
        [408, 429, 500, 502, 503, 504].contains(statusCode)
    }
    
    var cacheUsage: (memory: Int, disk: Int) {
        (urlCache.currentMemoryUsage,
         urlCache.currentDiskUsage + Self.diskDataUsage())
    }

    /// 手动清图片缓存（设置/TMDB 设置调用）：URLCache 与
    /// 自有磁盘图片一并清。影视缓存清理不走这里。
    func clearCache() {
        urlCache.removeAllCachedResponses()
        try? FileManager.default.removeItem(at: Self.diskDataDirectory)
    }

    static func validateImagePayload(
        expectedContentLength: Int64,
        actualByteCount: Int
    ) throws {
        if expectedContentLength > Int64(maximumImagePayloadBytes)
            || actualByteCount > maximumImagePayloadBytes {
            throw ImageLoadError.responseTooLarge
        }
    }
    
    private static func decodeImage(
        data: Data,
        maxPixelSize: CGFloat
    ) async throws -> PlatformImage? {
        let decodeTask = Task.detached(priority: maxPixelSize >= 800 ? .userInitiated : .utility) { () -> SendableCGImage? in
            guard !Task.isCancelled,
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                return nil
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, Int(maxPixelSize.rounded(.up))),
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard !Task.isCancelled,
                  let image = CGImageSourceCreateThumbnailAtIndex(
                    source,
                    0,
                    options as CFDictionary
                  ) else {
                return nil
            }
            return SendableCGImage(value: image)
        }
        let decoded = await withTaskCancellationHandler {
            await decodeTask.value
        } onCancel: {
            decodeTask.cancel()
        }
        try Task.checkCancellation()

        if let cgImage = decoded?.value {
            #if os(macOS)
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            #else
            return UIImage(cgImage: cgImage)
            #endif
        }

        return PlatformImage(data: data)
    }
}

private struct SendableCGImage: @unchecked Sendable {
    let value: CGImage
}

enum ImageLoadError: Error {
    case invalidURL
    case httpError(Int)
    case invalidData
    case responseTooLarge
}

// MARK: - Image Memory Cache

/// 简单的内存缓存，避免重复下载。NSCache 本身线程安全，
/// 不隔离主 actor：CachedAsyncImage 首帧同步查缓存要用。
final class ImageCache: @unchecked Sendable {
    static let shared = ImageCache()
    
    private let cache = NSCache<NSString, PlatformImage>()
    
    private init() {
        cache.countLimit = 200
        cache.totalCostLimit = 48 * 1024 * 1024
    }
    
    func get(forKey key: String) -> PlatformImage? {
        cache.object(forKey: key as NSString)
    }

    func set(_ image: PlatformImage, forKey key: String) {
        cache.setObject(image, forKey: key as NSString, cost: image.memoryCost)
    }
    
    func clear() {
        cache.removeAllObjects()
    }
}

#if os(macOS)
extension NSImage {
    var memoryCost: Int {
        guard let cgImage = cgImage(forProposedRect: nil, context: nil, hints: nil) else { return 1 }
        return cgImage.bytesPerRow * cgImage.height
    }
}
#else
extension UIImage {
    var memoryCost: Int {
        if let cgImage {
            return cgImage.bytesPerRow * cgImage.height
        }
        let pixelWidth = size.width * scale
        let pixelHeight = size.height * scale
        return max(1, Int(pixelWidth * pixelHeight * 4))
    }
}
#endif

// MARK: - Selection Modal

/// 通用选择对话框 - 重新设计的玻璃拟态样式
struct SelectionModal<Item: Identifiable & Equatable>: View {
    let title: String
    let icon: String // SF Symbol 名称
    let items: [Item]
    let selectedItem: Item?
    let itemTitle: (Item) -> String
    let onSelect: (Item) -> Void
    let onCancel: () -> Void
    
    // 动画状态
    @State private var animateIn = false
    @State private var hoverItemId: Item.ID? = nil
    
    var body: some View {
        ZStack {
            // 背景遮罩
            Color.black.opacity(0.4)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        animateIn = false
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        onCancel()
                    }
                }
                .ignoresSafeArea()
            
            VStack(spacing: 0) {
                // 顶部图标 & 标题
                VStack(spacing: 16) {
                    ZStack {
                        // 动态光晕背景
                        Circle()
                            .fill(LinearGradient(colors: [AppTheme.primary, AppTheme.lightenedPrimary(0.28)], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 56, height: 56)
                            .blur(radius: 20)
                            .opacity(0.4)
                        
                        // 主图标
                        Image(systemName: icon)
                            .font(.system(size: 26, weight: .bold))
                            .foregroundColor(.primary)
                            .frame(width: 64, height: 64)
                            .background(
                                RoundedRectangle(cornerRadius: 18)
                                    .fill(Color.primary.opacity(0.12))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 18)
                                            .stroke(Color.primary.opacity(0.2), lineWidth: 0.5)
                                    )
                            )
                            .shadow(color: Color.black.opacity(0.25), radius: 8, x: 0, y: 4)
                    }
                    .padding(.top, 28)
                    
                    Text(title)
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(.primary)
                }
                .padding(.bottom, 24)
                
                // 选项列表
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 8) {
                        ForEach(items) { item in
                            Button {
                                withAnimation(.easeInOut(duration: 0.1)) {
                                    onSelect(item)
                                }
                            } label: {
                                HStack(spacing: 16) {
                                    Text(itemTitle(item))
                                        .font(.system(size: 15, weight: item == selectedItem ? .semibold : .medium))
                                        .foregroundColor(item == selectedItem ? .primary : .secondary)
                                    
                                    Spacer()
                                    
                                    if item == selectedItem {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundColor(AppTheme.primary)
                                            .font(.system(size: 18))
                                            .shadow(color: AppTheme.primary.opacity(0.4), radius: 4)
                                    } else {
                                        Circle()
                                            .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1.5)
                                            .frame(width: 18, height: 18)
                                    }
                                }
                                .padding(.horizontal, 18)
                                .padding(.vertical, 14)
                                .background(
                                    RoundedRectangle(cornerRadius: 14)
                                        .fill(selectionBackground(item: item))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14)
                                        .stroke(selectionStroke(item: item), lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .onHover { isHovering in
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    hoverItemId = isHovering ? item.id : nil
                                }
                            }
                            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: hoverItemId)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
                }
                .frame(maxHeight: 320)
                
                Divider()
                    .background(Color.primary.opacity(0.1))
                    .padding(.horizontal, 24)
                
                // 取消按钮
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        animateIn = false
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        onCancel()
                    }
                } label: {
                    Text("取消")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
            }
            .frame(width: 300)
            .glassCard(cornerRadius: 28)
            .scaleEffect(animateIn ? 1 : 0.9)
            .opacity(animateIn ? 1 : 0)
            .shadow(color: Color.black.opacity(0.5), radius: 40, x: 0, y: 20)
        }
        .onAppear {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.75)) {
                animateIn = true
            }
        }
    }
    
    private func selectionBackground(item: Item) -> Color {
        if item == selectedItem {
            return AppTheme.primary.opacity(0.2)
        } else if item.id == hoverItemId {
            return Color.primary.opacity(0.1)
        } else {
            return Color.primary.opacity(0.04)
        }
    }
    
    private func selectionStroke(item: Item) -> Color {
        if item == selectedItem {
            return AppTheme.primary.opacity(0.6)
        } else if item.id == hoverItemId {
            return Color.primary.opacity(0.2)
        } else {
            return Color.clear
        }
    }
}

// 模拟扩展
extension Int: @retroactive Identifiable {
    public var id: Int { self }
}
