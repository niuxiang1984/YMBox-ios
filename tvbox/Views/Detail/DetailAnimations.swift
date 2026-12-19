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
/// 加速度计是设备坐标（x 向右、y 向机身顶部），票根漂移要的是
/// 屏幕横轴分量，必须按界面方向映射：竖屏取 x、倒竖屏取 -x、
/// 横屏左（机身顶部朝屏幕右）取 y、横屏右（机身顶部朝屏幕左）
/// 取 -y。旧版恒取 x，横屏时重力几乎全落在设备 x 轴（约 ±1），
/// 票根不随左右倾斜、恒往一侧跑满（iPad 横屏恒往左）。
enum TicketGravityMath {
    static func screenHorizontalComponent(
        x: Double, y: Double, orientation: UIInterfaceOrientation
    ) -> Double {
        switch orientation {
        case .landscapeLeft: return y
        case .landscapeRight: return -y
        case .portraitUpsideDown: return -x
        default: return x
        }
    }
}

private final class TiltFilterBox {
    /// 低通滤波内部值（不经死区截断，保持连续）。
    var value: CGFloat = 0
    /// 本轮动画起点：落地后冻结倾斜输入用。
    var startDate: Date?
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

        // 落地横向偏移冻结在落脚点，不滑回正中。driftFactor 落地后
        // 恒为 1，真正冻结靠 startTilt 落地时刻停更 tilt——否则
        // driftX 仍被 60Hz 加速度计（含落地触觉震动）实时驱动，
        // 票根落地后左右快速抖动。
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
        tiltBox.value = 0
        tiltBox.startDate = Date()
        tilt = 0
        guard motionManager.isAccelerometerAvailable else { return }
        motionManager.accelerometerUpdateInterval = 1.0 / 60.0
        motionManager.startAccelerometerUpdates(to: .main) { data, _ in
            guard let acceleration = data?.acceleration else { return }
            // 落地（pFall）起冻结倾斜输入：driftX/rot 不再被手抖与
            // 落地触觉震动驱动，票根停在落脚点；rot 的衰减公式
            // 乘冻结 tilt 仍平滑回正。stopTilt 在动画结束才停传感器，
            // 不在这里停，避免与 task 时序耦合。
            if let start = tiltBox.startDate,
               Date().timeIntervalSince(start)
                   >= TicketTimeline.duration * Double(TicketTimeline.pFall) {
                return
            }
            // 抖动根源：原始加速度计含手抖高频噪声，60Hz 直驱
            // rotation/drift 使票根肉眼抖。低通滤波（α=0.12）+
            // 死区平滑，只保留缓慢倾斜趋势（Android 传感器同有滤波）。
            // 符号：iOS acceleration 是重力方向，与 Android
            // TYPE_ACCELEROMETER 符号相反，照搬 Android 的 -x 会左右反。
            // 先按界面方向把设备坐标映射到屏幕横轴（横屏取 ±y，
            // 见 TicketGravityMath），tilt>0 = 屏幕右侧低、向右漂移
            // 落点 + 顺时针倾斜，与 driftX/rot 同号；竖屏映射为 x，
            // 手机口径不变。每采样现读方向，动画中转屏也跟随。
            let scenes = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
            let orientation = (scenes.first {
                $0.activationState == .foregroundActive
            } ?? scenes.first)?.interfaceOrientation ?? .portrait
            let horizontal = TicketGravityMath.screenHorizontalComponent(
                x: acceleration.x, y: acceleration.y,
                orientation: orientation)
            let raw = min(max(CGFloat(horizontal / 0.4), -1), 1)
            let filtered = tiltBox.value + (raw - tiltBox.value) * 0.12
            tiltBox.value = filtered
            // 平滑死区：旧版 abs<0.02 直接归零，滤波值在阈值附近
            // 来回穿越时 tilt 在 0 与 ±0.02 间跳变，driftX 每跳
            // 约 0.36×屏宽×0.02≈2.8pt，放大左右抖动。改成超出
            // 死区的部分线性映射，输出连续、满量程仍为 ±1。
            let magnitude = max(abs(filtered) - 0.02, 0) / 0.98
            tilt = filtered < 0 ? -magnitude : magnitude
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
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.5)
        #endif
    }

    private func hapticLand() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.8)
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
    /// 出场在全屏 cover 内的时长：碟机出来到交棒点，
    /// 用户 2026-12-19 由 0.47 秒缩到 0.27 秒，出碟
    /// 两段按比例压缩、交棒点几何不变。到点关 cover，
    /// reveal 覆盖层凭同一时钟继续后段。
    static let exitDuration: Double = 0.27
    /// 出场全程：出碟 0.27 秒 + 交棒后 reveal 0.26 秒
    /// （reveal 不变，用户 2026-12-19）。
    static let exitTotalDuration: Double = 0.53
    /// 交棒时刻：光碟落到交棒点、reveal 开始。
    static let handOverTime: Double = 0.27

    let posterURL: URL?
    let mode: DiscTransitionMode
    /// 详情页本体快照（进场前捕获）：出场 reveal 窗口
    /// 本身就是详情页，黑底上窗口放大成详情页本体，
    /// 不是露出底下预置的详情页（用户 2026-12-13 澄清）。
    var detailSnapshot: PlatformImage?
    /// 海报头高：出场交棒 morph 的终点矩形高（封面
    /// 原地长成详情大海报，不向下长满整屏飞走）。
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

    var body: some View {
        GeometryReader { geometry in
            #if os(iOS)
            // Rex 原生路线（2026-12-17）：UIKit+CALayer
            // 预渲染纹理+CA 关键帧，合成器逐帧，主线程
            // 不再逐帧重建 SwiftUI 场景。suspended 时原生层
            // 暂停在首帧黑底并预组装（出场转屏等待期间
            // 并行备好，落定起播无首帧卡）。
            DiscNativeTransitionView(
                posterURL: posterURL,
                mode: mode,
                detailSnapshot: detailSnapshot,
                posterHeight: posterHeight,
                startDate: effectiveStartDate,
                suspended: suspended,
                duration: duration
            )
            .frame(width: geometry.size.width,
                   height: geometry.size.height)
            #else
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
                    }
                }
            }
            #endif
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
        // 出碟编舞写死时刻按 0.47 秒原轴标定，et 把真实
        // t 映回原轴，出碟段缩到 0.27 秒时各段等比压缩、
        // 交棒帧几何与原版逐项一致（用户 2026-12-19）。
        let et = isExit ? t * (0.47 / Self.exitDuration) : t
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
        // 时序（2026-12-15 逐帧录屏修正回弹+用户编舞）：
        // 托盘弹出 0.05–0.25 带碟出来；光碟 0.30 起离开
        // 托盘下移到交棒点并放大（0.30–0.68），这段时间
        // 托盘同时回收进碟机（0.30–0.68 同步），碟机
        // 随托盘回收消失（0.45–0.68 淡出，托盘收完时
        // 碟机正好不见）。旧版托盘退回时光碟 fly 仍为
        // 1、中心绑托盘中心，光碟被吸回碟机缩小再放大，
        // 逐帧可见先回弹再放大；现光碟锚点脱离后固定，
        // 托盘同步回收拽不回去。
        let exitMachineAlpha = isExit
            ? clamp01(CGFloat(et / 0.06))
                * (1 - clamp01(CGFloat((et - 0.31) / 0.16)))
            : machineAlpha
        let exitTrayOut = isExit
            ? clamp01(CGFloat((et - 0.04) / 0.16))
                * (1 - clamp01(CGFloat((et - 0.20) / 0.27)))
            : trayOut
        let trayCenterY = lerp(trayInsideY, trayOutY, exitTrayOut)

        let discInCard = unit * 0.56
        let discInTray = unit * 0.36
        let fly = isExit
            ? 1 - clamp01(CGFloat((et - 0.20) / 0.27))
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
        // 出场光碟锚点：弹出段（t<0.25）绑托盘实时中心
        // 随托盘钻出，脱离前（0.25–0.30）锚点切到托盘
        // 弹出位固定，之后托盘退回不许把已脱离的光碟
        // 往回拽（回弹根源）。
        let exitAnchorY = lerp(
            trayOutY, trayCenterY,
            clamp01(CGFloat((0.20 - et) / 0.04)))
        var discCenterY = isExit
            ? lerp(baseCenterY, exitAnchorY, flyEase)
            : lerp(baseCenterY, trayCenterY, flyEase)
        var discAlpha = isExit
            ? clamp01(CGFloat(et / 0.12))
            : clamp01((introT - 0.28) / 0.30)
                * (1 - clamp01((q - 0.88) / 0.12))
        var baseAlpha: CGFloat = isExit
            ? 1 : clamp01((introT - 0.34) / 0.50)
        var dimAlpha = 0.94 * morph
        // Android 圆角百分比取整（RoundedCornerShape percent
        // 传 Int）：进场 0→50 整数步进，出场恒 50。
        // 圆角平滑 morph（旧版整数步进+光泽随圆角淡入，
        // 进场封面先亮矩形再变暗碟，两层感+白边，
        // 用户 2026-12-15 逐帧）。光泽恒定，不随 morph 变。
        let cornerPercent: CGFloat = isExit
            ? 50 : 50 * clamp01((introT - 0.28) / 0.30)
        var cornerRadius = min(discW, discH) * cornerPercent / 100
        var gloss: CGFloat = 1
        var revealWindowTop: CGFloat = 0
        var revealBodyAlpha: CGFloat = 0
        let revealing = isExit && t > Self.handOverTime
        if revealing {
            // 交棒点原地 morph（用户 2026-12-15 提醒）：
            // 光碟封面不下移飞走——窗口只长到详情大海报
            // 矩形（宽=屏宽、高=海报头高、顶边单调上移
            // 至 0 钉死），不再向下长满整屏把封面带走；
            // 详情页本体快照整屏钉死在下层、末段只淡入
            // 不位移，终帧与真详情同位瞬时接管。
            let raw = min(max((t - Self.handOverTime) / (Self.exitTotalDuration - Self.handOverTime), 0), 1)
            let r = cubicBezierY(raw, 0.18, 0.92, 0.22, 1)
            let targetPosterH = min(
                max(posterHeight ?? min(700, max(460, h * 0.71)), 1), h)
            discW = discInCard + (w - discInCard) * r
            discH = discInCard + (targetPosterH - discInCard) * r
            let windowTop = (handOverY - discInCard * 0.5) * (1 - r)
            revealWindowTop = windowTop
            discCenterY = windowTop + discH * 0.5
            let k1 = clamp01(r / 0.35)
            let k2 = clamp01((r - 0.35) / 0.65)
            let corner = (50 - 30 * k1) * (1 - k2)
            cornerRadius = corner / 100 * min(discW, discH)
            // 光泽先退，封面本体留到 morph 末段才与快照
            // 海报交叉淡出：交棒全程看得见封面原地变成
            // 大海报，不在交棒瞬间消失/下飞。无快照时
            // 封面留到终帧兜底。
            gloss = 1 - clamp01(CGFloat((t - Self.handOverTime) / 0.04))
            discAlpha = detailSnapshot == nil
                ? 1 : 1 - clamp01((r - 0.70) / 0.30)
            // 本体快照末段淡入（只改 opacity、几何钉死），
            // 黑底同步退场，终帧快照=真详情同位。
            revealBodyAlpha = detailSnapshot == nil
                ? 0 : clamp01((r - 0.55) / 0.30)
            baseAlpha = 1 - revealBodyAlpha
            dimAlpha = 0
        }

        // 两层黑合并为一层等效 alpha，少一层全屏合成。
        // reveal 末段黑底随本体快照淡入退场（baseAlpha 已含）。
        let blackAlpha = isExit ? baseAlpha
            : 1 - (1 - baseAlpha) * (1 - dimAlpha)
        return ZStack(alignment: .topLeading) {
            // 黑底铺满实际屏幕（横屏 cover 内竖屏参考几何
            // 居中时两侧也不露播放器），全程纯黑只有动画。
            Color.black.opacity(blackAlpha)
                .frame(width: size.width, height: size.height)
                .offset(x: -(size.width - w) * 0.5,
                        y: -(size.height - h) * 0.5)

            // 详情页本体快照整屏钉死（几何永不位移）：
            // reveal 末段只淡入，封面在它上层原地 morph
            // 成大海报，终帧与真详情同位接管，不下移飞走。
            if revealing, revealBodyAlpha > 0.001,
               let detailSnapshot {
                Group {
                    #if os(macOS)
                    Image(nsImage: detailSnapshot).resizable().interpolation(.medium)
                    #else
                    Image(uiImage: detailSnapshot).resizable().interpolation(.medium)
                    #endif
                }
                .frame(width: w, height: h)
                .opacity(revealBodyAlpha)
            }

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

                // reveal 窗口 = 大海报矩形：快照等比缩放
                // （scale=窗口宽/屏宽，顶部对齐），只露海报
                // 区与光碟封面同窗口交叉；本体整屏快照在
                // 下层钉死淡入，终帧真页同位接管。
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
                    // 与光碟封面同窗口交叉：封面 morph 末段
                    // 淡出、快照海报同步淡入，几何完全重合，
                    // 交棒不跳位不下飞。
                    .opacity(1 - discAlpha)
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

/// 出场交棒后真详情页放大（对齐 YMBox DetailScreen
/// exitReveal）：整页等比缩放（scaleX==scaleY，锚点
/// 屏中、纵向偏移交棒点→屏中），外面圆角窗口从光碟
/// 圆长到整屏裁切，alpha 前 12% 淡入与光碟封面交叉。
/// 放大的是真页本体，不是快照（用户 2026-12-15）。
struct DiscRevealModifier: AnimatableModifier {
    var progress: CGFloat
    var active: Bool
    var size: CGSize

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        if !active {
            content
        } else {
            let t = min(max(progress, 0), 1)
            let w = max(size.width, 1)
            let h = max(size.height, 1)
            let unit = min(w, h)
            let disc = unit * 0.56
            let handOverY = h * 0.022 + unit * 0.025
                + unit * 0.17 + unit * 0.45
            // 纯 transform reveal：整页等比缩放+位移+
            // 圆角裁剪，全 GPU 合成不重排版。旧版自定义
            // 窗口 shape 与缩放坐标系不一致，放大到最大
            // 时下移一截再弹回顶部对齐，且逐帧裁剪整页
            // 掉帧、三次录屏帧数不一（用户 2026-12-15
            // 三段视频）。终点 scale=1/offset=0/圆角=0，
            // 四角天然对齐。
            let winW = disc + (w - disc) * t
            content
                .clipShape(RoundedRectangle(
                    cornerRadius: (1 - t) * w * 0.5,
                    style: .continuous))
                .scaleEffect(winW / w, anchor: .center)
                .offset(y: (handOverY - h * 0.5) * (1 - t))
                .opacity(min(max(t / 0.12, 0), 1))
        }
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
            // 不再压暗封面：碟上海报偏暗会衬出外圈亮圈
            // （用户 2026-12-15），亮度与详情海报一致。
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
                    Gradient(colors: [.clear, .black.opacity(0.18)]),
                    center: center, startRadius: 0, endRadius: r * 1.05
                )
            )
            for i in 1...4 {
                let ringR = r * CGFloat(i) / 5
                context.stroke(
                    Path(ellipseIn: CGRect(x: center.x - ringR, y: center.y - ringR,
                                           width: ringR * 2, height: ringR * 2)),
                    with: .color(.white.opacity(0.03)), lineWidth: 1.2
                )
            }
            var arc = Path()
            arc.addArc(center: center, radius: r * 0.96,
                       startAngle: .degrees(-70), endAngle: .degrees(20), clockwise: false)
            context.stroke(
                arc,
                with: .conicGradient(
                    Gradient(colors: [.white.opacity(0), .white.opacity(0.10), .white.opacity(0)]),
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
