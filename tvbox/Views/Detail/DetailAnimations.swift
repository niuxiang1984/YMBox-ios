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
        // 整层合成：Canvas 光泽/托盘/机身逐帧重绘合并到
        // 一次 GPU 合成，减少离屏与重排，保帧率丝滑。
        .compositingGroup()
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

// MARK: - 光碟进出场转场（逐项重搬 YMBox Android
// DetailDiscTransition.kt + DetailScreen.kt reveal 段）
//
// 进场 980ms 线性一条时间轴：前段 480ms 海报 smoothstep
// 收成屏中光碟（中心 0.40H→0.50H、碟径 introStart→0.56u、
// 圆角/光泽在 introT 0.28→0.58 长出、黑底 0.34→0.84 压下），
// 后段 q 0→1：0→0.25 空托盘弹出、0.25→0.50 光碟飞入托盘
// （中心 fly² 加速、碟径线性 0.56u→0.36u）、0.50→0.85 带碟
// 托盘缩回、0.88→1 碟机与光碟淡出。另有 dim 黑层
// 0.94×(q/0.15) 叠在 baseAlpha 黑层之上（Android 两层）。
// 出场倒放后段：p 1→0.55 用 430ms、0.55→0 用 210ms 均线性，
// q=0.20+p×0.80；托盘带碟弹出（q 1→0.64，fly 恒 1 光碟躺
// 托盘里）、q 0.64→0.20 光碟线性落到交棒点（托盘弹出中心
// +0.45u、碟径 0.56u），同时空托盘收回、碟机淡出。
// 交棒后 reveal 200ms CubicBezier(0.18,0.92,0.22,1)：窗口
// 宽 disc→屏宽、高度 disc→屏高（t^0.62 略快）、中心交棒点
// →屏中、圆角 50%→20%（前 35%）→0；光碟覆盖层 40ms 线性
// 淡出与之交叉：窗口本身就是详情页本体（进场前捕获的
// 整屏快照等比放大、顶部对齐），黑底上放大到整屏，
// 不是露出底下预置的详情页（用户 2026-12-13 澄清）。
// 图层与裁剪照 Android：机身在最底层，托盘/光碟只在入口
// 缝中线以下可见（越线裁掉=钻进机身），reveal 段不裁。
// Android 的 ReturnMs=360 在其源码中已无引用（死常量），
// 上一版误用它做 360ms smootherstep 放大到海报头，已废弃。
// 进场详情页本体 1→1.25 放大（480ms FastOutSlowIn）在
// Android 调用方 DetailScreen，iOS 调用方尚无此段，
// 本文件只动光碟覆盖层，差异在交付说明中单列。

enum DiscTransitionMode {
    case enter
    case exit
}

struct DetailDiscTransitionOverlay: View {
    /// 入场总时长 EnterMs（详情页所有者计时与覆盖层共用）。
    static let enterDuration: Double = 1.25
    /// 出场在全屏 cover 内的时长 DiscExitOutMs+DiscExitTailMs：
    /// 到点关 cover，reveal 覆盖层凭同一时钟继续后段。
    static let exitDuration: Double = 0.82
    /// 出场全程：出碟 820ms + 交棒后放大 650ms。已是
    /// 120fps 上限、加不了帧，拉长放大段等于每帧位移
    /// 更小（550→650 约降 15% 速度），卡帧感减轻；
    /// 治本仍是减每帧重活（见 scene 内 reveal/不可见层）。
    static let exitTotalDuration: Double = 1.47
    /// 交棒时刻：光碟落到交棒点、reveal 开始。
    static let handOverTime: Double = 0.82

    let posterURL: URL?
    let mode: DiscTransitionMode
    /// 详情页本体快照（进场前捕获）：出场 reveal 窗口
    /// 本身就是详情页，黑底上窗口放大成详情页本体，
    /// 不是露出底下预置的详情页（用户 2026-12-13 澄清）。
    var detailSnapshot: PlatformImage?
    /// 调用方兼容保留：reveal 已按 Android 长到整屏，
    /// 不再以海报头高为放大终点，本参数不再参与几何。
    var posterHeight: CGFloat?
    /// 共享时钟起点：出场 cover 内覆盖层与详情页 reveal
    /// 覆盖层传同一 startDate，两处几何逐帧一致。入场传
    /// nil 用自身插入时刻（@State 持久，父视图重渲染
    /// 重建本结构体不会重置时钟）。
    var startDate: Date?
    /// reveal 预置在 cover 之下期间挂起绘制（只占位黑底，
    /// 不与 cover 内覆盖层双份逐帧 Canvas）；关 cover 后
    /// 按共享时钟直接落在当前几何。
    var suspended: Bool = false
    /// 本实例播完回调的时刻（reveal 实例传 exitTotalDuration，
    /// cover 内实例默认 exitDuration，入场默认 enterDuration）。
    var finishAfter: Double?
    var onFinished: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var ownStartDate = Date()
    private var effectiveStartDate: Date { startDate ?? ownStartDate }

    private var isExit: Bool { mode == .exit }
    private var duration: Double {
        finishAfter ?? (isExit ? Self.exitDuration : Self.enterDuration)
    }

    /// 反向旋转补偿角（度）：出场点返回同帧请求恢复竖屏、
    /// 入场黑底全满后请求横屏，系统约 0.4s 旋转动画把整窗
    /// 转角插值；逐帧读 presentation transform 的转角并
    /// 反向施加到覆盖层，净转角恒 0，碟机不跟着转屏
    /// （Rex 入场黑屏约 0.7s 藏旋转，录屏 2026-12-14）。
    /// 转角载体可能是 window 也可能是 root VC view（随
    /// 系统版本），两处都读、取转角大者，不叠加防双倍
    /// 补偿。仅 iPhone 生效，iPad 保持方向转角恒 0。
    /// 取不到时回 0，淡入盖住最初几帧。
    private var counterRotationDegrees: Double {
        #if os(iOS)
        guard UIDevice.current.userInterfaceIdiom == .phone,
              let scene = UIApplication.shared.connectedScenes
                  .compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.keyWindow else { return 0 }
        func angle(of layer: CALayer?) -> Double {
            guard let transform = layer?.presentation()?.transform
            else { return 0 }
            return atan2(Double(transform.m12),
                         Double(transform.m11)) * 180 / .pi
        }
        let windowAngle = angle(of: window.layer)
        let rootAngle = angle(of: window.rootViewController?.view.layer)
        let systemAngle = abs(windowAngle) >= abs(rootAngle)
            ? windowAngle : rootAngle
        // 只补偿旋转动画量级（≤90°）；异常大角不跟。
        guard abs(systemAngle) <= 90.5 else { return 0 }
        return -systemAngle
        #else
        return 0
        #endif
    }

    var body: some View {
        GeometryReader { geometry in
            // suspended 期间暂停时钟：旧版仍逐帧重建黑底，
            // 与 cover 内覆盖层双份抢帧。出场全程纯黑底
            // （用户 2026-12-13：中间过程底色一直黑屏，
            // 底下不预置详情页），不透明黑层铺满全屏。
            TimelineView(.animation(minimumInterval: 1.0 / 120.0,
                                    paused: suspended)) { context in
                if suspended {
                    Color.black
                } else {
                    ZStack {
                        // 不旋转的黑底垫层：反向补偿旋转时
                        // scene 黑底四角扫动不露下层。入场
                        // 前段详情页形变可见不垫黑，黑底全满
                        // （约 0.55s 后）才垫并开始转横屏。
                        let elapsed = max(context.date
                            .timeIntervalSince(effectiveStartDate), 0)
                        if isExit || elapsed > 0.55 {
                            Color.black
                        }
                        scene(size: geometry.size, time: elapsed)
                            // 反向旋转补偿：系统转屏动画期间
                            // 整窗 presentation transform 带转角，
                            // 覆盖层反向转回，碟机视觉上静止
                            // 竖屏几何（对齐 Rex），零黑屏等待。
                            // 稳态转角 0，无副作用。
                            .rotationEffect(.degrees(counterRotationDegrees))
                    }
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .task {
            if reduceMotion {
                onFinished()
                return
            }
            // 已流逝部分扣除：reveal 实例虽与出场同时插入，
            // 若插入稍晚也按共享时钟的剩余时长收尾。
            let remaining = duration - Date().timeIntervalSince(effectiveStartDate)
            do {
                try await Task.sleep(
                    nanoseconds: UInt64(max(remaining, 0) * 1_000_000_000))
            } catch {
                // 被取消（覆盖层移除/重建）不算播完，绝不提前
                // onFinished；所有者计时到点仍会正常收尾。
                return
            }
            onFinished()
        }
    }

    // 不用 @ViewBuilder：本函数先算几何再返回单个 ZStack，
    // builder 变换下 some View 会被误推断成
    // AccessibilityRotorContent；普通函数 + 显式 return
    // 让不透明类型只从返回表达式推断。
    private func scene(size: CGSize, time t: Double) -> some View {
        let sizeW = size.width
        let sizeH = size.height
        // 出场在横屏 cover 内起播、交棒时关 cover 回竖屏详情：
        // Android 是先转回竖屏再放倒放动画，整段竖屏几何。
        // iPhone 横屏时按竖屏参考尺寸算几何（短边/长边互换），
        // 关 cover 前后逐帧同位，不跳位；iPad/竖屏用实际尺寸。
        #if os(iOS)
        // 入场同理：黑底全满后已请求横屏，覆盖层后段在
        // 横屏几何里仍按竖屏参考尺寸绘制，播放器挂载时
        // 方向已落定，不再竖转横露旋转。
        let phoneLandscape = sizeW > sizeH
            && UIDevice.current.userInterfaceIdiom == .phone
        #else
        let phoneLandscape = false
        #endif
        let refW = phoneLandscape ? sizeH : sizeW
        let refH = phoneLandscape ? sizeW : sizeH
        let unit = min(refW, refH)
        // 出场全程按竖屏参考几何绘制并居中于实际屏：横屏
        // cover 与竖屏详情两层同几何，不旋转成方块歪斜、
        // 不双层错位拼接（用户录屏 2026-12-13）。
        let w = refW
        let h = refH

        // 机身/托盘几何（Android 同式）：机身顶部细长条，
        // 托盘顶端停在入口缝竖向中线。
        let bodyW = unit * 0.58
        let bodyH = unit * 0.05
        let bodyTop = refH * 0.022
        let slotCenterY = bodyTop + bodyH * 0.5
        let trayW = unit * 0.40
        let trayH = unit * 0.34
        let slotW = trayW * 1.02
        let trayInsideY = bodyTop + bodyH - trayH * 0.5
        let trayOutY = slotCenterY + trayH * 0.5
        let bodyX = (w - bodyW) * 0.5
        let trayX = (w - trayW) * 0.5

        func clamp01(_ x: CGFloat) -> CGFloat { min(max(x, 0), 1) }

        // 一条时间轴，进/出严格互逆（Android 同式逐项）：
        // 进场 p 线性 0→1（980ms），前段 introT、后段 q=flyP；
        // 出场 p 两段线性 1→0.55（430ms）→0（210ms），
        // q=0.20+p×0.80，introT 恒 1。
        let p: CGFloat
        if isExit {
            let seg1 = Self.exitDuration * 0.43 / 0.64
            let seg2 = Self.exitDuration - seg1
            p = t < seg1
                ? 1 - 0.45 * CGFloat(t / seg1)
                : max(0.55 - 0.55 * CGFloat((t - seg1) / seg2), 0)
        } else {
            p = CGFloat(min(t / Self.enterDuration, 1))
        }
        let introFrac: CGFloat = 480.0 / 980.0
        let introT = isExit ? 1 : clamp01(p / introFrac)
        let flyP = isExit ? p : clamp01((p - introFrac) / (1 - introFrac))
        let introEase = introT * introT * (3 - 2 * introT)
        let q = isExit ? 0.20 + p * 0.80 : flyP

        let morph = clamp01(q / 0.15)
        let exitFadeIn = clamp01((1 - q) / 0.14)
        let machineAlpha = isExit
            ? exitFadeIn * clamp01((q - 0.20) / 0.14)
            : clamp01(q / 0.08) * (1 - clamp01((q - 0.88) / 0.12))
        let trayOut = isExit
            ? clamp01((1 - q) / 0.36) * clamp01((q - 0.20) / 0.14)
            : clamp01(q / 0.25) * (1 - clamp01((q - 0.50) / 0.35))
        // 出场编舞（用户 2026-12-13）：碟机顶部出现→托盘
        // 光碟出来→光碟下飞交棒点（托盘退回碟机消失）→
        // 光碟放大成详情页；全程黑屏只有动画。
        let exitMachineAlpha = isExit
            ? clamp01(CGFloat(t / 0.08))
                * (1 - clamp01(CGFloat((t - 0.45) / 0.15)))
            : machineAlpha
        let exitTrayOut = isExit
            ? clamp01(CGFloat((t - 0.05) / 0.20))
                * (1 - clamp01(CGFloat((t - 0.40) / 0.18)))
            : trayOut
        let trayCenterY = lerp(trayInsideY, trayOutY, exitTrayOut)

        let discInCard = unit * 0.56
        let discInTray = unit * 0.36
        let fly = isExit
            ? clamp01((q - 0.20) / 0.44)
            : clamp01((q - 0.25) / 0.25)
        // 进场飞入中心二次加速；出场线性落交棒点（到位带速度）。
        let flyEase = isExit ? fly : fly * fly
        let handOverY = trayOutY + unit * 0.45
        let introStart = min(unit * 1.06, (refH * 0.40 - slotCenterY) * 2)
        let baseSize = isExit ? discInCard
            : lerp(introStart, discInCard, introEase)
        let baseCenterY = isExit ? handOverY
            : lerp(refH * 0.40, refH * 0.50, introEase)

        var discW = lerp(baseSize, discInTray, fly)
        var discH = discW
        var discCenterY = lerp(baseCenterY, trayCenterY, flyEase)
        var discAlpha = isExit
            ? clamp01(CGFloat(t / 0.15))
            : clamp01((introT - 0.28) / 0.30)
                * (1 - clamp01((q - 0.88) / 0.12))
        var baseAlpha: CGFloat = isExit
            ? 1 : clamp01((introT - 0.34) / 0.50)
        var dimAlpha = 0.94 * morph
        // Android 圆角百分比取整（RoundedCornerShape percent
        // 传 Int）：进场 0→50 整数步进，出场恒 50。
        let cornerPercent = isExit
            ? 50 : Int(50 * clamp01((introT - 0.28) / 0.30))
        var cornerRadius = min(discW, discH) * CGFloat(cornerPercent) / 100
        var gloss = CGFloat(cornerPercent) / 50
        var revealWindowTop: CGFloat = 0
        let revealing = isExit && t > Self.handOverTime
        if revealing {
            // 交棒后 reveal（Android DetailScreen 同式）：
            // 200ms CubicBezier(0.18,0.92,0.22,1) 起手带速度、
            // 尾巴极短；窗口长到整屏，圆角 50→20→0 两段。
            let raw = min(max((t - Self.handOverTime) / (Self.exitTotalDuration - Self.handOverTime), 0), 1)
            let r = cubicBezierY(raw, 0.18, 0.92, 0.22, 1)
            discW = discInCard + (w - discInCard) * r
            discH = discInCard + (h - discInCard) * r
            // 窗口顶边单调上移至 0、铺满停住：旧版中心与高
            // 不同步插值，快照内容随窗口下移飞出屏幕。
            let windowTop = (handOverY - discInCard * 0.5) * (1 - r)
            revealWindowTop = windowTop
            discCenterY = windowTop + discH * 0.5
            let k1 = clamp01(r / 0.35)
            let k2 = clamp01((r - 0.35) / 0.65)
            let corner = (50 - 30 * k1) * (1 - k2)
            cornerRadius = corner / 100 * min(discW, discH)
            // 窗口本身就是详情页本体（快照等比放大，见下）：
            // 光碟 40ms 淡出与详情窗口交叉，窗口外纯黑，
            // 不是露出底下预置的详情页（用户 2026-12-13）。
            // 无快照时才保留海报窗口兜底。
            gloss = 1 - clamp01(CGFloat((t - Self.handOverTime) / 0.04))
            discAlpha = detailSnapshot == nil ? 1 : gloss
            baseAlpha = 1
            dimAlpha = 0
        }

        // 两层黑合并为一层等效 alpha，少一层全屏合成。
        let blackAlpha = isExit ? 1
            : 1 - (1 - baseAlpha) * (1 - dimAlpha)
        return ZStack(alignment: .topLeading) {
            // 黑底铺满实际屏幕（横屏 cover 内竖屏参考几何
            // 居中时两侧也不露播放器），全程纯黑只有动画。
            Color.black.opacity(blackAlpha)
                .frame(width: size.width, height: size.height)
                .offset(x: -(size.width - w) * 0.5,
                        y: -(size.height - h) * 0.5)

            // 机身画在最底层：托盘压在它上面，像从机身中间
            // 的胶囊口进出（Android 图层序）。
            // alpha 归零后整层不挂：旧版 reveal 全程三层
            // drawingGroup 以 opacity 0 陪跑逐帧合成，出场
            // 独有、进场没有，是出场卡帧来源之一。
            if exitMachineAlpha > 0.001 {
                DiscMachineBody(open: 1, slotWidth: slotW)
                    .equatable()
                    .drawingGroup()
                    .frame(width: bodyW, height: bodyH)
                    .offset(x: bodyX, y: bodyTop)
                    .opacity(exitMachineAlpha)
            }

            // 托盘/光碟只从入口中线往下可见：越线裁掉，
            // 等于钻进机身内部；reveal 段窗口长满整屏不裁。
            ZStack(alignment: .topLeading) {
                if exitMachineAlpha > 0.001 {
                    DiscTray(glow: 1)
                        .equatable()
                        .drawingGroup()
                        .frame(width: trayW, height: trayH)
                        .offset(x: trayX, y: trayCenterY - trayH * 0.5)
                        .opacity(exitMachineAlpha)
                }

                // 光碟按交棒径固定尺寸栅格化一次，逐帧只做
                // GPU scale/offset 变换：旧版每帧改 frame，
                // 海报图逐帧重采样+光泽 Canvas 逐帧重绘，
                // 进出场掉帧。圆角按基准径换算后随 scale 缩放。
                // 基准径取本段最大碟径（进场海报径/出场交棒径），
                // 栅格不放大糊图；光泽单独栅格、opacity 在组外，
                // 淡入淡出不触发重栅格。
                // 光碟淡出后整层不挂（reveal 40ms 后即归零，
                // 旧版陪跑整个放大段逐帧合成大栅格）。
                if discAlpha > 0.001 {
                    let discBase = isExit ? max(discInCard, w) : introStart
                    ZStack {
                        DiscCard(posterURL: posterURL, gloss: 0)
                            .equatable()
                            .drawingGroup()
                        if gloss > 0.001 {
                            DiscGloss()
                                .equatable()
                                .drawingGroup()
                                .opacity(gloss)
                        }
                    }
                    .frame(width: discBase, height: discBase)
                    .clipShape(RoundedRectangle(
                        cornerRadius: cornerRadius
                            * discBase / max(min(discW, discH), 1)))
                    .scaleEffect(x: discW / discBase,
                                 y: discH / discBase)
                    .offset(x: (w - discBase) * 0.5,
                            y: discCenterY - discBase * 0.5)
                    .opacity(discAlpha)
                }

                // reveal 窗口本身 = 详情页本体：整屏快照
                // 等比缩放（scale=窗口宽/屏宽，顶部对齐，
                // 不非等比拉伸变形），窗口圆角裁剪，黑底上
                // 放大到整屏即详情页，终帧真页同位接管。
                if revealing, let detailSnapshot {
                    // 快照固定 w×h 尺寸、逐帧只改 transform：
                    // 旧版外框 frame(discW×discH)+clip 每帧变
                    // 尺寸，整屏 @2x 大图逐帧重排版+重采样+
                    // 蒙版重绘，进场无快照故流畅、出场卡。
                    // 窗口裁剪在未缩放坐标里算（高/圆角除以
                    // scale），scale+offset 由 GPU 合成。
                    let s = max(discW / w, 0.01)
                    Group {
                        #if os(macOS)
                        Image(nsImage: detailSnapshot).resizable().interpolation(.medium)
                        #else
                        Image(uiImage: detailSnapshot).resizable().interpolation(.medium)
                        #endif
                    }
                    .frame(width: w, height: h)
                    .clipShape(RevealWindowShape(
                        height: discH / s,
                        radius: cornerRadius / s))
                    .scaleEffect(s, anchor: .topLeading)
                    .offset(x: (w - discW) * 0.5,
                            y: revealWindowTop)
                    .opacity(clamp01(CGFloat(
                        (t - Self.handOverTime) / 0.04)))
                }
            }
            // 裁剪改 clipped 容器（旧版全屏 mask 逐帧合成）：
            // 容器只占入口中线以下，内层反向偏移保持绝对坐标；
            // reveal 段 slot 归零即整屏不裁。
            .frame(width: w, height: h, alignment: .topLeading)
            .offset(y: revealing ? 0 : -slotCenterY)
            .frame(width: w,
                   height: revealing ? h : max(h - slotCenterY, 0),
                   alignment: .topLeading)
            .clipped()
            .offset(y: revealing ? 0 : slotCenterY)
        }
        .frame(width: w, height: h, alignment: .topLeading)
        .offset(x: (size.width - w) * 0.5,
                y: (size.height - h) * 0.5)
    }

    /// CubicBezierEasing 求值：给定 x 解贝塞尔参数再取 y
    /// （Android reveal 的 CubicBezier(0.18,0.92,0.22,1)）。
    private func cubicBezierY(_ x: Double, _ x1: Double, _ y1: Double,
                              _ x2: Double, _ y2: Double) -> CGFloat {
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        var lo = 0.0
        var hi = 1.0
        var u = x
        for _ in 0..<24 {
            let v = 1 - u
            let bx = 3 * v * v * u * x1 + 3 * v * u * u * x2 + u * u * u
            if abs(bx - x) < 0.0001 { break }
            if bx < x { lo = u } else { hi = u }
            u = (lo + hi) * 0.5
        }
        let v = 1 - u
        return CGFloat(3 * v * v * u * y1 + 3 * v * u * u * y2 + u * u * u)
    }
}

/// reveal 窗口裁剪（未缩放坐标）：宽占满、高度/圆角
/// 由调用方按 scale 换算，逐帧只变两个 CGFloat。
private struct RevealWindowShape: Shape {
    var height: CGFloat
    var radius: CGFloat

    func path(in rect: CGRect) -> Path {
        let h = min(max(height, 0), rect.height)
        return Path(roundedRect: CGRect(x: 0, y: 0,
                                        width: rect.width, height: h),
                    cornerRadius: min(max(radius, 0), h * 0.5))
    }
}

/// 光碟：封面 + 黑胶光泽 + 中心孔（Android DiscCard/DiscGloss 同规格）。
/// Equatable：TimelineView 120fps 重建场景时等值跳过 body，
/// 不逐帧重查海报缓存/重绘 Canvas。
private struct DiscCard: View, Equatable {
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

private struct DiscGloss: View, Equatable {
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
                    center: center, angle: .degrees(0)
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
private struct DiscTray: View, Equatable {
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
struct DiscMachineBody: View, Equatable {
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
