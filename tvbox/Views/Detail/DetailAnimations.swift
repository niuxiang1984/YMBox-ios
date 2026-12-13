import SwiftUI
#if os(macOS)
import AppKit
#endif
#if os(iOS)
import CoreMotion
import UIKit
#endif

// MARK: - 票根动画（对齐 YMBox Android FollowTicket.kt）
//
// 时间轴 2400ms 线性：0~0.34 票根竖着（90°）从顶部碟机入口缝出机；
// 0.34~0.72 边下落边回正（横向随设备倾斜漂移+倾斜）；0.72~0.82 落地回弹；
// 0.95 后淡出。收藏加入与追剧日历加入共用同一动画（Android 同口径，
// 票面无「已加入」文案，四项为片名/简介/上映日期/双评分）；
// 移除走底部绿色真玻璃胶囊提示 1500ms。

struct FollowTicketData {
    var title: String
    var description: String
    var dateText: String
    var posterURL: URL?
    /// 票面底色源：当前海报取色优先，无海报/取色失败由调用方回退种子色。
    var tintColor: Color?
    var tmdbRating: String?
    var doubanRating: String?
}

private enum TicketTimeline {
    static let duration: Double = 2.4
    static let pOut: CGFloat = 0.34
    static let pFall: CGFloat = 0.72
    static let pBounce: CGFloat = 0.82
    static let pFade: CGFloat = 0.95
}

#if os(iOS)
private final class TiltFilterBox {
    var value: CGFloat = 0
}
#endif

struct FollowTicketOverlay: View {
    let data: FollowTicketData
    let playToken: Int
    var onFinished: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startDate: Date?
    @State private var tilt: CGFloat = 0
    #if os(iOS)
    @State private var motionManager = CMMotionManager()
    /// 滤波值引用盒：逃逸闭包捕获 @State 读到的是旧值快照，
    /// 低通滤波永不累积（tilt 恒为原始值 12%），票根几乎不跟
    /// 重力——滤波状态必须放引用类型里跨回调累积。
    @State private var tiltBox = TiltFilterBox()
    #endif

    var body: some View {
        GeometryReader { geometry in
            TimelineView(.animation) { context in
                let p = progress(at: context.date)
                ticketScene(size: geometry.size, progress: p)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .task(id: playToken) {
            startDate = Date()
            startTilt()
            hapticPulse()
            // 出机整段持续麻感：15ms 脉冲、46ms 间隔（Android 同口径的近似）。
            let outEnd = TicketTimeline.duration * Double(TicketTimeline.pOut)
            var elapsed: Double = 0
            while elapsed < outEnd {
                try? await Task.sleep(nanoseconds: 46_000_000)
                elapsed += 0.046
                hapticPulse()
            }
            let fallAt = TicketTimeline.duration * Double(TicketTimeline.pFall)
            let remain = fallAt - outEnd
            if remain > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remain * 1_000_000_000))
            }
            hapticLand()
            let tail = TicketTimeline.duration - fallAt
            try? await Task.sleep(nanoseconds: UInt64(tail * 1_000_000_000))
            stopTilt()
            onFinished()
        }
        .onDisappear { stopTilt() }
    }

    private func progress(at date: Date) -> CGFloat {
        guard let startDate else { return 0 }
        if reduceMotion { return 1 }
        return CGFloat(min(max(date.timeIntervalSince(startDate) / TicketTimeline.duration, 0), 1))
    }

    @ViewBuilder
    private func ticketScene(size: CGSize, progress p: CGFloat) -> some View {
        let w = size.width
        let h = size.height
        let unit = min(w, h)
        // 票根尺寸：宽按屏宽 68.75%，高按屏高 13% 封顶，宽高比 2.56。
        let rawTicketW = w * 0.6875
        let ticketH = min(rawTicketW / 2.56, h * 0.13)
        let ticketW = min(rawTicketW, ticketH * 2.56)

        // 顶部碟机（与光碟转场同一几何，不画托盘）。
        let bodyW = unit * 0.58
        let bodyH = unit * 0.065
        let bodyTop = h * 0.018
        let slotCenterY = bodyTop + bodyH * 0.5

        let startCenterY = slotCenterY - ticketW * 0.5
        let outCenterY = slotCenterY + ticketW * 0.5
        let landCenterY = h - 20 - ticketH * 0.5
        let bounceAmp = ticketH * 0.10
        let fallNorm = min(max((p - TicketTimeline.pOut) / (TicketTimeline.pFall - TicketTimeline.pOut), 0), 1)

        let cy: CGFloat = {
            if p < TicketTimeline.pOut {
                return lerp(startCenterY, outCenterY, easeOutCubic(p / TicketTimeline.pOut))
            } else if p < TicketTimeline.pFall {
                return lerp(outCenterY, landCenterY, pow(fallNorm, 1.7))
            } else if p < TicketTimeline.pBounce {
                let b = (p - TicketTimeline.pFall) / (TicketTimeline.pBounce - TicketTimeline.pFall)
                return landCenterY - bounceAmp * sin(b * .pi) * (1 - b * 0.5)
            }
            return landCenterY
        }()

        let tiltEnd = TicketTimeline.pFall + 0.05
        let rot: CGFloat = {
            if p < TicketTimeline.pOut { return 90 }
            if p < TicketTimeline.pFall {
                return 90 * (1 - easeOutCubic(fallNorm)) + tilt * 24 * fallNorm
            }
            if p < tiltEnd {
                return tilt * 24 * (1 - (p - TicketTimeline.pFall) / (tiltEnd - TicketTimeline.pFall))
            }
            return 0
        }()

        // 落地横向偏移冻结在落脚点，不滑回正中。
        let driftFactor: CGFloat = p < TicketTimeline.pOut ? 0 : fallNorm
        let maxDrift = (w - ticketW) * 0.5
        let driftX = min(max(w * 0.36 * tilt * driftFactor, -maxDrift), maxDrift)
        let ticketAlpha: CGFloat = p > TicketTimeline.pFade
            ? min(max(1 - (p - TicketTimeline.pFade) / (1 - TicketTimeline.pFade), 0), 1) : 1
        let machineAlpha: CGFloat = {
            if p < 0.03 { return p / 0.03 }
            if p < 0.30 { return 1 }
            return min(max(1 - (p - 0.30) / 0.10, 0), 1)
        }()

        ZStack(alignment: .topLeading) {
            DiscMachineBody(open: 1, slotWidth: ticketH * 1.02)
                .frame(width: bodyW, height: bodyH)
                .offset(x: (w - bodyW) * 0.5, y: bodyTop)
                .opacity(machineAlpha)

            // 票根只在入口缝中线以下可见，缝以上等于还在机器肚子里。
            FollowTicketCard(data: data)
                .frame(width: ticketW, height: ticketH)
                .rotationEffect(.degrees(rot))
                .offset(x: (w - ticketW) * 0.5 + driftX, y: cy - ticketH * 0.5)
                .opacity(ticketAlpha)
                .mask(alignment: .topLeading) {
                    Rectangle()
                        .frame(width: w, height: max(h - slotCenterY, 0))
                        .offset(y: slotCenterY)
                }
        }
        .frame(width: w, height: h, alignment: .topLeading)
    }

    private func startTilt() {
        #if os(iOS)
        guard motionManager.isAccelerometerAvailable else { return }
        motionManager.accelerometerUpdateInterval = 1.0 / 60.0
        motionManager.startAccelerometerUpdates(to: .main) { data, _ in
            guard let x = data?.acceleration.x else { return }
            // 抖动根源：原始加速度计含手抖高频噪声，60Hz 直驱
            // rotation/drift 使票根肉眼抖。低通滤波（α=0.12）+
            // 死区平滑，只保留缓慢倾斜趋势（Android 传感器同有滤波）。
            // 符号：iOS acceleration 是重力方向（右倾 x>0），与 Android
            // TYPE_ACCELEROMETER 符号相反，照搬 Android 的 -x 会左右反。
            // tilt>0 = 向右漂移落点 + 顺时针倾斜，与 driftX/rot 同号。
            let raw = min(max(CGFloat(x / 0.4), -1), 1)
            let filtered = tiltBox.value + (raw - tiltBox.value) * 0.12
            tiltBox.value = abs(filtered) < 0.02 ? 0 : filtered
            tilt = tiltBox.value
        }
        #endif
    }

    private func stopTilt() {
        #if os(iOS)
        motionManager.stopAccelerometerUpdates()
        #endif
    }

    private func hapticPulse() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.35)
        #endif
    }

    private func hapticLand() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.6)
        #endif
    }
}

/// 票面：海报 + 标题/简介/日期/双评分 + 撕线缺口 + 横向条形码，
/// 全部尺寸按票高比例（Android FollowTicketCard 同口径）。
private struct FollowTicketCard: View {
    let data: FollowTicketData

    var body: some View {
        GeometryReader { geometry in
            let h = geometry.size.height
            let base = ticketTint(data.tintColor)
            HStack(spacing: 0) {
                poster(height: h)
                Spacer().frame(width: h * 0.06)
                VStack(alignment: .leading, spacing: 0) {
                    Text(data.title)
                        .font(.system(size: h * 0.150, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer(minLength: h * 0.007)
                    if !data.description.isEmpty {
                        Text(data.description)
                            .font(.system(size: h * 0.090))
                            .lineSpacing(h * 0.014)
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(2)
                        Spacer(minLength: h * 0.007)
                    }
                    Text(data.dateText)
                        .font(.system(size: h * 0.100))
                        .foregroundStyle(.white.opacity(0.80))
                        .lineLimit(1)
                    Spacer(minLength: h * 0.007)
                    scoreBadges(height: h)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                Spacer().frame(width: h * 0.14)
                BarcodeArea(seed: data.title.hashValue)
                    .frame(width: h * 0.28)
                    .frame(maxHeight: .infinity)
            }
            .padding(.horizontal, h * 0.065)
            .padding(.vertical, h * 0.065)
            .frame(width: geometry.size.width, height: h)
            .background(
                LinearGradient(
                    stops: [
                        .init(color: base.brighter(0.10), location: 0),
                        .init(color: base, location: 0.55),
                        .init(color: base.dimmer(0.12), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            )
            .clipShape(TicketCardShape(corner: h * 0.10))
            .shadow(color: .black.opacity(0.35), radius: h * 0.10, y: h * 0.04)
        }
    }

    @ViewBuilder
    private func poster(height h: CGFloat) -> some View {
        ZStack {
            Color.black.opacity(0.35)
            if let url = data.posterURL {
                CachedAsyncImage(url: url) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    Color.clear
                }
            }
        }
        .frame(width: h * 0.55)
        .frame(maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: h * 0.05))
    }

    @ViewBuilder
    private func scoreBadges(height h: CGFloat) -> some View {
        HStack(spacing: h * 0.05) {
            badge(text: "豆", color: Color(hex: "00B51D"), rating: data.doubanRating, height: h)
            badge(text: "TMDB", color: Color(hex: "01B4E4"), rating: data.tmdbRating, height: h)
        }
    }

    @ViewBuilder
    private func badge(text: String, color: Color, rating: String?, height h: CGFloat) -> some View {
        HStack(spacing: h * 0.03) {
            Text(text)
                .font(.system(size: h * 0.075, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, h * 0.035)
                .frame(height: h * 0.115)
                .background(color, in: RoundedRectangle(cornerRadius: h * 0.02))
            if let rating, !rating.isEmpty {
                Text(rating)
                    .font(.system(size: h * 0.090))
                    .foregroundStyle(.white.opacity(0.92))
            }
        }
    }
}

/// 票根外形：圆角矩形 + 撕口上下半圆缺口 + 中间虚线掏空。
private struct TicketCardShape: Shape {
    var corner: CGFloat

    func path(in rect: CGRect) -> Path {
        let h = rect.height
        let tearX = rect.width - h * 0.415
        let r = h * 0.07
        var path = Path(roundedRect: rect, cornerRadius: corner)
        var holes = Path()
        holes.addEllipse(in: CGRect(x: tearX - r, y: -r, width: r * 2, height: r * 2))
        holes.addEllipse(in: CGRect(x: tearX - r, y: h - r, width: r * 2, height: r * 2))
        let dashW = h * 0.031
        let dashH = h * 0.035
        let dashGap = h * 0.045
        var y = h * 0.10
        let endY = h * 0.90
        while y < endY {
            holes.addRect(CGRect(x: tearX - dashW * 0.5, y: y,
                                 width: dashW, height: min(dashH, endY - y)))
            y += dashH + dashGap
        }
        path = path.subtracting(holes)
        return path
    }
}

/// 条形码：横向白条，宽度按种子固定（Android 同算法）。
private struct BarcodeArea: View {
    var seed: Int

    var body: some View {
        Canvas { context, size in
            var bars: [Int] = []
            var s = max(seed & 0x7FFFFFFF, 1)
            for _ in 0..<30 {
                s = (s &* 1103515245 &+ 12345) & 0x7FFFFFFF
                bars.append(1 + (s % 3))
            }
            let total = CGFloat(bars.reduce(0, +))
            let gap = size.height * 0.009
            let usable = size.height * 0.68 - gap * CGFloat(bars.count - 1)
            var y = size.height * 0.16
            for bar in bars {
                let barHeight = usable * (CGFloat(bar) / total)
                context.fill(
                    Path(CGRect(x: 0, y: y, width: size.width, height: barHeight)),
                    with: .color(.white.opacity(0.92))
                )
                y += barHeight + gap
            }
        }
    }
}

/// 移除提示：底部绿色折射真玻璃胶囊，升起停留落下共 1500ms
/// （Android FollowRemovedToast：0~0.14 升、0.86~1 落）。
struct FollowRemovedToast: View {
    let text: String
    let playToken: Int
    var onFinished: () -> Void

    @State private var startDate: Date?

    var body: some View {
        GeometryReader { geometry in
            TimelineView(.animation) { context in
                let p = progress(at: context.date)
                let rise: CGFloat = {
                    if p < 0.14 { return easeOutCubic(p / 0.14) }
                    if p <= 0.86 { return 1 }
                    return 1 - easeOutCubic((p - 0.86) / 0.14)
                }()
                VStack {
                    Spacer()
                    Text(text)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .frame(maxWidth: min(geometry.size.width - 32, 720))
                        .frame(height: 40)
                        .background { greenGlass }
                        .offset(y: 68 * (1 - rise))
                        .padding(.horizontal, 16)
                        .padding(.bottom, 20)
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .task(id: playToken) {
            startDate = Date()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            onFinished()
        }
    }

    private var greenGlass: some View {
        let green = Color(hex: "5FE3A1")
        return Capsule()
            .fill(.ultraThinMaterial)
            .overlay {
                Capsule().fill(
                    RadialGradient(
                        colors: [green.opacity(0.34), .clear],
                        center: UnitPoint(x: 0.18, y: -0.30),
                        startRadius: 0, endRadius: 220
                    )
                )
            }
            .overlay {
                Capsule().fill(
                    LinearGradient(colors: [.clear, green.opacity(0.14)],
                                   startPoint: .top, endPoint: .bottom)
                )
            }
            .overlay {
                Capsule().stroke(green.opacity(0.42), lineWidth: 1)
            }
            .environment(\.colorScheme, .dark)
    }

    private func progress(at date: Date) -> CGFloat {
        guard let startDate else { return 0 }
        return CGFloat(min(max(date.timeIntervalSince(startDate) / 1.5, 0), 1))
    }
}

// MARK: - 光碟进出场转场（对齐 YMBox Android DetailDiscTransition.kt）
//
// 进场 980ms：前 480ms 海报在屏中收成光碟（详情页同步放大 1→1.25、
// 黑底压下）；后段空托盘弹出（q 0~0.25）→ 光碟飞入托盘（0.25~0.50，
// 二次加速）→ 带碟托盘缩回机身（0.50~0.85）→ 碟机淡出（0.88~1）。
// 出场 430+210ms 倒放后段：托盘带碟滑出 → 光碟匀速落到交棒点，
// 随后详情页从光碟大小放大长开（200ms，见 DetailView reveal）。

enum DiscTransitionMode {
    case enter
    case exit
}

struct DetailDiscTransitionOverlay: View {
    /// 进/出场时长（详情页所有者计时与覆盖层共用，防两处漂移）。
    static let enterDuration: Double = 0.98
    static let exitDuration: Double = 0.72

    let posterURL: URL?
    let mode: DiscTransitionMode
    var onFinished: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 插入即起算：旧版 startDate 在 .task 里才置，首帧进场
    /// 进度返回 1（末帧黑屏无碟）；且完成只靠 .task sleep，
    /// 任务被取消（视图身份变动/重建）时 try? 吞掉取消错误
    /// 直接落到 onFinished，动画瞬间结束（真机入场整个没了）。
    /// 现完成计时归详情页所有者（DispatchQueue，不随覆盖层
    /// 身份取消），此处 sleep 仅作同口径兜底且取消不误报完成。
    @State private var startDate = Date()

    private var isExit: Bool { mode == .exit }
    private var duration: Double { isExit ? Self.exitDuration : Self.enterDuration }

    var body: some View {
        GeometryReader { geometry in
            TimelineView(.animation) { context in
                scene(size: geometry.size, progress: progress(at: context.date))
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .task {
            if reduceMotion {
                onFinished()
                return
            }
            do {
                try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            } catch {
                // 被取消（覆盖层移除/重建）不算播完，绝不提前
                // onFinished；所有者计时到点仍会正常收尾呈现。
                return
            }
            onFinished()
        }
    }

    /// 进场 p 0→1 线性（内部分段各自缓动）；出场整段
    /// smoothstep：旧两段线性在 430ms 处速度突变（托盘
    /// 突然变速）是出场不丝滑主因，现起步/落点都柔和，
    /// 交棒帧速度趋零，与放大段 easeOut 衔接无跳帧。
    private func progress(at date: Date) -> CGFloat {
        guard !reduceMotion else { return isExit ? 0 : 1 }
        let t = max(date.timeIntervalSince(startDate), 0)
        if isExit {
            let x = CGFloat(min(max(t / duration, 0), 1))
            return 1 - x * x * (3 - 2 * x)
        }
        return CGFloat(min(max(t / duration, 0), 1))
    }

    @ViewBuilder
    private func scene(size: CGSize, progress p: CGFloat) -> some View {
        let w = size.width
        let h = size.height
        let unit = min(w, h)
        let introFrac: CGFloat = 480.0 / 980.0
        let introT: CGFloat = isExit ? 1 : min(max(p / introFrac, 0), 1)
        let flyP: CGFloat = isExit ? p : min(max((p - introFrac) / (1 - introFrac), 0), 1)
        let introEase = introT * introT * (3 - 2 * introT)
        let q: CGFloat = isExit ? 0.20 + p * 0.80 : flyP

        let bodyW = unit * 0.58
        let bodyH = unit * 0.05
        let bodyTop = h * 0.022
        let stripBottom = bodyTop + bodyH
        let slotCenterY = bodyTop + bodyH * 0.5
        let trayW = unit * 0.40
        let trayH = unit * 0.34
        let slotW = trayW * 1.02
        let trayInsideY = stripBottom - trayH * 0.5
        let trayOutY = slotCenterY + trayH * 0.5
        let bodyX = (w - bodyW) * 0.5
        let trayX = (w - trayW) * 0.5

        let morph = min(max(q / 0.15, 0), 1)
        let exitFadeIn = min(max((1 - q) / 0.14, 0), 1)
        let machineAlpha: CGFloat = isExit
            ? exitFadeIn * min(max((q - 0.20) / 0.14, 0), 1)
            : min(max(q / 0.08, 0), 1) * (1 - min(max((q - 0.88) / 0.12, 0), 1))
        let trayOut: CGFloat = isExit
            ? min(max((1 - q) / 0.36, 0), 1) * min(max((q - 0.20) / 0.14, 0), 1)
            : min(max(q / 0.25, 0), 1) * (1 - min(max((q - 0.50) / 0.35, 0), 1))
        let trayCenterY = lerp(trayInsideY, trayOutY, trayOut)

        let discInCard = unit * 0.56
        let discInTray = unit * 0.36
        let fly: CGFloat = isExit
            ? min(max((q - 0.20) / 0.44, 0), 1)
            : min(max((q - 0.25) / 0.25, 0), 1)
        let flyEase = fly * fly * (3 - 2 * fly)
        let introStartSize = min(unit * 1.06, (h * 0.40 - slotCenterY) * 2)
        let baseSize = isExit ? discInCard : lerp(introStartSize, discInCard, introEase)
        let baseCenterY = isExit
            ? Self.handOverCenterY(width: w, height: h)
            : lerp(h * 0.40, h * 0.50, introEase)
        let discSize = lerp(baseSize, discInTray, fly)
        let discCenterY = lerp(baseCenterY, trayCenterY, flyEase)
        let discAlpha: CGFloat = isExit
            ? exitFadeIn
            : min(max((introT - 0.28) / 0.30, 0), 1)
                * (1 - min(max((q - 0.88) / 0.12, 0), 1))
        let baseAlpha: CGFloat = isExit ? 1 : min(max((introT - 0.34) / 0.50, 0), 1)
        let discCorner: CGFloat = isExit ? 50 : 50 * min(max((introT - 0.28) / 0.30, 0), 1)
        let dim = 0.94 * morph

        ZStack(alignment: .topLeading) {
            Color.black.opacity(baseAlpha)
            Color.black.opacity(dim)

            DiscMachineBody(open: trayOut, slotWidth: slotW)
                .frame(width: bodyW, height: bodyH)
                .offset(x: bodyX, y: bodyTop)
                .opacity(machineAlpha)

            // 托盘/光碟只从入口中线往下可见，越线部分等于钻进机身。
            ZStack(alignment: .topLeading) {
                DiscTray(glow: trayOut)
                    .frame(width: trayW, height: trayH)
                    .offset(x: trayX, y: trayCenterY - trayH * 0.5)
                    .opacity(machineAlpha)
                DiscCard(posterURL: posterURL, gloss: discCorner / 50)
                    .frame(width: discSize, height: discSize)
                    .clipShape(RoundedRectangle(cornerRadius: discSize * discCorner / 100))
                    .offset(x: (w - discSize) * 0.5, y: discCenterY - discSize * 0.5)
                    .opacity(discAlpha)
            }
            .frame(width: w, height: h, alignment: .topLeading)
            .mask(alignment: .topLeading) {
                Rectangle()
                    .frame(width: w, height: max(h - slotCenterY, 0))
                    .offset(y: slotCenterY)
            }
        }
        .frame(width: w, height: h, alignment: .topLeading)
    }

    /// 出场交棒点中心 Y（与 Android discHandOverCenterY 同公式）。
    static func handOverCenterY(width w: CGFloat, height h: CGFloat) -> CGFloat {
        let unit = min(w, h)
        let trayOutCenterY = h * 0.022 + unit * 0.05 * 0.5 + unit * 0.34 * 0.5
        return trayOutCenterY + unit * 0.45
    }

    static func handOverSize(width w: CGFloat, height h: CGFloat) -> CGFloat {
        min(w, h) * 0.56
    }
}

/// 出场交棒后段：光碟在详情页上放大变海报（只动光碟
/// 覆盖层，详情内容几何不动，不恢复整页 0.56 缩放跳动）。
struct DiscRevealOverlay: View {
    let posterURL: URL?
    let onFinished: () -> Void
    /// 插入即起算 + TimelineView 逐帧驱动：旧版 async 跳一
    /// runloop 再 withAnimation，交棒帧与放大首帧之间空一
    /// 拍且曲线与出场末速不接，放大跟不上详情内容。
    /// 现 420ms easeOutCubic，首帧即交棒几何，逐帧与详情
    /// 内容同事务呈现，不露底。
    @State private var startDate = Date()
    private let duration: Double = 0.42

    var body: some View {
        GeometryReader { geometry in
            TimelineView(.animation) { context in
                let raw = min(max(context.date.timeIntervalSince(startDate)
                    / duration, 0), 1)
                let progress = CGFloat(1 - pow(1 - raw, 3))
                let w = geometry.size.width
                let h = geometry.size.height
                let startSize = DetailDiscTransitionOverlay
                    .handOverSize(width: w, height: h)
                let startY = DetailDiscTransitionOverlay
                    .handOverCenterY(width: w, height: h)
                let size = startSize + (w - startSize) * progress
                let centerY = startY + (w * 0.75 - startY) * progress
                DiscCard(posterURL: posterURL, gloss: 1 - progress)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(
                        cornerRadius: size * 0.5 * (1 - progress)))
                    .position(x: w / 2, y: centerY)
                    .opacity(1 - progress * 0.75)
            }
        }
        .allowsHitTesting(false)
        .task {
            try? await Task.sleep(
                nanoseconds: UInt64((duration + 0.03) * 1_000_000_000))
            onFinished()
        }
    }
}

/// 光碟：封面 + 黑胶光泽 + 中心孔（Android DiscCard/DiscGloss 同规格）。
private struct DiscCard: View {
    let posterURL: URL?
    var gloss: CGFloat = 1

    var body: some View {
        ZStack {
            Color.black.opacity(0.65)
            if let posterURL {
                CachedAsyncImage(url: posterURL) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    Color.clear
                }
            }
            DiscGloss().opacity(gloss)
        }
    }
}

private struct DiscGloss: View {
    var body: some View {
        Canvas { context, size in
            let r = min(size.width, size.height) / 2
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            context.fill(
                Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)),
                with: .radialGradient(
                    Gradient(colors: [.clear, .black.opacity(0.58)]),
                    center: center, startRadius: 0, endRadius: r * 1.05
                )
            )
            for i in 1...4 {
                let ringR = r * CGFloat(i) / 5
                context.stroke(
                    Path(ellipseIn: CGRect(x: center.x - ringR, y: center.y - ringR,
                                           width: ringR * 2, height: ringR * 2)),
                    with: .color(.white.opacity(0.06)), lineWidth: 1.2
                )
            }
            var arc = Path()
            arc.addArc(center: center, radius: r * 0.96,
                       startAngle: .degrees(-70), endAngle: .degrees(20), clockwise: false)
            context.stroke(
                arc,
                with: .conicGradient(
                    Gradient(colors: [.white.opacity(0), .white.opacity(0.24), .white.opacity(0)]),
                    center: center, angle: .degrees(-70)
                ),
                style: StrokeStyle(lineWidth: r * 0.16)
            )
            let holeR = r * 0.11
            context.fill(
                Path(ellipseIn: CGRect(x: center.x - holeR, y: center.y - holeR,
                                       width: holeR * 2, height: holeR * 2)),
                with: .color(.black.opacity(0.88))
            )
            context.stroke(
                Path(ellipseIn: CGRect(x: center.x - holeR, y: center.y - holeR,
                                       width: holeR * 2, height: holeR * 2)),
                with: .color(.white.opacity(0.30)), lineWidth: 1.5
            )
        }
    }
}

/// 弹出托盘：面板 + 圆形托盘 + 中心转轴（Android DiscTray 同规格）。
private struct DiscTray: View {
    var glow: CGFloat

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            let radius = h * 0.10
            let panel = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: radius)
            context.fill(
                panel,
                with: .linearGradient(
                    Gradient(colors: [Color(hex: "3A3A40"), Color(hex: "141416")]),
                    startPoint: .zero, endPoint: CGPoint(x: 0, y: h)
                )
            )
            context.stroke(panel, with: .color(.white.opacity(0.14 + 0.08 * glow)), lineWidth: 1)

            let platterR = w * 0.40
            let cy = h * 0.50
            func circle(_ radius: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: w * 0.5 - radius, y: cy - radius,
                                       width: radius * 2, height: radius * 2))
            }
            context.fill(circle(platterR), with: .color(Color(hex: "0B0B0D")))
            context.stroke(circle(platterR), with: .color(.white.opacity(0.12)), lineWidth: 1)
            context.stroke(circle(platterR * 0.60), with: .color(.white.opacity(0.06)), lineWidth: 1)
            context.fill(circle(platterR * 0.16), with: .color(Color(hex: "26262B")))
            context.stroke(circle(platterR * 0.16), with: .color(.white.opacity(0.16)), lineWidth: 1)
        }
    }
}

/// 碟机机身：细长机身 + 入口缝（Android DiscMachineBody 同规格，
/// 票根与光碟转场共用）。
struct DiscMachineBody: View {
    var open: CGFloat
    var slotWidth: CGFloat

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            let radius = h * 0.28
            let body = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: radius)
            context.fill(
                body,
                with: .linearGradient(
                    Gradient(stops: [
                        .init(color: Color(hex: "43434A"), location: 0),
                        .init(color: Color(hex: "232327"), location: 0.45),
                        .init(color: Color(hex: "131315"), location: 1),
                    ]),
                    startPoint: .zero, endPoint: CGPoint(x: 0, y: h)
                )
            )
            context.stroke(body, with: .color(.white.opacity(0.16)), lineWidth: 1)

            let slotH = h * 0.38
            let slotRect = CGRect(x: (w - slotWidth) * 0.5, y: (h - slotH) * 0.5,
                                  width: slotWidth, height: slotH)
            let slot = Path(roundedRect: slotRect, cornerRadius: slotH * 0.5)
            context.fill(slot, with: .color(.black))
            context.stroke(slot, with: .color(.white.opacity(0.14 + 0.16 * open)), lineWidth: 1)
        }
    }
}

// MARK: - 共用小工具

private func lerp(_ start: CGFloat, _ stop: CGFloat, _ fraction: CGFloat) -> CGFloat {
    start + (stop - start) * min(max(fraction, 0), 1)
}

private func easeOutCubic(_ t: CGFloat) -> CGFloat {
    let x = min(max(t, 0), 1) - 1
    return 1 + x * x * x
}

/// 票根底色：海报主色（无海报/取色失败回退种子色）压暗保留色相
/// （Android ticketTint 同公式同色源）。
private func ticketTint(_ source: Color?) -> Color {
    guard let source, let rgb = source.rgbComponents else {
        return Color(red: 0.42, green: 0.29, blue: 0.27)
    }
    return Color(
        red: min(max(rgb.red * 0.58 + 0.06, 0.06), 1),
        green: min(max(rgb.green * 0.58 + 0.05, 0.05), 1),
        blue: min(max(rgb.blue * 0.58 + 0.05, 0.05), 1)
    )
}

extension Color {
    var rgbComponents: (red: CGFloat, green: CGFloat, blue: CGFloat)? {
        #if os(macOS)
        guard let rgb = NSColor(self).usingColorSpace(.sRGB) else { return nil }
        return (rgb.redComponent, rgb.greenComponent, rgb.blueComponent)
        #else
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        return (r, g, b)
        #endif
    }

    func brighter(_ amount: CGFloat) -> Color {
        guard let rgb = rgbComponents else { return self }
        return Color(red: min(rgb.red + amount, 1),
                     green: min(rgb.green + amount, 1),
                     blue: min(rgb.blue + amount, 1))
    }

    func dimmer(_ amount: CGFloat) -> Color {
        guard let rgb = rgbComponents else { return self }
        return Color(red: max(rgb.red * (1 - amount), 0),
                     green: max(rgb.green * (1 - amount), 0),
                     blue: max(rgb.blue * (1 - amount), 0))
    }
}
