import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 花式/图标/动画弹幕，对齐 YMBox Android FancyDanmaku.kt 规格：
/// hash = text.hashCode()*31 + fold32(timeMs)（Java hashCode 语义复刻）；
/// fancyValue = floorMod(hash*0x61C8864F, 100)，11 样式权重
/// 气泡7/波浪5/其余九种各2（总 30%，其余 70% 无装饰）；
/// 命中且图标开时 icon = floorMod(hash, 图标数)，普通弹幕无图标。
/// 图标边长 1.35×字号、间距 2、左置垂直居中、不乘透明度。
/// 动画四样式（果冻彩虹/金点/金星/花瓣）相位按播放时间算：
/// elapsed = currentTime - item.time，暂停冻结、拖动跳位即跳相位。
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
    static let palette: [Color] = [
        0xFFFFFFFF, 0xFF70F3FF, 0xFF44CEF6, 0xFF3EEDE7,
        0xFF00E079, 0xFF2EDFA3, 0xFFBCE672, 0xFFFFF143,
        0xFFFFA631, 0xFFFF7500, 0xFFFF4E20, 0xFFFF2D51,
        0xFFEF7A82, 0xFFFF0097, 0xFFB0A4E3, 0xFF4B5CC4,
    ].map { Color(argb: $0) }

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
    static func assign(text: String, time: Double, fancy: Bool, icon: Bool) -> DanmakuTag? {
        guard fancy, !text.isEmpty else { return nil }
        let seed = hash(text: text, timeMs: Int64((time * 1000).rounded()))
        let fancyValue = floorMod(seed &* Int32(bitPattern: 0x61C8864F), 100)
        var cumulative: Int32 = 0
        var style: DanmakuFancyStyle?
        for (index, weight) in styleWeights.enumerated() {
            cumulative += Int32(weight)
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
    static func randomColor(text: String, time: Double) -> Color {
        let seed = hash(text: text, timeMs: Int64((time * 1000).rounded()))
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

    static func measure(item: DanmakuItem, fontSize: CGFloat,
                        fancy: Bool, icon: Bool) -> DanmakuLayout {
        let tag = DanmakuFancy.assign(text: item.text, time: item.time,
                                      fancy: fancy, icon: icon)
        #if os(iOS)
        let font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
        let ascent = font.ascender
        let descent = -font.descender
        #else
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let ascent = font.ascender
        let descent = -font.descender
        #endif
        let width = (item.text as NSString)
            .size(withAttributes: [.font: font]).width
        return DanmakuLayout(
            tag: tag, textWidth: ceil(width), fontSize: fontSize,
            ascent: ascent, descent: descent,
            iconSize: (tag?.iconIndex ?? -1) >= 0 ? 1.35 * fontSize : 0)
    }
}

/// 单条弹幕渲染：背景装饰 → 图标 → 文字 → 前景/动画装饰，
/// 绘制参数逐项对齐 Android FancyDanmakuStuffer。
struct DanmakuItemView: View {
    let item: DanmakuItem
    let layout: DanmakuLayout
    let textColor: Color
    let alpha: Double
    /// 动画相位（秒）：currentTime - item.time，暂停时由上层冻结。
    let elapsed: Double
    let reduceMotion: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let tag = layout.tag {
                Canvas { context, _ in
                    drawBackground(context: &context, tag: tag)
                }
                .frame(width: layout.spanWidth, height: layout.spanHeight)
            }
            if let tag = layout.tag, tag.iconIndex >= 0, layout.iconSize > 0 {
                // 图标不乘透明度（对齐 Android）。
                Image("DanmakuIcons/\(DanmakuFancy.iconNames[tag.iconIndex])")
                    .resizable()
                    .interpolation(.high)
                    .frame(width: layout.iconSize, height: layout.iconSize)
                    .offset(x: layout.padX,
                            y: layout.baseline + (-layout.ascent + layout.descent) / 2
                                - layout.iconSize / 2)
            }
            Text(item.text)
                .font(.system(size: layout.fontSize, weight: .semibold))
                .foregroundStyle(textColor.opacity(alpha))
                .shadow(color: .black.opacity(0.75 * alpha), radius: 1, x: 0, y: 1)
                .lineLimit(1)
                .fixedSize()
                .offset(x: layout.textOffsetX, y: layout.extraTop)
            if let tag = layout.tag {
                Canvas { context, _ in
                    drawForeground(context: &context, tag: tag)
                }
                .frame(width: layout.spanWidth, height: layout.spanHeight)
            }
        }
        .frame(width: layout.spanWidth, height: layout.spanHeight,
               alignment: .topLeading)
    }

    private var top: CGFloat { layout.extraTop }
    private var bottom: CGFloat { layout.extraTop + layout.textHeight }
    private var centerY: CGFloat { layout.baseline + (-layout.ascent + layout.descent) / 2 }

    // MARK: 背景层（气泡/粉条/星爆/果冻黑底）

    private func drawBackground(context: inout GraphicsContext, tag: DanmakuTag) {
        switch tag.style {
        case .bubble:
            let rect = CGRect(x: 0, y: top - 2,
                              width: layout.spanWidth,
                              height: layout.textHeight + 4)
            context.stroke(
                Path(roundedRect: rect, cornerRadius: rect.height / 2),
                with: .color(textColor.opacity(alpha)), lineWidth: 1.2)
        case .pinkBar:
            drawPinkBar(context: &context)
        case .starburst:
            drawStarburst(context: &context)
        case .jellyRainbow:
            let rect = CGRect(x: 0, y: top - 3,
                              width: layout.spanWidth,
                              height: layout.textHeight + 6)
            context.fill(
                Path(roundedRect: rect, cornerRadius: rect.height / 2),
                with: .color(.black.opacity(0.55 * alpha)))
        default:
            break
        }
    }

    private func drawPinkBar(context: inout GraphicsContext) {
        let rect = CGRect(x: 0, y: top - 2.5,
                          width: layout.spanWidth,
                          height: layout.textHeight + 5)
        context.fill(
            Path(roundedRect: rect, cornerRadius: rect.height / 2),
            with: .color(Color(argb: 0x59FF7BAC).opacity(alpha)))
        let square = rect.height * 0.42
        context.fill(
            Path(CGRect(x: 2, y: rect.midY - square / 2,
                        width: square, height: square)),
            with: .color(Color(argb: 0xFFFF5C8A).opacity(alpha)))
        let textEndX = layout.textOffsetX + layout.textWidth
        let heartSize: CGFloat = 13
        var heart = Self.heartUnitPath()
        heart = heart.applying(
            CGAffineTransform(scaleX: heartSize, y: heartSize)
                .concatenating(CGAffineTransform(
                    translationX: textEndX + heartSize / 2 + 1, y: rect.midY)))
        context.fill(heart, with: .color(Color(argb: 0xFFFF5C8A).opacity(alpha)))
        var star = Self.starUnitPath()
        star = star.applying(
            CGAffineTransform(scaleX: 4.5, y: 4.5)
                .concatenating(CGAffineTransform(
                    translationX: textEndX + heartSize + 1, y: rect.minY + 1)))
        context.fill(star, with: .color(Color(argb: 0xFFFFD23E).opacity(alpha)))
    }

    private func drawStarburst(context: inout GraphicsContext) {
        var path = Self.starburstUnitPath()
        path = path.applying(
            CGAffineTransform(scaleX: layout.spanWidth / 2,
                              y: layout.textHeight / 2 + 6)
                .concatenating(CGAffineTransform(
                    translationX: layout.spanWidth / 2, y: centerY)))
        context.fill(path, with: .color(Color(argb: 0xE6FF8A1E).opacity(alpha)))
        context.stroke(path, with: .color(Color(argb: 0xFF8A4A00).opacity(alpha)),
                       lineWidth: 1.2)
        for cx in [CGFloat(3.5), layout.spanWidth - 3.5] {
            context.fill(
                Path(ellipseIn: CGRect(x: cx - 1.6, y: centerY - 1.6,
                                       width: 3.2, height: 3.2)),
                with: .color(.white.opacity(alpha)))
        }
    }

    // MARK: 前景层（波浪/拖尾/闪电 + 动画四样式）

    private func drawForeground(context: inout GraphicsContext, tag: DanmakuTag) {
        let phase = reduceMotion ? 0 : max(elapsed, 0)
        switch tag.style {
        case .wave:
            drawWave(context: &context)
        case .trailTeal:
            drawTrail(context: &context,
                      start: Color(argb: 0xFF2EE6A8),
                      end: Color(argb: 0xFF2E9BE6))
        case .trailViolet:
            drawTrail(context: &context,
                      start: Color(argb: 0xFF7B6CF6),
                      end: Color(argb: 0xFFE66CF6))
        case .lightning:
            drawLightning(context: &context)
        case .jellyRainbow:
            drawJellyOutline(context: &context, elapsed: phase)
        case .goldDots:
            drawGoldDots(context: &context, tag: tag, elapsed: phase)
        case .goldStars:
            drawGoldStars(context: &context, tag: tag, elapsed: phase)
        case .petals:
            drawPetals(context: &context, tag: tag, elapsed: phase)
        default:
            break
        }
    }

    private func drawWave(context: inout GraphicsContext) {
        let width = layout.textWidth
        guard width > 0 else { return }
        let waveY = bottom + 1.5
        let halfWave: CGFloat = 3.5
        let amplitude: CGFloat = 1.2
        var path = Path()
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
        context.stroke(path, with: .color(textColor.opacity(alpha)),
                       style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
    }

    private func drawTrail(context: inout GraphicsContext,
                           start: Color, end: Color) {
        let startX = layout.textOffsetX
        let endX = startX + layout.textWidth + 20
        let trailY = bottom + 3
        var line = Path()
        line.move(to: CGPoint(x: startX, y: trailY))
        line.addLine(to: CGPoint(x: endX, y: trailY))
        context.stroke(
            line,
            with: .linearGradient(
                Gradient(colors: [start.opacity(alpha), end.opacity(0)]),
                startPoint: CGPoint(x: startX, y: trailY),
                endPoint: CGPoint(x: endX, y: trailY)),
            style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
        context.fill(
            Path(ellipseIn: CGRect(x: startX - 2.6, y: trailY - 2.6,
                                   width: 5.2, height: 5.2)),
            with: .color(start.opacity(alpha)))
        let endRadius: CGFloat = 2.6 * 0.55
        context.fill(
            Path(ellipseIn: CGRect(x: endX - endRadius, y: trailY - endRadius,
                                   width: endRadius * 2, height: endRadius * 2)),
            with: .color(start.opacity(alpha)))
    }

    private func drawLightning(context: inout GraphicsContext) {
        let boltWidth: CGFloat = 11
        let bx = layout.textOffsetX + layout.textWidth + 2
        var bolt = Self.boltUnitPath()
        bolt = bolt.applying(
            CGAffineTransform(scaleX: boltWidth, y: layout.textHeight)
                .concatenating(CGAffineTransform(translationX: bx, y: top)))
        context.fill(bolt, with: .color(Color(argb: 0xFFFFE14D).opacity(alpha)))
        context.stroke(bolt, with: .color(Color(argb: 0xFF4DA3FF).opacity(alpha)),
                       lineWidth: 1)
        let arcY = bottom + 2.5
        let segment = max(CGFloat(9), layout.textWidth / 6)
        var cx = layout.textOffsetX
        let limit = layout.textOffsetX + layout.textWidth
        var dashes = Path()
        while cx < limit {
            let nextX = min(cx + segment * 0.72, limit)
            dashes.move(to: CGPoint(x: cx, y: arcY))
            dashes.addLine(to: CGPoint(x: nextX, y: arcY))
            cx += segment
        }
        context.stroke(dashes,
                       with: .color(Color(argb: 0xFF4DA3FF).opacity(alpha)),
                       style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
    }

    /// 果冻彩虹描边：六色角渐变 4 秒旋转一圈。
    private func drawJellyOutline(context: inout GraphicsContext, elapsed: Double) {
        let rect = CGRect(x: 0, y: top - 3,
                          width: layout.spanWidth,
                          height: layout.textHeight + 6)
        let colors: [Color] = [0xFFFF4D4D, 0xFFFF9F2E, 0xFFFFE14D,
                               0xFF4DE66C, 0xFF2E9BE6, 0xFF9B5CF6,
                               0xFFFF4D4D].map { Color(argb: $0).opacity(alpha) }
        let angle = elapsed.truncatingRemainder(dividingBy: 4) / 4 * 360
        context.stroke(
            Path(roundedRect: rect, cornerRadius: rect.height / 2),
            with: .conicGradient(
                Gradient(colors: colors),
                center: CGPoint(x: rect.midX, y: rect.midY),
                angle: .degrees(angle)),
            lineWidth: 2.2)
    }

    private func drawGoldDots(context: inout GraphicsContext,
                              tag: DanmakuTag, elapsed: Double) {
        let params = DanmakuFancy.particleParams(seed: tag.seed, count: 20, saltBase: 1)
        let elapsedMs = elapsed * 1000
        for i in 0..<20 {
            let o = i * 5
            let cycleMs = 2400 + params[o] * 1600
            let phase = (elapsedMs + params[o + 1] * cycleMs)
                .truncatingRemainder(dividingBy: cycleMs) / cycleMs
            let px = layout.spanWidth * CGFloat(1 - phase)
            let py = top + CGFloat(params[o + 2]) * layout.textHeight
                + CGFloat(sin(phase * 2 * .pi + params[o + 3] * 6.28)) * 1.6
            let fade = sin(phase * .pi)
            let color = i % 3 == 0
                ? Color(argb: 0xFFFFE9A8) : Color(argb: 0xFFFFC93E)
            let radius = 1.1 + CGFloat(params[o + 4]) * 1.5
            context.fill(
                Path(ellipseIn: CGRect(x: px - radius, y: py - radius,
                                       width: radius * 2, height: radius * 2)),
                with: .color(color.opacity(alpha * fade)))
        }
    }

    private func drawGoldStars(context: inout GraphicsContext,
                               tag: DanmakuTag, elapsed: Double) {
        let params = DanmakuFancy.particleParams(seed: tag.seed, count: 18, saltBase: 11)
        let elapsedMs = elapsed * 1000
        for i in 0..<18 {
            let o = i * 5
            let cycleMs = 3000 + params[o] * 1800
            let phase = (elapsedMs + params[o + 1] * cycleMs)
                .truncatingRemainder(dividingBy: cycleMs) / cycleMs
            let px = layout.spanWidth * CGFloat(1 - phase)
            let py = top + CGFloat(params[o + 2]) * layout.textHeight
                + CGFloat(sin(phase * 2 * .pi + params[o + 3] * 6.28)) * 2
            let twinkle = 0.45 + 0.55 * abs(sin(elapsedMs / 280 + Double(i) * 1.7))
            let fade = sin(phase * .pi)
            let radius = 2.4 + CGFloat(params[o + 4]) * 2.4
            var star = Self.starUnitPath()
            star = star.applying(
                CGAffineTransform(scaleX: radius, y: radius)
                    .concatenating(CGAffineTransform(
                        rotationAngle: CGFloat(phase * 2 * .pi)))
                    .concatenating(CGAffineTransform(translationX: px, y: py)))
            context.fill(star, with: .color(
                Color(argb: 0xFFFFD23E).opacity(alpha * fade * twinkle)))
        }
    }

    private func drawPetals(context: inout GraphicsContext,
                            tag: DanmakuTag, elapsed: Double) {
        let params = DanmakuFancy.particleParams(seed: tag.seed, count: 5, saltBase: 21)
        let elapsedMs = elapsed * 1000
        let petalTop = top - 3
        let height = layout.textHeight + 6
        for i in 0..<5 {
            let o = i * 5
            let cycleMs = 3000 + params[o] * 1400
            let phase = (elapsedMs + params[o + 1] * cycleMs)
                .truncatingRemainder(dividingBy: cycleMs) / cycleMs
            let px = layout.spanWidth * CGFloat(Double(i) + 0.5) / 5
                + CGFloat(sin(phase * 2 * .pi + params[o + 2] * 6.28)) * 6
            let py = petalTop + CGFloat(phase) * height
            let fade = sin(phase * .pi)
            let rotation = phase * 360 * (params[o + 3] > 0.5 ? 1 : -1)
                + params[o + 4] * 360
            var petal = Self.petalUnitPath()
            petal = petal.applying(
                CGAffineTransform(scaleX: 9, y: 9)
                    .concatenating(CGAffineTransform(
                        rotationAngle: CGFloat(rotation * .pi / 180)))
                    .concatenating(CGAffineTransform(translationX: px, y: py)))
            context.fill(petal, with: .color(
                Color(argb: 0xFFFF9EC4).opacity(alpha * fade * 0.9)))
        }
    }

    // MARK: 单位空间形状（对齐 Android companion 路径）

    private static func starUnitPath() -> Path {
        var path = Path()
        for i in 0..<10 {
            let angle = -Double.pi / 2 + Double(i) * Double.pi / 5
            let r = i % 2 == 0 ? 1.0 : 0.45
            let point = CGPoint(x: cos(angle) * r, y: sin(angle) * r)
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }

    private static func heartUnitPath() -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 0, y: 0.425))
        path.addCurve(to: CGPoint(x: 0, y: -0.19),
                      control1: CGPoint(x: -0.625, y: 0),
                      control2: CGPoint(x: -0.36, y: -0.5))
        path.addCurve(to: CGPoint(x: 0, y: 0.425),
                      control1: CGPoint(x: 0.36, y: -0.5),
                      control2: CGPoint(x: 0.625, y: 0))
        path.closeSubpath()
        return path
    }

    private static func boltUnitPath() -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 0.62, y: 0))
        path.addLine(to: CGPoint(x: 0.08, y: 0.58))
        path.addLine(to: CGPoint(x: 0.44, y: 0.58))
        path.addLine(to: CGPoint(x: 0.30, y: 1))
        path.addLine(to: CGPoint(x: 0.95, y: 0.40))
        path.addLine(to: CGPoint(x: 0.58, y: 0.40))
        path.closeSubpath()
        return path
    }

    private static func petalUnitPath() -> Path {
        let w: CGFloat = 4.6 / 9
        var path = Path()
        path.move(to: CGPoint(x: 0, y: -0.5))
        path.addCurve(to: CGPoint(x: 0, y: 0.5),
                      control1: CGPoint(x: w, y: -0.25),
                      control2: CGPoint(x: w, y: 0.25))
        path.addCurve(to: CGPoint(x: 0, y: -0.5),
                      control1: CGPoint(x: -w, y: 0.25),
                      control2: CGPoint(x: -w, y: -0.25))
        path.closeSubpath()
        return path
    }

    private static func starburstUnitPath() -> Path {
        var path = Path()
        let points = 28
        for i in 0..<(points * 2) {
            let angle = Double(i) * Double.pi / Double(points)
            let scale = i % 2 == 0 ? 1.0 : 0.86
            let point = CGPoint(x: cos(angle) * scale, y: sin(angle) * scale)
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }
}

extension Color {
    /// 0xAARRGGBB 字面量（Android 颜色口径）。
    init(argb: UInt32) {
        self.init(
            red: Double((argb >> 16) & 0xFF) / 255,
            green: Double((argb >> 8) & 0xFF) / 255,
            blue: Double(argb & 0xFF) / 255,
            opacity: Double((argb >> 24) & 0xFF) / 255)
    }
}
