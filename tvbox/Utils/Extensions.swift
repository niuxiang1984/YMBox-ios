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
    static let PLAY_TYPE = "play_type"
    static let PLAY_TYPE_VOD = "play_type_vod"
    static let PLAY_TYPE_LIVE = "play_type_live"
    /// KSPlayer 单内核一次性迁移标记（旧存值自动切 KSPlayer）。
    static let PLAY_KS_DEFAULT_MIGRATED = "play_ks_default_migrated"
    /// 直播默认系统内核一次性迁移标记：旧迁移把直播内核
    /// 写死 AetherEngine 且与用户选择无法区分，AE 直播
    /// load 后异常退出未解（2026-12-16），统一切系统
    /// 内核并落盘，之后直播设置里可手动切回 AE。
    static let PLAY_LIVE_SYSTEM_MIGRATED = "play_live_system_migrated"
    static let LIVE_API_URL = "live_api_url"
    /// 直播跟随点播源开关（默认开，对齐 Android 跟随点播源卡）：
    /// 开=直播用点播配置里的直播地址，关=用单独直播订阅。
    /// 旧数据无此键时按直播地址是否为空迁移（空=跟随）。
    static let LIVE_FOLLOW_VOD = "live_follow_vod"
    static let PLAY_SCALE = "play_scale"
    /// 画面比例（0 原始/1 16:9/2 4:3/3 21:9，与画面适配方式
    /// PLAY_SCALE 两组并存可组合；直播 LIVE_SCALE 独立不动）。
    static let PLAY_ASPECT_RATIO = "play_aspect_ratio"
    static let PLAY_SPEED = "play_speed"
    static let PLAY_VOLUME = "play_volume"
    static let PLAY_TIME_STEP = "play_time_step"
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
    /// 音乐模式循环档（对齐 Android MusicSettings music_play_mode）：
    /// ORDER 顺序播放（默认）/ LIST 列表循环 / SINGLE 单曲循环。
    static let MUSIC_PLAY_MODE = "music_play_mode"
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
    /// 拖动时预览画面（默认开；服务器雪碧图优先，
    /// 无数据/失败回落本地抽帧，单开关管两条链）。
    static let SEEK_PREVIEW_THUMBNAIL = "seek_preview_thumbnail"
    /// 自动片头片尾标记（默认开；手动标记优先）。
    static let THEOTHERDB_MARKERS = "theotherdb_markers"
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
    /// 全局 EPG 兜底地址（XMLTV .xml/.xml.gz 或含 {name}/{date} 模板）：
    /// 直播源自带 EPG（lives[].epg / m3u 头 tvg-url）优先，无结果时才用它。空为不兜底。
    static let LIVE_EPG_GLOBAL_URL = "live_epg_global_url"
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
    /// 主字幕偏移（秒，+ 提前显示，±10 步进 0.5）。
    static let SUBTITLE_MAIN_DELAY = "player_subtitle_main_delay"
    /// assrt 在线字幕 token（用户自填，空则只查迅雷）。
    static let ASSRT_TOKEN = "player_assrt_token"
    /// 直播显示时间（默认关，对齐 Android 偏好设置）。
    static let LIVE_SHOW_TIME = "live_show_time"
    /// 直播显示网速（默认关；系统内核 accessLog / AE 遥测）。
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

    // 按剧存档共用键口径（片头片尾/倍速/字幕/画面适配）：
    // 归一化剧名作键，旧版原始剧名键读取时按归一化等值
    // 迁移命中，写入时清掉同剧旧键只留归一化键。同一部
    // 剧列表/详情/不同站点剧名口径不一（臻彩后缀/季号/
    // 标点空格），原始键换口径即查不到、回落默认
    // （用户 2026-12-17 画面适配先暴露，三处同法修）。
    private static func perShowValue(
        _ dictKey: String, show: String) -> Any? {
        let key = aspectShowKey(show)
        guard !key.isEmpty,
              let dict = UserDefaults.standard.dictionary(forKey: dictKey)
        else { return nil }
        if let value = dict[key] { return value }
        let raw = show.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value = dict[raw] { return value }
        for legacy in dict.keys.sorted()
        where legacy != key && aspectShowKey(legacy) == key {
            return dict[legacy]
        }
        return nil
    }
    private static func setPerShowValue(
        _ dictKey: String, show: String, value: Any) {
        let key = aspectShowKey(show)
        guard !key.isEmpty else { return }
        var dict = UserDefaults.standard.dictionary(forKey: dictKey) ?? [:]
        for legacy in Array(dict.keys)
        where legacy != key && aspectShowKey(legacy) == key {
            dict.removeValue(forKey: legacy)
        }
        dict[key] = value
        UserDefaults.standard.set(dict, forKey: dictKey)
    }

    // 片头片尾按剧保存（倍速全局 PLAY_SPEED）：剧名→[片头,片尾]，
    // 未设过的剧用全局默认（设置页滑杆），换资源/换集保留。
    private static let skipMarksKey = "play_skip_marks_by_show"
    static func skipMarks(show: String) -> (intro: Int, outro: Int) {
        if let pair = aspectPair(perShowValue(skipMarksKey, show: show)) {
            return (min(max(pair.scale, 0), 300),
                    min(max(pair.ratio, 0), 300))
        }
        return (0, 0)
    }
    /// 多候选剧名片头片尾取最大（资源名/清洗名/TMDB 名）：
    /// 预载触发、片尾自动切集、备机起播点统一口径，
    /// 标记存任一候选名都生效，不因键不一致到片尾不切。
    static func skipMarks(anyOf shows: [String])
        -> (intro: Int, outro: Int) {
        let marks = shows.filter { !$0.isEmpty }
            .map { skipMarks(show: $0) }
        return (marks.map { $0.intro }.max() ?? 0,
                marks.map { $0.outro }.max() ?? 0)
    }
    // 倍速：设置页 PLAY_SPEED 为全局默认，播放页按剧覆盖。
    private static let rateByShowKey = "play_rate_by_show"
    static func playbackRate(show: String) -> Double {
        if let value = perShowValue(rateByShowKey, show: show) as? Double,
           value > 0 {
            return value
        }
        let global = UserDefaults.standard.double(forKey: HawkConfig.PLAY_SPEED)
        return global > 0 ? global : 1
    }
    static func setPlaybackRate(show: String, rate: Double) {
        guard rate > 0 else { return }
        setPerShowValue(rateByShowKey, show: show, value: rate)
    }
    // 画面适配+比例按剧保存：归一化剧名→[填充档, 比例档]；
    // 未设过的剧用旧全局值作首次默认（设置页仍改全局默认），
    // 播放页设置只写本剧。
    // 键必须归一化：同一部剧在列表/详情/不同站点下剧名口径
    // 不一（「新聊斋（臻彩）」/「新聊斋」/带季号/标点空格），
    // 旧版以原始剧名为键，换口径即查不到存档、回落默认
    // （用户 2026-12-17：设好后再进/换线/换站点变默认）。
    // 归一化复用 TMDB 清洗（剥画质标签/季号/标点），旧原始
    // 键存档在读取时按归一化等值迁移命中，写入时清掉同剧
    // 旧键只留归一化键。
    private static let aspectByShowKey = "play_aspect_by_show"
    static func aspectShowKey(_ show: String) -> String {
        TmdbService.normalize(show)
    }
    private static func aspectPair(_ value: Any?) -> (scale: Int, ratio: Int)? {
        if let pair = value as? [Int], pair.count == 2 {
            return (pair[0], pair[1])
        }
        if let pair = value as? [NSNumber], pair.count == 2 {
            return (pair[0].intValue, pair[1].intValue)
        }
        return nil
    }
    /// 本剧存档（无存档 nil，与全局默认区分：播放页靠它判断
    /// 剧名口径变化时是迁移保留还是回落默认）。
    /// anyOf 为同剧别名候选（站点剧名/TMDB 校正名），任一命中
    /// 即算本剧存档，换站点别名不同但 TMDB 名相同也能命中。
    static func savedPlayAspect(anyOf shows: [String]) -> (scale: Int, ratio: Int)? {
        guard let dict = UserDefaults.standard.dictionary(forKey: aspectByShowKey)
        else { return nil }
        for show in shows {
            let key = aspectShowKey(show)
            guard !key.isEmpty else { continue }
            if let pair = aspectPair(dict[key]) { return pair }
            // 旧版原始剧名键：归一化等值即同一部剧。
            // 精确原始名优先，其余按 key 排序取确定结果。
            let raw = show.trimmingCharacters(in: .whitespacesAndNewlines)
            if let pair = aspectPair(dict[raw]) { return pair }
            for legacy in dict.keys.sorted()
            where legacy != key && aspectShowKey(legacy) == key {
                if let pair = aspectPair(dict[legacy]) { return pair }
            }
        }
        return nil
    }
    static func savedPlayAspect(show: String) -> (scale: Int, ratio: Int)? {
        savedPlayAspect(anyOf: [show])
    }
    static func playAspect(show: String) -> (scale: Int, ratio: Int) {
        if let saved = savedPlayAspect(show: show) { return saved }
        return (UserDefaults.standard.integer(forKey: HawkConfig.PLAY_SCALE),
                UserDefaults.standard.integer(forKey: HawkConfig.PLAY_ASPECT_RATIO))
    }
    /// 写入本剧存档：别名候选全部落归一化键（换站后任一
    /// 口径都能命中），并清掉同剧旧原始键防两份存档打架。
    static func setPlayAspect(shows: [String], scale: Int, ratio: Int) {
        let keys = Set(shows.map(aspectShowKey).filter { !$0.isEmpty })
        guard !keys.isEmpty else { return }
        var dict = UserDefaults.standard.dictionary(forKey: aspectByShowKey) ?? [:]
        for legacy in Array(dict.keys)
        where !keys.contains(legacy) && keys.contains(aspectShowKey(legacy)) {
            dict.removeValue(forKey: legacy)
        }
        for key in keys { dict[key] = [scale, ratio] }
        UserDefaults.standard.set(dict, forKey: aspectByShowKey)
    }
    static func setPlayAspect(show: String, scale: Int, ratio: Int) {
        setPlayAspect(shows: [show], scale: scale, ratio: ratio)
    }
    // 字幕开关按剧保存（归一化剧名键，与片头片尾同口径）：
    // 未选过返回 nil=默认关闭，不自动开内嵌/在线字幕；
    // 用户手动开/关后落盘，切集沿用本剧选择。
    private static let subtitleByShowKey = "play_subtitle_by_show"
    static func subtitleEnabled(show: String) -> Bool? {
        perShowValue(subtitleByShowKey, show: show) as? Bool
    }
    static func subtitleEnabled(anyOf shows: [String]) -> Bool? {
        for show in shows {
            if let value = subtitleEnabled(show: show) { return value }
        }
        return nil
    }
    static func setSubtitleEnabled(show: String, enabled: Bool) {
        setPerShowValue(subtitleByShowKey, show: show, value: enabled)
    }
    static func setSkipMarks(show: String, intro: Int, outro: Int) {
        setPerShowValue(
            skipMarksKey, show: show,
            value: [min(max(intro, 0), 300), min(max(outro, 0), 300)])
    }

    /// 自动连播（默认开，与接通前恒开行为一致）。
    static var autoPlayNext: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: HawkConfig.PLAY_AUTO_NEXT) == nil
            ? true
            : defaults.bool(forKey: HawkConfig.PLAY_AUTO_NEXT)
    }


    /// 音乐播放页自动打开（默认开）。
    static var musicAutoOpenPage: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: HawkConfig.MUSIC_AUTO_OPEN_PAGE) == nil
            ? true
            : defaults.bool(forKey: HawkConfig.MUSIC_AUTO_OPEN_PAGE)
    }

    /// 音乐模式循环档（默认顺序播放，跨页面/重启保留，
    /// 对齐 Android MusicSettings.playMode）。
    static var musicPlayMode: MusicPlayMode {
        get {
            MusicPlayMode(
                rawValue: UserDefaults.standard.string(
                    forKey: HawkConfig.MUSIC_PLAY_MODE) ?? "") ?? .order
        }
        set {
            UserDefaults.standard.set(
                newValue.rawValue, forKey: HawkConfig.MUSIC_PLAY_MODE)
        }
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

    /// 拖动时预览画面（默认开；服务器优先本地兜底）。
    static var seekPreviewThumbnail: Bool {
        boolDefaultTrue(HawkConfig.SEEK_PREVIEW_THUMBNAIL)
    }

    /// 自动片头片尾标记（默认开，手动优先）。
    static var theOtherDBMarkers: Bool {
        boolDefaultTrue(HawkConfig.THEOTHERDB_MARKERS)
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
        // 本地导入标识展示文件名即可，摘要不进界面/诊断；
        // containsSensitiveData 据此把本地标识挡在历史外。
        if let reference = LocalBundleStore.parse(trimmed) {
            return "本地文件：\(reference.fileName)"
        }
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
    static let cardRadius: CGFloat = 16
    static let glassRadius: CGFloat = 20

    // MARK: 首页布局规格（对齐 Android 实测值，供首页批次引用）

    /// 横向货架卡片宽度（手机基准；iPad 144 见 HomeGrid）。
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
        _loadedImage = State(initialValue:
            Self.cachedImage(url: url, maxPixelSize: maxPixelSize)
            ?? Self.cachedPreview(previewURLs: previewURLs, excluding: url))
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
        // 档位按升序找最小够用档：旧版从 1600 往下找，
        // 卡片 420 也会顶上 Hero 1600 大图常驻内存。
        let tiers: [CGFloat] = [192, 240, 288, 320, 370, 420, 540,
                                600, 640, 780, 800, 1200, 1280, 1600, 1920, 2048]
        if let exact = ImageCache.shared.get(
            forKey: url.absoluteString + "|" + String(Int(maxPixelSize))) {
            return exact
        }
        for tier in tiers where tier > maxPixelSize {
            if let hit = ImageCache.shared.get(
                forKey: url.absoluteString + "|" + String(Int(tier))) {
                return hit
            }
        }
        for tier in tiers.reversed() where tier < maxPixelSize {
            if let hit = ImageCache.shared.get(
                forKey: url.absoluteString + "|" + String(Int(tier))) {
                return hit
            }
        }
        return nil
    }
    
    /// 精确或更高解码档位缓存（低档不算够用，大图面必须升档）。
    static func sufficientCachedImage(url: URL?,
                                      maxPixelSize: CGFloat) -> PlatformImage? {
        guard let url else { return nil }
        let tiers: [CGFloat] = [192, 240, 288, 320, 370, 420, 540,
                                600, 640, 780, 800, 1200, 1280, 1600,
                                1920, 2048]
        for tier in tiers where tier >= maxPixelSize {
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
        .onDisappear {
            // 离屏回收解码位图：@State 持有会绕过 NSCache
            // 成本上限，keep-alive 页/长列表离屏图全常驻。
            // 回屏 onAppear 同步查缓存恢复，不闪占位。
            loadedImage = nil
        }
        .onAppear {
            if loadedImage == nil {
                loadedImage = Self.cachedImage(
                    url: url, maxPixelSize: maxPixelSize)
                    ?? Self.cachedPreview(
                        previewURLs: previewURLs, excluding: url)
            }
        }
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
            } else {
                // 本片预取图垫底，无缓存空着，不借其他片图。
                loadedImage = Self.cachedPreview(previewURLs: previewURLs, excluding: url)
            }
        }
        let cacheKey = url.absoluteString + "|" + String(Int(maxPixelSize))
        if let cached = ImageCache.shared.get(forKey: cacheKey) {
            loadedImage = cached
            return
        }
        // 主图已有精确/更高档位缓存且已上屏才收工。旧版任一
        // 档位（含取色/卡片先落的 420 低档）命中就返回，
        // 低档种子顶上大海报后永不升档，就是有缓存还模糊
        // 且时好时坏（谁先落缓存谁定档）。低档只垫底，
        // 继续走精确档：文件缓存命中时只是本地重解码。
        if loadedImage != nil,
           Self.sufficientCachedImage(url: url,
                                      maxPixelSize: maxPixelSize) != nil {
            return
        }
        // 低清先行：高清未缓存且无垫底图时，并发主动加载本片
        // 低清预览（w780/w500）先上屏，高清到了再替换。旧版
        // 预览只查缓存、从不主动下，冷启动只能等 w1280 全图。
        if loadedImage == nil,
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

    private static let memoryCacheCapacity = 8 * 1024 * 1024
    /// 旧版 URLCache 磁盘容量（仅兼容读取/迁移与清理，不再写入）：
    /// 无缓存头的站点图可能从未真落盘，且 Caches 目录会被系统
    /// 回收，覆盖安装后表现为图片全重下。现行图片本体改自有
    /// 文件缓存落 Application Support，不依赖响应头、不设上限，
    /// 用户在设置里手动清。
    private static let diskCacheCapacity = 100 * 1024 * 1024 * 1024
    nonisolated static let maximumImagePayloadBytes = 20 * 1024 * 1024

    private let session: URLSession
    /// 旧 URLCache：只做兼容读取迁移与手动清理，不再挂到 session。
    private let urlCache: URLCache
    /// 自有文件缓存代次：手动清后在途下载不得把旧图写回。
    private var fileCacheGeneration = 0
    /// 图片缓存诊断计数（导出诊断 [图片缓存] 段）：覆盖安装后
    /// 文件命中应 >0、网络拉取应接近 0，否则看写失败数定性。
    private(set) var fileCacheHits = 0
    private(set) var legacyCacheHits = 0
    private(set) var networkFetches = 0
    private(set) var fileCacheWrites = 0
    private(set) var fileCacheWriteFailures = 0
    /// 自有文件缓存目录（测试可注入临时目录隔离）。
    private let fileDirectory: URL?
    /// 同 URL+档位在途请求合并：Hero 三页/取色/卡片/详情常同图
    /// 并发，旧版各下各的抢连接。
    private var inFlight: [String: Task<PlatformImage, Error>] = [:]
    private let thumbnailMaxPixelSize: CGFloat = 420
    
    init(configuration: URLSessionConfiguration = .default,
         imageFileDirectory: URL? = nil) {
        self.fileDirectory = imageFileDirectory
        let config = (configuration.copy() as? URLSessionConfiguration) ?? configuration
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.httpMaximumConnectionsPerHost = 6
        let cache = Self.makeURLCache()
        // 不挂 URLCache：图片落盘走自有文件缓存，响应头无缓存
        // 提示也照样存；旧缓存命中时迁移进文件缓存。
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.urlCache = cache
        self.session = URLSession(configuration: config)
        Self.prepareImageFileDirectory(imageFileDirectory)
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
    
    // MARK: 自有图片文件缓存（Application Support）

    /// Application Support/TVBox/ImageFiles：非系统可清理区，
    /// 覆盖安装与系统存储回收都不丢；排除 iCloud 备份防膨胀。
    nonisolated static func imageFileDirectory(fileManager: FileManager = .default) throws -> URL {
        try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        .appendingPathComponent("TVBox/ImageFiles", isDirectory: true)
    }

    nonisolated private static func prepareImageFileDirectory(_ override: URL? = nil) {
        guard let directory = override ?? (try? imageFileDirectory()) else { return }
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: nil)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = directory
        try? mutable.setResourceValues(values)
    }

    /// 文件名 = 请求 URL + 影响内容的请求头（Authorization 与
    /// 站点自定义头）的 SHA-256，不落明文地址/凭据。
    nonisolated static func imageFileName(for request: URLRequest) -> String {
        var material = request.url?.absoluteString ?? ""
        let headers = request.allHTTPHeaderFields ?? [:]
        for name in headers.keys.sorted(by: {
            $0.lowercased() < $1.lowercased()
        }) where !["user-agent", "referer"].contains(name.lowercased()) {
            material += "\n" + name.lowercased() + ":"
                + (headers[name] ?? "")
        }
        let digest = SHA256.hash(data: Data(material.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".img"
    }

    private func readImageFile(named name: String) async -> Data? {
        let override = fileDirectory
        return await Task.detached(priority: .utility) { () -> Data? in
            guard let directory = override ?? (try? Self.imageFileDirectory())
            else { return nil }
            let file = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: file),
                  !data.isEmpty,
                  data.count <= Self.maximumImagePayloadBytes else { return nil }
            return data
        }.value
    }

    @discardableResult
    private func writeImageFile(named name: String, data: Data) async -> Bool {
        let override = fileDirectory
        let ok = await Task.detached(priority: .utility) { () -> Bool in
            guard let directory = override ?? (try? Self.imageFileDirectory())
            else { return false }
            do {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true,
                    attributes: nil)
                // 原子写：写一半被杀不留半截图毒缓存。
                let file = directory.appendingPathComponent(name)
                try data.write(to: file, options: [.atomic])
                // 写后校验：静默失败（目录/权限）必须计数，
                // 否则覆盖安装丢图无从定性。
                let size = (try? file.resourceValues(
                    forKeys: [.fileSizeKey]).fileSize) ?? 0
                return size == data.count
            } catch {
                return false
            }
        }.value
        if ok { fileCacheWrites += 1 } else { fileCacheWriteFailures += 1 }
        return ok
    }

    private func deleteImageFile(named name: String) {
        let override = fileDirectory
        Task.detached(priority: .utility) {
            guard let directory = override ?? (try? Self.imageFileDirectory())
            else { return }
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(name))
        }
    }

    private static let maxImageRetries = 1
    private static let imageRetryDelay: TimeInterval = 1.0
    
    /// CatVod may return a desktop client's virtual imageProxy URL. Fetch its
    /// original image ourselves instead of depending on that client's listener.
    static func makeImageRequest(url: URL) throws -> URLRequest {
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
        // 落盘走自有文件缓存，网络请求不读不写 URLCache；
        // 旧 URLCache 仅在 loadUncached 里兼容读取迁移。
        request.cachePolicy = .reloadIgnoringLocalCacheData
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

    /// 预取队列：最多 3 路并发，余下排队；可见图 load 不走
    /// 此队列直接抢连接。旧版预取无上限，同 host 连接（6）
    /// 被邻页预取占满，当前大海报反而等。
    private var prefetchQueue: [(url: URL, maxPixelSize: CGFloat,
                                 priority: Int, group: String?)] = []
    private var activePrefetches = 0

    /// 预取到内存+磁盘缓存（Hero 前后页/详情头图），失败静默。
    /// priority 高者先出队（TmdbPriority 原始值：Hero/邻页 >
    /// 卡片 > 后台）；group 供窗口滑动时取消已滑走页的排队项。
    func prefetch(urls: [URL], maxPixelSize: CGFloat,
                  priority: Int = 0, group: String? = nil) {
        for url in urls {
            let key = url.absoluteString + "|" + String(Int(maxPixelSize))
            guard ImageCache.shared.get(forKey: key) == nil,
                  inFlight[key] == nil else { continue }
            if let index = prefetchQueue.firstIndex(where: {
                $0.url == url && $0.maxPixelSize == maxPixelSize
            }) {
                // 已排队：只升优先级/补组，不重复入队。
                if priority > prefetchQueue[index].priority {
                    prefetchQueue[index].priority = priority
                }
                if prefetchQueue[index].group == nil {
                    prefetchQueue[index].group = group
                }
                continue
            }
            prefetchQueue.append((url, maxPixelSize, priority, group))
        }
        pumpPrefetchQueue()
    }

    /// 取消某组排队中（未开跑）且不在 keeping 内的预取，
    /// 已在飞的不动。keeping 键口径 url|档位。
    func cancelQueuedPrefetches(group: String, keeping: Set<String>) {
        prefetchQueue.removeAll { item in
            guard item.group == group else { return false }
            let key = item.url.absoluteString + "|"
                + String(Int(item.maxPixelSize))
            return !keeping.contains(key)
        }
    }

    private func pumpPrefetchQueue() {
        while activePrefetches < 3, !prefetchQueue.isEmpty {
            // 高优先级先出队，同优先级保持入队顺序。
            var best = 0
            for index in prefetchQueue.indices
            where prefetchQueue[index].priority
                    > prefetchQueue[best].priority {
                best = index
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

    private func loadUncached(url: URL, maxPixelSize: CGFloat = 420) async throws -> PlatformImage {
        var request = try Self.makeImageRequest(url: url)
        // 大图（Hero/详情）优先于分区小图抢连接。
        if maxPixelSize >= 800 { request.networkServiceType = .responsiveData }
        let generation = fileCacheGeneration
        let fileName = Self.imageFileName(for: request)
        // 1) 自有文件缓存命中：本地读 + 解码，零网络。
        if let data = await readImageFile(named: fileName) {
            if let image = try await Self.decodeImage(
                data: data, maxPixelSize: maxPixelSize,
                svgCacheKey: fileName) {
                fileCacheHits += 1
                return image
            }
            // 文件在但解不出（半截/毒缓存）：删掉走网络重下。
            deleteImageFile(named: fileName)
        }
        // 2) 旧 URLCache 兼容读取：命中则迁移进文件缓存，
        //    之后不再依赖响应头与 Caches 目录。
        // 旧缓存查询必须换回可读缓存的策略：请求本身带
        // reloadIgnoringLocalCacheData 时 cachedResponse 直接
        // 返回 nil，迁移永远不命中（597534e 覆盖安装旧图
        // 全重下的主因）。
        var legacyRequest = request
        legacyRequest.cachePolicy = .returnCacheDataElseLoad
        if let cached = urlCache.cachedResponse(for: legacyRequest),
           (cached.response as? HTTPURLResponse).map({
               (200...299).contains($0.statusCode)
           }) ?? true,
           cached.data.count <= Self.maximumImagePayloadBytes,
           let image = try await Self.decodeImage(
               data: cached.data, maxPixelSize: maxPixelSize,
               svgCacheKey: fileName) {
            legacyCacheHits += 1
            if generation == fileCacheGeneration {
                await writeImageFile(named: fileName, data: cached.data)
            }
            return image
        }
        var lastError: Error = ImageLoadError.invalidData
        let totalAttempts = Self.maxImageRetries + 1
        
        for attempt in 0..<totalAttempts {
            do {
                try Task.checkCancellation()
                
                let requestDelegate = ProtectedRequestDelegate(
                    originalURL: request.url,
                    maximumResponseBytes: Self.maximumImagePayloadBytes
                )
                networkFetches += 1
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
                    maxPixelSize: maxPixelSize,
                    svgCacheKey: fileName
                ) else {
                    throw ImageLoadError.invalidData
                }

                // 解码成功才落盘：错误页/HTML 不进缓存；
                // 不看响应缓存头，无头站点图也存得住。
                if generation == fileCacheGeneration {
                    await writeImageFile(named: fileName, data: data)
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
        var disk = urlCache.currentDiskUsage
        if let directory = fileDirectory ?? (try? Self.imageFileDirectory()),
           let enumerator = FileManager.default.enumerator(
               at: directory,
               includingPropertiesForKeys: [.fileSizeKey],
               options: [.skipsHiddenFiles]) {
            for case let file as URL in enumerator {
                disk += (try? file.resourceValues(
                    forKeys: [.fileSizeKey]).fileSize) ?? 0
            }
        }
        return (urlCache.currentMemoryUsage, disk)
    }

    /// 诊断一行：文件数/占用/命中/拉取/写失败。
    var diagnosticLine: String {
        var files = 0
        var bytes = 0
        if let directory = fileDirectory ?? (try? Self.imageFileDirectory()),
           let enumerator = FileManager.default.enumerator(
               at: directory, includingPropertiesForKeys: [.fileSizeKey],
               options: [.skipsHiddenFiles]) {
            for case let file as URL in enumerator
            where file.pathExtension == "img" {
                files += 1
                bytes += (try? file.resourceValues(
                    forKeys: [.fileSizeKey]).fileSize) ?? 0
            }
        }
        return "文件\(files)张 \(bytes / 1024 / 1024)MB"
            + " 文件命中\(fileCacheHits) 旧缓存迁移\(legacyCacheHits)"
            + " 网络拉取\(networkFetches) 落盘\(fileCacheWrites)"
            + " 写失败\(fileCacheWriteFailures)"
    }

    /// 手动清：自有文件缓存整目录改名隔离后后台删（O(1)，
    /// 清完立即读不到旧图），旧 URLCache 一并清；在途下载
    /// 代次失效不得写回。
    func clearCache() {
        fileCacheGeneration += 1
        urlCache.removeAllCachedResponses()
        guard let directory = fileDirectory ?? (try? Self.imageFileDirectory())
        else { return }
        let trash = directory.deletingLastPathComponent()
            .appendingPathComponent(
                "ImageFiles-trash-\(UUID().uuidString)", isDirectory: true)
        if (try? FileManager.default.moveItem(at: directory, to: trash)) != nil {
            Self.prepareImageFileDirectory(fileDirectory)
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: trash)
            }
        } else {
            let override = fileDirectory
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: directory)
                Self.prepareImageFileDirectory(override)
            }
        }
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
        maxPixelSize: CGFloat,
        svgCacheKey: String
    ) async throws -> PlatformImage? {
        // SVG 数据（TMDB logo 多为 SVG）原生解码不支持：
        // 图片加载层统一接 BadgeSVGRenderer 渲染成位图，
        // 详情/Hero/播放器所有 CachedAsyncImage 渲染点
        // 自动可显，不逐点改。原始 SVG 数据照常落文件
        // 缓存，渲染图另有渲染器磁盘缓存。
        if BadgeSVGRenderer.looksLikeSVG(data) {
            let image = await BadgeSVGRenderer.shared.image(
                forSVGData: data,
                cacheKey: "svgimg:\(svgCacheKey)|\(Int(maxPixelSize))",
                maxLongEdge: maxPixelSize)
            try Task.checkCancellation()
            return image
        }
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

        // 缩略图解码失败不再回退全尺寸解码：原图可达数千
        // 像素，一张就几十 MB 运存。失败走占位/重试。
        return nil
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
        cache.countLimit = 120
        cache.totalCostLimit = 32 * 1024 * 1024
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
