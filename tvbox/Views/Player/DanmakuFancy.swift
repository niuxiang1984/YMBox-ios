import SwiftUI
import QuartzCore
import CoreText
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 花式/图标/动画弹幕，对齐 YMBox Android FancyDanmaku.kt 规格：
/// hash = text.hashCode()*31 + fold32(timeMs)（Java hashCode 语义复刻）；
/// fancyValue = floorMod(hash*0x61C8864F, 100)，11 样式权重
/// 气泡7/波浪5/其余九种各2（默认总 30%，弹窗「花式比例」
/// 0...100% 等比缩放权重，30% 与旧版逐条一致）；
/// 命中且图标开时 icon = floorMod(hash, 图标数)，普通弹幕无图标。
/// 图标边长 1.35×字号、间距 2、左置垂直居中、不乘透明度。
/// 动画四样式（果冻彩虹/金点/金星/花瓣）相位按播放时间算：
/// 由 DanmakuRenderer 采样为 Core Animation 关键帧（beginTime 以
/// 播放时间为轴），暂停冻结、拖动跳位即跳相位，逐帧零 CPU 绘制。
enum DanmakuFancyStyle: Int {
    case bubble = 0
    case wave = 1
    case trailTeal = 2
    case pinkBar = 3
    case trailViolet = 4
    case lightning = 5
    case starburst = 6
    case jellyRainbow = 7
    case goldDots = 8
    case goldStars = 9
    case petals = 10

    var isAnimated: Bool { rawValue >= DanmakuFancyStyle.jellyRainbow.rawValue }

    /// 装饰在文字+图标之外需要的横向空间（pt，对齐 Android dp）。
    var extraWidth: CGFloat {
        switch self {
        case .bubble: return 2 * 1.2
        case .trailTeal, .trailViolet: return 20
        case .pinkBar: return 2 * 7 + 13
        case .lightning: return 11 + 3
        case .starburst: return 2 * 11
        case .jellyRainbow: return 2 * 7
        case .goldDots, .goldStars, .petals: return 8
        case .wave: return 0
        }
    }

    /// 内容（图标+文字）在跨度内的左内缩。
    var padX: CGFloat {
        switch self {
        case .bubble: return 1.2
        case .pinkBar, .jellyRainbow: return 7
        case .starburst: return 11
        case .goldDots, .goldStars, .petals: return 4
        default: return 0
        }
    }

    /// 装饰超出 ascent 的纵向范围（上）。
    var verticalExtraTop: CGFloat {
        switch self {
        case .bubble: return 2.6
        case .pinkBar: return 6
        case .starburst: return 6.6
        case .jellyRainbow: return 4.1
        case .goldDots: return 4.2
        case .goldStars: return 6.8
        case .petals: return 7.5
        default: return 0
        }
    }

    /// 装饰超出 descent 的纵向范围（下）。
    var verticalExtraBottom: CGFloat {
        switch self {
        case .bubble: return 2.6
        case .wave: return 3.45
        case .trailTeal, .trailViolet: return 5.6
        case .pinkBar: return 2.5
        case .lightning: return 3.3
        case .starburst: return 6.6
        case .jellyRainbow: return 4.1
        case .goldDots: return 4.2
        case .goldStars: return 6.8
        case .petals: return 7.5
        }
    }
}

struct DanmakuTag {
    let style: DanmakuFancyStyle
    let iconIndex: Int
    let seed: Int32
}

enum DanmakuFancy {
    private static let styleWeights = [7, 5, 2, 2, 2, 2, 2, 2, 2, 2, 2]

    /// 随机颜色 16 色（对齐 Android DanmuSettingsState.PALETTE）。
    static let palette: [CGColor] = [
        0xFFFFFFFF, 0xFF70F3FF, 0xFF44CEF6, 0xFF3EEDE7,
        0xFF00E079, 0xFF2EDFA3, 0xFFBCE672, 0xFFFFF143,
        0xFFFFA631, 0xFFFF7500, 0xFFFF4E20, 0xFFFF2D51,
        0xFFEF7A82, 0xFFFF0097, 0xFFB0A4E3, 0xFF4B5CC4,
    ].map { CGColor.argb($0) }

    /// Java String.hashCode()：UTF-16 code unit、Int32 溢出语义。
    static func javaHashCode(_ text: String) -> Int32 {
        var hash: Int32 = 0
        for unit in text.utf16 {
            hash = hash &* 31 &+ Int32(unit)
        }
        return hash
    }

    static func hash(text: String, timeMs: Int64) -> Int32 {
        let fold = Int32(truncatingIfNeeded: timeMs ^ (timeMs >> 32))
        return javaHashCode(text) &* 31 &+ fold
    }

    static func floorMod(_ value: Int32, _ modulus: Int32) -> Int32 {
        let result = value % modulus
        return result >= 0 ? result : result + modulus
    }

    /// 返回 nil 表示无装饰。fancy 关时恒 nil（含图标）；icon 关时 iconIndex=-1。
    static func assign(text: String, time: Double, fancy: Bool, icon: Bool,
                       fancyRatio: Double = 30) -> DanmakuTag? {
        let ratio = min(max(fancyRatio.isFinite ? fancyRatio : 30, 0), 100)
        guard fancy, ratio > 0, !text.isEmpty else { return nil }
        let seed = hash(text: text, timeMs: Int64((min(max(time.isFinite ? time : 0, 0), 86_400) * 1000).rounded()))
        let fancyValue = Double(floorMod(seed &* Int32(bitPattern: 0x61C8864F), 100))
        guard fancyValue < ratio else { return nil }
        // 权重等比缩放：累计阈值 = 原累计/30×比例，30% 时与旧版
        // 逐条命中一致，100% 时全部命中且样式分布不变。
        var cumulative = 0.0
        var style: DanmakuFancyStyle?
        for (index, weight) in styleWeights.enumerated() {
            cumulative += Double(weight) / 30 * ratio
            if fancyValue < cumulative {
                style = DanmakuFancyStyle(rawValue: index)
                break
            }
        }
        guard let style else { return nil }
        let iconIndex = icon && !iconNames.isEmpty
            ? Int(floorMod(seed, Int32(iconNames.count))) : -1
        return DanmakuTag(style: style, iconIndex: iconIndex, seed: seed)
    }

    /// 随机颜色按稳定 hash 取色（同一条弹幕不变色）。
    static func randomColor(text: String, time: Double) -> CGColor {
        let seed = hash(text: text, timeMs: Int64((min(max(time.isFinite ? time : 0, 0), 86_400) * 1000).rounded()))
        return palette[Int(floorMod(seed, Int32(palette.count)))]
    }

    // MARK: 图标（assets/danmaku_icons 文件名排序编号，185 个）

    static let iconNames: [String] = [
        "132_expect", "132_flame", "132_grimace", "132_happy1",
        "132_watch", "210_gift", "210_ledger", "210_redpack",
        "210_weather", "dm_americano", "dm_apple_2", "dm_bodybuilder",
        "dm_bulb", "dm_bunny", "dm_butterfly", "dm_cake_2",
        "dm_cake_3", "dm_calendar", "dm_candle", "dm_cloudy",
        "dm_clown", "dm_cola", "dm_cola_1", "dm_cool",
        "dm_cool_1", "dm_cool_alt", "dm_countryside", "dm_cruise",
        "dm_cry", "dm_dialog", "dm_dinosaur", "dm_dog_angry",
        "dm_dog_blush", "dm_dog_got_it", "dm_dog_haha", "dm_dog_happy",
        "dm_dog_hehe", "dm_dog_hello", "dm_dog_selfie", "dm_dog_shy",
        "dm_dog_strong", "dm_dog_wow", "dm_duck", "dm_eating",
        "dm_elephant", "dm_envelope", "dm_female", "dm_flirty",
        "dm_food_apple", "dm_food_avocado", "dm_food_banana", "dm_food_bbq",
        "dm_food_beer", "dm_food_beer_alt", "dm_food_bell_pepper", "dm_food_blueberry",
        "dm_food_broad_bean", "dm_food_burger", "dm_food_cake", "dm_food_carrot",
        "dm_food_cheese", "dm_food_cherry", "dm_food_chestnut", "dm_food_chicken_leg",
        "dm_food_coconut", "dm_food_corn", "dm_food_donut", "dm_food_dragon_fruit",
        "dm_food_dried_lemon", "dm_food_dried_mango", "dm_food_dried_noodles", "dm_food_dried_strawberry",
        "dm_food_egg_product", "dm_food_egg_yolk_pastry", "dm_food_eggplant", "dm_food_fresh",
        "dm_food_fresh_alt", "dm_food_fries", "dm_food_grape", "dm_food_hami_melon",
        "dm_food_hawthorn", "dm_food_hotpot", "dm_food_hotpot_badge", "dm_food_icecream",
        "dm_food_icecream_badge", "dm_food_japanese", "dm_food_kiwi", "dm_food_lemon_juice",
        "dm_food_lychee", "dm_food_mango", "dm_food_mango_juice", "dm_food_mangosteen",
        "dm_food_matcha_mochi", "dm_food_melon_seed", "dm_food_milk_tea", "dm_food_mushroom",
        "dm_food_noodles", "dm_food_onion", "dm_food_orange", "dm_food_orange_juice",
        "dm_food_peach", "dm_food_peanut", "dm_food_pear", "dm_food_pineapple",
        "dm_food_pistachio", "dm_food_pizza", "dm_food_pomegranate", "dm_food_popsicle",
        "dm_food_pumpkin_seed", "dm_food_rice", "dm_food_rice_alt", "dm_food_rice_ball",
        "dm_food_roast_duck", "dm_food_salad", "dm_food_snow_pear", "dm_food_soda",
        "dm_food_spicy_strip", "dm_food_steak", "dm_food_steak_alt", "dm_food_strawberry",
        "dm_food_tangerine", "dm_food_toast", "dm_food_tomato_juice", "dm_food_watermelon",
        "dm_food_watermelon_juice", "dm_fox", "dm_fox_1", "dm_fries_2",
        "dm_frog", "dm_furious", "dm_gender", "dm_good_mood",
        "dm_hamster", "dm_happy", "dm_heart", "dm_hedgehog",
        "dm_hot_air_balloon", "dm_kiss", "dm_kitten", "dm_like",
        "dm_like_1", "dm_lime", "dm_mad", "dm_male",
        "dm_mango_juice_2", "dm_mask", "dm_nauseous", "dm_other_juice",
        "dm_otter", "dm_peach_blossom", "dm_peck", "dm_penguin",
        "dm_perfume", "dm_piglet", "dm_planet", "dm_polar_bear",
        "dm_popcorn", "dm_popularity", "dm_present", "dm_red_panda",
        "dm_rocket", "dm_rose", "dm_sad", "dm_sakura",
        "dm_shocked", "dm_sick", "dm_six", "dm_sleep",
        "dm_sloth", "dm_sparkle_eyes", "dm_squirrel", "dm_sunny",
        "dm_sweat", "dm_sweating", "dm_television", "dm_tiger",
        "dm_tomato_juice_2", "dm_trending", "dm_tsundere", "dm_veggies",
        "dm_watermelon_juice_2", "dm_weather_cold", "dm_weather_rain", "dm_wine_glass",
        "flower16",
    ]

    /// 粒子确定性随机 [0,1)：种子=同 hash，盐圆点1/星11/瓣21。
    static func particleRand(seed: Int32, index: Int, salt: Int) -> Double {
        var h = seed
            ^ (Int32(truncatingIfNeeded: index) &* Int32(bitPattern: 0x9E3779B9))
            ^ (Int32(truncatingIfNeeded: salt) &* Int32(bitPattern: 0x85EBCA6B))
        h ^= Int32(bitPattern: UInt32(bitPattern: h) >> 13)
        h = h &* Int32(bitPattern: 0xC2B2AE35)
        h ^= Int32(bitPattern: UInt32(bitPattern: h) >> 16)
        return Double(UInt32(bitPattern: h) >> 8) / 16777216.0
    }

    static func particleParams(seed: Int32, count: Int, saltBase: Int) -> [Double] {
        (0..<count).flatMap { i in
            (0..<5).map { k in particleRand(seed: seed, index: i, salt: saltBase + k) }
        }
    }
}

/// NSValue 点包装（iOS cgPoint / macOS point 两套 API 统一）。
func danmakuPointValue(_ point: CGPoint) -> NSValue {
    #if os(iOS)
    return NSValue(cgPoint: point)
    #else
    return NSValue(point: point)
    #endif
}

extension CGColor {
    /// 0xAARRGGBB 字面量（Android 颜色口径）。
    static func argb(_ value: UInt32) -> CGColor {
        CGColor(red: CGFloat((value >> 16) & 0xFF) / 255,
                green: CGFloat((value >> 8) & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255,
                alpha: CGFloat((value >> 24) & 0xFF) / 255)
    }
}

#if os(iOS)
typealias DanmakuPlatformFont = UIFont
#else
typealias DanmakuPlatformFont = NSFont
#endif

/// 单条弹幕的布局量（文字宽按平台字体实测，供轨道分配与跨度共用）。
struct DanmakuLayout {
    let tag: DanmakuTag?
    let textWidth: CGFloat
    let fontSize: CGFloat
    let ascent: CGFloat
    let descent: CGFloat
    let iconSize: CGFloat

    var padX: CGFloat { tag?.style.padX ?? 0 }
    var iconExtra: CGFloat { iconSize > 0 ? iconSize + 2 : 0 }
    var textOffsetX: CGFloat { padX + iconExtra }
    /// 跨度宽：文字 + 图标 + 装饰额外宽。
    var spanWidth: CGFloat {
        textWidth + iconExtra + (tag?.style.extraWidth ?? 0)
    }
    var extraTop: CGFloat { tag?.style.verticalExtraTop ?? 0 }
    var extraBottom: CGFloat { tag?.style.verticalExtraBottom ?? 0 }
    var textHeight: CGFloat { ascent + descent }
    var spanHeight: CGFloat { extraTop + textHeight + extraBottom }
    /// 基线相对跨度顶端的偏移。
    var baseline: CGFloat { extraTop + ascent }

    static func platformFont(size: CGFloat) -> DanmakuPlatformFont {
        DanmakuPlatformFont.systemFont(ofSize: size, weight: .semibold)
    }

    /// cachedTextWidth：同条弹幕在旧字号下实测的文字宽（已按字号比缩放），
    /// 传入时跳过文本测量——字号/速度等设置变更重排轨道不再全量测字。
    static func measure(item: DanmakuItem, fontSize: CGFloat,
                        fancy: Bool, icon: Bool, fancyRatio: Double = 30,
                        cachedTextWidth: CGFloat? = nil) -> DanmakuLayout {
        let tag = DanmakuFancy.assign(text: item.text, time: item.time,
                                      fancy: fancy, icon: icon,
                                      fancyRatio: fancyRatio)
        let font = platformFont(size: fontSize)
        let width = cachedTextWidth ?? ceil(
            (item.text as NSString).size(withAttributes: [.font: font]).width)
        return DanmakuLayout(
            tag: tag, textWidth: width, fontSize: fontSize,
            ascent: font.ascender, descent: -font.descender,
            iconSize: (tag?.iconIndex ?? -1) >= 0 ? 1.35 * fontSize : 0)
    }
}

/// 单条弹幕预渲染：静态部分（背景装饰+文字+前景静态装饰）一次栅格化为
/// CGImage，之后只由 CALayer 合成；动画四样式拆为独立图层用 Core
/// Animation 关键帧驱动。逐帧零 SwiftUI 视图重建、零 Canvas 重绘、
/// 零离屏 drawingGroup。透明度不烘焙进图片（图标不乘透明度口径靠
/// 图标独立图层保持），由图层 opacity 乘，改透明度即时生效不重渲染。
enum DanmakuRenderer {
    /// 预渲染在后台队列并发执行，共享缓存必须加锁（旧版只在
    /// 主线程调用无此问题）。
    private static let cacheLock = NSLock()
    private static var iconCache: [Int: CGImage] = [:]
    private static var starImage: CGImage?
    private static var petalImage: CGImage?
    private static var dotImages: [UInt32: CGImage] = [:]

    static func iconImage(index: Int) -> CGImage? {
        cacheLock.lock()
        let cached = iconCache[index]
        cacheLock.unlock()
        if let cached { return cached }
        let name = "DanmakuIcons/\(DanmakuFancy.iconNames[index])"
        #if os(iOS)
        let image = UIImage(named: name)?.cgImage
        #else
        let image = NSImage(named: NSImage.Name(name))?
            .cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
        if let image {
            cacheLock.lock()
            iconCache[index] = image
            cacheLock.unlock()
        }
        return image
    }

    /// 静态层图片（不含图标、不含动画装饰）。
    static func renderBase(item: DanmakuItem, layout: DanmakuLayout,
                           textColor: CGColor, scale: CGFloat) -> CGImage? {
        makeImage(pointSize: CGSize(width: layout.spanWidth,
                                    height: layout.spanHeight),
                  scale: scale) { ctx in
            DanmakuCanvas(ctx: ctx, layout: layout, textColor: textColor)
                .draw(item: item)
        }
    }

    /// 动画装饰图层（果冻描边/金点/金星/花瓣），beginTime 以播放时间
    /// 为轴（= item.time 起），与容器图层本地时间=播放时间的映射对齐：
    /// 暂停冻结、seek 跳相位都由容器 speed/timeOffset 自动完成。
    /// 周期时长 ×播放倍速换算，墙钟周期恒定不随倍速变。
    /// 返回图层 opacity 已设为 alpha，改透明度时上层直接改 opacity。
    static func makeAnimatedLayers(item: DanmakuItem, layout: DanmakuLayout,
                                   alpha: Float,
                                   reduceMotion: Bool,
                                   playbackRate: Double = 1) -> [CALayer] {
        guard let tag = layout.tag, tag.style.isAnimated else { return [] }
        switch tag.style {
        case .jellyRainbow:
            return [jellyLayer(item: item, layout: layout,
                               alpha: alpha, reduceMotion: reduceMotion,
                               playbackRate: playbackRate)]
        case .goldDots, .goldStars, .petals:
            let container = CALayer()
            container.frame = CGRect(x: 0, y: 0, width: layout.spanWidth,
                                     height: layout.spanHeight)
            container.opacity = alpha
            for layer in particleLayers(item: item, layout: layout, tag: tag,
                                        reduceMotion: reduceMotion,
                                        playbackRate: playbackRate) {
                container.addSublayer(layer)
            }
            return [container]
        default:
            return []
        }
    }

    // MARK: 果冻彩虹描边（conic 渐变层 + 描边蒙版，endPoint 绕圈动画）

    private static func jellyLayer(item: DanmakuItem, layout: DanmakuLayout,
                                   alpha: Float, reduceMotion: Bool,
                                   playbackRate: Double) -> CALayer {
        let top = layout.extraTop
        let rect = CGRect(x: 0, y: top - 3, width: layout.spanWidth,
                          height: layout.textHeight + 6)
        let gradient = CAGradientLayer()
        gradient.type = .conic
        gradient.colors = [0xFFFF4D4D, 0xFFFF9F2E, 0xFFFFE14D, 0xFF4DE66C,
                           0xFF2E9BE6, 0xFF9B5CF6, 0xFFFF4D4D]
            .map { CGColor.argb($0) }
        gradient.locations = (0...6).map { NSNumber(value: Double($0) / 6) }
        gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        // 图层只包描边环本身：conic 渐变动画逐帧重栅格，
        // 旧版按整条跨度高栅格，环外透明区也陪跑。
        gradient.frame = rect
        gradient.opacity = alpha
        let mask = CAShapeLayer()
        mask.frame = gradient.bounds
        let path = CGMutablePath()
        path.addRoundedRect(
            in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height),
            cornerWidth: rect.height / 2, cornerHeight: rect.height / 2)
        mask.path = path
        mask.fillColor = CGColor(gray: 0, alpha: 0)
        mask.strokeColor = CGColor(gray: 1, alpha: 1)
        mask.lineWidth = 2.2
        gradient.mask = mask
        if !reduceMotion {
            // 六色角渐变 4 秒旋转一圈（对齐旧逐帧绘制口径）。
            let values = (0...16).map { step -> NSValue in
                let angle = Double(step) / 16 * 2 * Double.pi
                return danmakuPointValue(CGPoint(
                    x: 0.5 + 0.5 * cos(angle), y: 0.5 + 0.5 * sin(angle)))
            }
            gradient.add(keyframes("endPoint", values,
                                   duration: 4 * playbackRate,
                                   begin: item.time),
                         forKey: "jelly")
        }
        return gradient
    }

    // MARK: 粒子（金点/金星/花瓣）：每粒子一图层，位置/透明度/旋转
    // 按旧逐帧公式采样为关键帧，GPU 插值，CPU 逐帧零开销。

    private struct ParticleSample {
        var point: CGPoint
        var opacity: Float
        var rotation: CGFloat = 0
    }

    private static func particleLayers(item: DanmakuItem, layout: DanmakuLayout,
                                       tag: DanmakuTag,
                                       reduceMotion: Bool,
                                       playbackRate: Double) -> [CALayer] {
        let top = layout.extraTop
        switch tag.style {
        case .goldDots:
            let params = DanmakuFancy.particleParams(seed: tag.seed, count: 20,
                                                     saltBase: 1)
            return (0..<20).map { i in
                let o = i * 5
                let cycle = 2.4 + params[o] * 1.6
                let radius = 1.1 + CGFloat(params[o + 4]) * 1.5
                let layer = CALayer()
                layer.bounds = CGRect(x: 0, y: 0, width: radius * 2,
                                      height: radius * 2)
                // 共享圆点贴图：旧版每粒子 backgroundColor+
                // cornerRadius 独立栅格，20 粒子 20 次离屏。
                layer.contents = sharedDotImage(
                    argb: i % 3 == 0 ? 0xFFFFE9A8 : 0xFFFFC93E)
                layer.contentsGravity = .resize
                animate(layer, item: item, cycle: cycle, offset: params[o + 1],
                        reduceMotion: reduceMotion,
                        playbackRate: playbackRate) { phase, _ in
                    ParticleSample(
                        point: CGPoint(
                            x: layout.spanWidth * CGFloat(1 - phase),
                            y: top + CGFloat(params[o + 2]) * layout.textHeight
                                + CGFloat(sin(phase * 2 * .pi
                                              + params[o + 3] * 6.28)) * 1.6),
                        opacity: Float(sin(phase * .pi)))
                }
                return layer
            }
        case .goldStars:
            let params = DanmakuFancy.particleParams(seed: tag.seed, count: 18,
                                                     saltBase: 11)
            return (0..<18).map { i in
                let o = i * 5
                let cycle = 3.0 + params[o] * 1.8
                let radius = 2.4 + CGFloat(params[o + 4]) * 2.4
                let layer = CALayer()
                layer.bounds = CGRect(x: 0, y: 0, width: radius * 2,
                                      height: radius * 2)
                layer.contents = sharedStarImage()
                layer.contentsGravity = .resize
                animate(layer, item: item, cycle: cycle, offset: params[o + 1],
                        reduceMotion: reduceMotion,
                        playbackRate: playbackRate) { phase, elapsedMs in
                    let twinkle = 0.45 + 0.55 * abs(
                        sin(elapsedMs / 280 + Double(i) * 1.7))
                    return ParticleSample(
                        point: CGPoint(
                            x: layout.spanWidth * CGFloat(1 - phase),
                            y: top + CGFloat(params[o + 2]) * layout.textHeight
                                + CGFloat(sin(phase * 2 * .pi
                                              + params[o + 3] * 6.28)) * 2),
                        opacity: Float(sin(phase * .pi) * twinkle),
                        rotation: CGFloat(phase * 2 * .pi))
                }
                return layer
            }
        case .petals:
            let params = DanmakuFancy.particleParams(seed: tag.seed, count: 5,
                                                     saltBase: 21)
            return (0..<5).map { i in
                let o = i * 5
                let cycle = 3.0 + params[o] * 1.4
                let layer = CALayer()
                layer.bounds = CGRect(x: 0, y: 0, width: 9, height: 9)
                layer.contents = sharedPetalImage()
                layer.contentsGravity = .resize
                animate(layer, item: item, cycle: cycle, offset: params[o + 1],
                        reduceMotion: reduceMotion,
                        playbackRate: playbackRate) { phase, _ in
                    let rotation = phase * 360 *
                        (params[o + 3] > 0.5 ? 1 : -1) + params[o + 4] * 360
                    return ParticleSample(
                        point: CGPoint(
                            x: layout.spanWidth * CGFloat(Double(i) + 0.5) / 5
                                + CGFloat(sin(phase * 2 * .pi
                                              + params[o + 2] * 6.28)) * 6,
                            y: top - 3 + CGFloat(phase)
                                * (layout.textHeight + 6)),
                        opacity: Float(sin(phase * .pi) * 0.9),
                        rotation: CGFloat(rotation * .pi / 180))
                }
                return layer
            }
        default:
            return []
        }
    }

    /// 采样一周期为 17 个关键帧循环播放（轨迹近正弦，线性
    /// 插值无可见差；旧 25 帧只增加渲染服务逐帧求值）；
    /// 相位偏移折进 beginTime。
    /// Reduce Motion 时只摆静态帧（elapsed=0 的相位，对齐旧口径）。
    private static func animate(
        _ layer: CALayer, item: DanmakuItem, cycle: Double, offset: Double,
        reduceMotion: Bool, playbackRate: Double,
        sample: (Double, Double) -> ParticleSample) {
        if reduceMotion {
            let still = sample(offset, 0)
            layer.position = still.point
            layer.opacity = still.opacity
            layer.transform = CATransform3DMakeRotation(still.rotation, 0, 0, 1)
            return
        }
        let steps = 16
        var points: [NSValue] = []
        var opacities: [NSNumber] = []
        var rotations: [NSNumber] = []
        for step in 0...steps {
            let phase = Double(step) / Double(steps)
            // 与旧公式 elapsed 对齐：phase=(elapsed+offset*cycle)/cycle。
            let elapsedMs = (phase - offset) * cycle * 1000
            let value = sample(phase, elapsedMs)
            points.append(danmakuPointValue(value.point))
            opacities.append(NSNumber(value: value.opacity))
            rotations.append(NSNumber(value: Double(value.rotation)))
        }
        // 本地周期=墙钟周期×倍速，相位偏移同步换算。
        let begin = item.time - offset * cycle * playbackRate
        layer.position = sample(0, -offset * cycle * 1000).point
        layer.opacity = 0
        layer.add(keyframes("position", points,
                            duration: cycle * playbackRate, begin: begin),
                  forKey: "pos")
        layer.add(keyframes("opacity", opacities,
                            duration: cycle * playbackRate, begin: begin),
                  forKey: "fade")
        layer.add(keyframes("transform.rotation.z", rotations,
                            duration: cycle * playbackRate, begin: begin),
                  forKey: "rot")
    }

    private static func keyframes(_ keyPath: String, _ values: [Any],
                                  duration: Double,
                                  begin: Double) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values
        animation.keyTimes = (0..<values.count).map {
            NSNumber(value: Double($0) / Double(values.count - 1))
        }
        animation.duration = duration
        animation.beginTime = begin
        animation.repeatCount = .infinity
        animation.calculationMode = .linear
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        return animation
    }

    private static func sharedDotImage(argb: UInt32) -> CGImage? {
        cacheLock.lock()
        let cached = dotImages[argb]
        cacheLock.unlock()
        if let cached { return cached }
        let image = makeImage(pointSize: CGSize(width: 24, height: 24),
                              scale: 2) { ctx in
            ctx.setFillColor(CGColor.argb(argb))
            ctx.fillEllipse(in: CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        if let image {
            cacheLock.lock()
            dotImages[argb] = image
            cacheLock.unlock()
        }
        return image
    }

    private static func sharedStarImage() -> CGImage? {
        cacheLock.lock()
        let cached = starImage
        cacheLock.unlock()
        if let cached { return cached }
        let made = makeImage(pointSize: CGSize(width: 24, height: 24),
                              scale: 2) { ctx in
            ctx.setFillColor(CGColor.argb(0xFFFFD23E))
            ctx.addPath(DanmakuCanvas.polygon(
                DanmakuCanvas.starPoints(),
                CGAffineTransform(scaleX: 11, y: 11)
                    .concatenating(CGAffineTransform(translationX: 12, y: 12))))
            ctx.fillPath()
        }
        if let made {
            cacheLock.lock()
            starImage = made
            cacheLock.unlock()
        }
        return made
    }

    private static func sharedPetalImage() -> CGImage? {
        cacheLock.lock()
        let cached = petalImage
        cacheLock.unlock()
        if let cached { return cached }
        let made = makeImage(pointSize: CGSize(width: 12, height: 12),
                               scale: 3) { ctx in
            ctx.setFillColor(CGColor.argb(0xFFFF9EC4))
            ctx.addPath(DanmakuCanvas.petalPath(
                CGAffineTransform(scaleX: 11, y: 11)
                    .concatenating(CGAffineTransform(translationX: 6, y: 6))))
            ctx.fillPath()
        }
        if let made {
            cacheLock.lock()
            petalImage = made
            cacheLock.unlock()
        }
        return made
    }

    /// y 向下坐标系的离屏位图（与图层坐标一致）。
    static func makeImage(pointSize: CGSize, scale: CGFloat,
                          draw: (CGContext) -> Void) -> CGImage? {
        guard pointSize.width.isFinite, pointSize.height.isFinite,
              scale.isFinite, scale > 0 else { return nil }
        let width = max(1, Int((min(pointSize.width, 1600) * scale).rounded(.up)))
        let height = max(1, Int((min(pointSize.height, 512) * scale).rounded(.up)))
        guard width * height <= 4_000_000 else { return nil }
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.translateBy(x: 0, y: pointSize.height * scale)
        ctx.scaleBy(x: scale, y: -scale)
        draw(ctx)
        return ctx.makeImage()
    }
}

/// 静态层绘制（背景装饰 → 文字阴影/文字 → 前景静态装饰），
/// 参数逐项对齐旧 DanmakuItemView / Android FancyDanmakuStuffer；
/// 透明度不在此乘（图层 opacity 统一乘，含阴影 0.75 系数）。
private struct DanmakuCanvas {
    let ctx: CGContext
    let layout: DanmakuLayout
    let textColor: CGColor

    private var top: CGFloat { layout.extraTop }
    private var bottom: CGFloat { layout.extraTop + layout.textHeight }
    private var centerY: CGFloat {
        layout.baseline + (-layout.ascent + layout.descent) / 2
    }

    func draw(item: DanmakuItem) {
        if let tag = layout.tag { drawBackground(tag: tag) }
        // 阴影：黑 0.75 下移 1pt（旧 SwiftUI shadow radius 1 近似）。
        drawText(item.text, color: CGColor(gray: 0, alpha: 0.75),
                 baselineY: layout.baseline + 1)
        drawText(item.text, color: textColor, baselineY: layout.baseline)
        if let tag = layout.tag { drawForeground(tag: tag) }
    }

    private func drawText(_ text: String, color: CGColor, baselineY: CGFloat) {
        let font = DanmakuLayout.platformFont(size: layout.fontSize)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String):
                font as CTFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                color,
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        ctx.saveGState()
        ctx.translateBy(x: layout.textOffsetX, y: baselineY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    // MARK: 背景层（气泡/粉条/星爆/果冻黑底）

    private func drawBackground(tag: DanmakuTag) {
        switch tag.style {
        case .bubble:
            let rect = CGRect(x: 0, y: top - 2, width: layout.spanWidth,
                              height: layout.textHeight + 4)
            stroke(roundedRect(rect), color: textColor, width: 1.2)
        case .pinkBar:
            drawPinkBar()
        case .starburst:
            drawStarburst()
        case .jellyRainbow:
            let rect = CGRect(x: 0, y: top - 3, width: layout.spanWidth,
                              height: layout.textHeight + 6)
            fill(roundedRect(rect), color: CGColor(gray: 0, alpha: 0.55))
        default:
            break
        }
    }

    private func drawPinkBar() {
        let rect = CGRect(x: 0, y: top - 2.5, width: layout.spanWidth,
                          height: layout.textHeight + 5)
        fill(roundedRect(rect), color: CGColor.argb(0x59FF7BAC))
        let square = rect.height * 0.42
        fill(rectPath(CGRect(x: 2, y: rect.midY - square / 2,
                             width: square, height: square)),
             color: CGColor.argb(0xFFFF5C8A))
        let textEndX = layout.textOffsetX + layout.textWidth
        let heartSize: CGFloat = 13
        fill(Self.heartPath(
            CGAffineTransform(scaleX: heartSize, y: heartSize)
                .concatenating(CGAffineTransform(
                    translationX: textEndX + heartSize / 2 + 1, y: rect.midY))),
             color: CGColor.argb(0xFFFF5C8A))
        fill(Self.polygon(
            Self.starPoints(),
            CGAffineTransform(scaleX: 4.5, y: 4.5)
                .concatenating(CGAffineTransform(
                    translationX: textEndX + heartSize + 1, y: rect.minY + 1))),
             color: CGColor.argb(0xFFFFD23E))
    }

    private func drawStarburst() {
        let path = Self.polygon(
            Self.starburstPoints(),
            CGAffineTransform(scaleX: layout.spanWidth / 2,
                              y: layout.textHeight / 2 + 6)
                .concatenating(CGAffineTransform(
                    translationX: layout.spanWidth / 2, y: centerY)))
        fill(path, color: CGColor.argb(0xE6FF8A1E))
        stroke(path, color: CGColor.argb(0xFF8A4A00), width: 1.2)
        for cx in [CGFloat(3.5), layout.spanWidth - 3.5] {
            fill(ellipse(CGRect(x: cx - 1.6, y: centerY - 1.6,
                                width: 3.2, height: 3.2)),
                 color: CGColor(gray: 1, alpha: 1))
        }
    }

    // MARK: 前景静态层（波浪/拖尾/闪电；动画四样式走图层）

    private func drawForeground(tag: DanmakuTag) {
        switch tag.style {
        case .wave:
            drawWave()
        case .trailTeal:
            drawTrail(start: CGColor.argb(0xFF2EE6A8),
                      end: CGColor.argb(0xFF2E9BE6))
        case .trailViolet:
            drawTrail(start: CGColor.argb(0xFF7B6CF6),
                      end: CGColor.argb(0xFFE66CF6))
        case .lightning:
            drawLightning()
        default:
            break
        }
    }

    private func drawWave() {
        let width = layout.textWidth
        guard width > 0 else { return }
        let waveY = bottom + 1.5
        let halfWave: CGFloat = 3.5
        let amplitude: CGFloat = 1.2
        let path = CGMutablePath()
        path.move(to: CGPoint(x: layout.textOffsetX, y: waveY))
        var up = true
        var cx: CGFloat = 0
        while cx < width {
            let nextX = min(cx + halfWave, width)
            path.addQuadCurve(
                to: CGPoint(x: layout.textOffsetX + nextX, y: waveY),
                control: CGPoint(x: layout.textOffsetX + (cx + nextX) / 2,
                                 y: waveY + (up ? -amplitude : amplitude)))
            cx = nextX
            up.toggle()
        }
        stroke(path, color: textColor, width: 1.5, cap: .round)
    }

    private func drawTrail(start: CGColor, end: CGColor) {
        let startX = layout.textOffsetX
        let endX = startX + layout.textWidth + 20
        let trailY = bottom + 3
        // 渐变线：描边转填充路径后裁剪刷线性渐变（尾端透明）。
        ctx.saveGState()
        ctx.setLineWidth(2.2)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: startX, y: trailY))
        ctx.addLine(to: CGPoint(x: endX, y: trailY))
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [start, end.copy(alpha: 0) ?? end] as CFArray,
            locations: [0, 1]) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: startX, y: trailY),
                end: CGPoint(x: endX, y: trailY),
                options: [])
        }
        ctx.restoreGState()
        fill(ellipse(CGRect(x: startX - 2.6, y: trailY - 2.6,
                            width: 5.2, height: 5.2)), color: start)
        let endRadius: CGFloat = 2.6 * 0.55
        fill(ellipse(CGRect(x: endX - endRadius, y: trailY - endRadius,
                            width: endRadius * 2, height: endRadius * 2)),
             color: start)
    }

    private func drawLightning() {
        let boltWidth: CGFloat = 11
        let bx = layout.textOffsetX + layout.textWidth + 2
        let bolt = Self.polygon(
            Self.boltPoints(),
            CGAffineTransform(scaleX: boltWidth, y: layout.textHeight)
                .concatenating(CGAffineTransform(translationX: bx, y: top)))
        fill(bolt, color: CGColor.argb(0xFFFFE14D))
        stroke(bolt, color: CGColor.argb(0xFF4DA3FF), width: 1)
        let arcY = bottom + 2.5
        let segment = max(CGFloat(9), layout.textWidth / 6)
        var cx = layout.textOffsetX
        let limit = layout.textOffsetX + layout.textWidth
        let dashes = CGMutablePath()
        while cx < limit {
            let nextX = min(cx + segment * 0.72, limit)
            dashes.move(to: CGPoint(x: cx, y: arcY))
            dashes.addLine(to: CGPoint(x: nextX, y: arcY))
            cx += segment
        }
        stroke(dashes, color: CGColor.argb(0xFF4DA3FF), width: 1.6, cap: .round)
    }

    // MARK: 路径工具

    private func fill(_ path: CGPath, color: CGColor) {
        ctx.setFillColor(color)
        ctx.addPath(path)
        ctx.fillPath()
    }

    private func stroke(_ path: CGPath, color: CGColor, width: CGFloat,
                        cap: CGLineCap = .butt) {
        ctx.setStrokeColor(color)
        ctx.setLineWidth(width)
        ctx.setLineCap(cap)
        ctx.addPath(path)
        ctx.strokePath()
    }

    private func roundedRect(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.addRoundedRect(in: rect, cornerWidth: rect.height / 2,
                            cornerHeight: rect.height / 2)
        return path
    }

    private func rectPath(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.addRect(rect)
        return path
    }

    private func ellipse(_ rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.addEllipse(in: rect)
        return path
    }

    // MARK: 单位空间形状（对齐 Android companion 路径）

    static func polygon(_ points: [CGPoint],
                        _ transform: CGAffineTransform) -> CGPath {
        let path = CGMutablePath()
        for (index, point) in points.enumerated() {
            let transformed = point.applying(transform)
            if index == 0 {
                path.move(to: transformed)
            } else {
                path.addLine(to: transformed)
            }
        }
        path.closeSubpath()
        return path
    }

    static func starPoints() -> [CGPoint] {
        (0..<10).map { i in
            let angle = -Double.pi / 2 + Double(i) * Double.pi / 5
            let r = i % 2 == 0 ? 1.0 : 0.45
            return CGPoint(x: cos(angle) * r, y: sin(angle) * r)
        }
    }

    static func boltPoints() -> [CGPoint] {
        [CGPoint(x: 0.62, y: 0), CGPoint(x: 0.08, y: 0.58),
         CGPoint(x: 0.44, y: 0.58), CGPoint(x: 0.30, y: 1),
         CGPoint(x: 0.95, y: 0.40), CGPoint(x: 0.58, y: 0.40)]
    }

    static func starburstPoints() -> [CGPoint] {
        let points = 28
        return (0..<(points * 2)).map { i in
            let angle = Double(i) * Double.pi / Double(points)
            let scale = i % 2 == 0 ? 1.0 : 0.86
            return CGPoint(x: cos(angle) * scale, y: sin(angle) * scale)
        }
    }

    static func heartPath(_ transform: CGAffineTransform) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 0.425).applying(transform))
        path.addCurve(
            to: CGPoint(x: 0, y: -0.19).applying(transform),
            control1: CGPoint(x: -0.625, y: 0).applying(transform),
            control2: CGPoint(x: -0.36, y: -0.5).applying(transform))
        path.addCurve(
            to: CGPoint(x: 0, y: 0.425).applying(transform),
            control1: CGPoint(x: 0.36, y: -0.5).applying(transform),
            control2: CGPoint(x: 0.625, y: 0).applying(transform))
        path.closeSubpath()
        return path
    }

    static func petalPath(_ transform: CGAffineTransform) -> CGPath {
        let w: CGFloat = 4.6 / 9
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: -0.5).applying(transform))
        path.addCurve(
            to: CGPoint(x: 0, y: 0.5).applying(transform),
            control1: CGPoint(x: w, y: -0.25).applying(transform),
            control2: CGPoint(x: w, y: 0.25).applying(transform))
        path.addCurve(
            to: CGPoint(x: 0, y: -0.5).applying(transform),
            control1: CGPoint(x: -w, y: 0.25).applying(transform),
            control2: CGPoint(x: -w, y: -0.25).applying(transform))
        path.closeSubpath()
        return path
    }
}
