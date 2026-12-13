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

// MARK: - 光碟进出场转场（Rex 录屏逐帧实测，2026-12-13）
//
// 实测录屏（720x1564@30fps，用户 2026-12-13 新发）：
// 入场（首页继续观看→播放器）2.53s 起、3.43s 光碟没入
// 槽口，共约 0.90s：0~0.24 页面放大+黑底渐入，圆碟以
// >屏宽直径在屏高 0.44 处出现；0.34 碟径 0.58x屏宽、
// 中心 0.44H；0.37~0.57 碟径 0.45→0.30x屏宽、中心
// 0.40H→0.14H 飞入顶部托盘（托盘宽 0.38x屏宽、顶
// 0.056H，碟径终 0.29x屏宽）；0.57~0.67 碟在托盘内
// 短暂停留；0.67~0.90 碟上滑没入槽口、托盘淡出。
// 出场（播放器→首页）7.40s 起、7.87s 海报全屏，共约
// 0.47s，明显快于入场：0.03 槽口出现，0.07~0.17 碟
// 从托盘下降（中心 0.13H→0.23H、碟径 0.28x屏宽），
// 0.20 起在 0.24H 处变形放大（不经屏中），0.23 宽
// 0.39x屏宽、0.27 宽 0.50x屏宽，0.47 全屏。缓动为
// 前快后慢（ease-out 长尾），无过冲回弹。
// 本实现适配详情页海报头进出：关键帧/时长/几何照实测，
// 单时钟 Catmull-Rom 样条保证速度连续；出场交棒点改
// 为实测变形点（0.24H 附近），reveal 覆盖层同钟预置。

enum DiscTransitionMode {
    case enter
    case exit
}

struct DetailDiscTransitionOverlay: View {
    /// 入场总时长（详情页所有者计时与覆盖层共用，防漂移）。
    static let enterDuration: Double = 0.98
    /// 出场在全屏 cover 内的时长：到点关 cover，reveal
    /// 覆盖层凭同一时钟继续后段（见 exitTotalDuration）。
    static let exitDuration: Double = 0.64
    /// 出场全程（推出→屏中交棒→放大成详情海报头）。
    static let exitTotalDuration: Double = 1.0
    /// 交棒时刻：光碟下降到变形点开始放大成海报头。
    static let handOverTime: Double = 0.64

    let posterURL: URL?
    let mode: DiscTransitionMode
    /// 详情海报头高（详情页按其容器口径传入，入场收碟起点
    /// 与出场放大终点与真海报头同几何；nil 时按屏高估算）。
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
            TimelineView(.animation) { context in
                if suspended {
                    Color.black
                } else {
                    scene(size: geometry.size,
                          time: max(context.date
                              .timeIntervalSince(effectiveStartDate), 0))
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

    // 不用 @ViewBuilder：本函数先算几何（let 无初值 + if/else
    // 赋值）再返回单个 ZStack，builder 变换下 some View 会被
    // 误推断成 AccessibilityRotorContent；普通函数 + 显式
    // return 让不透明类型只从返回表达式推断。
    private func scene(size: CGSize, time t: Double) -> some View {
        let w = size.width
        let h = size.height
        let unit = min(w, h)
        // 海报头几何与详情页同口径（0.71×屏高钳 460~700）；
        // 横屏时按竖屏目标算，交棒后旋转不改放大终点。
        let portraitH = max(w, h)
        let posterH = posterHeight
            ?? min(700, max(460, portraitH * 0.903 * 0.71))
        let posterCenterY = posterH * 0.5

        let bodyW = unit * 0.58
        let bodyH = unit * 0.05
        let bodyTop = h * 0.022
        let slotCenterY = bodyTop + bodyH * 0.5
        let trayW = unit * 0.40
        let trayH = unit * 0.34
        let slotW = trayW * 1.02
        let trayInsideY = bodyTop + bodyH - trayH * 0.5
        let trayOutY = slotCenterY + trayH * 0.5
        let bodyX = (w - bodyW) * 0.5
        let trayX = (w - trayW) * 0.5

        // 关键帧样条：碟宽/高/中心 Y 同钟连续，交棒不减速。
        let discW: CGFloat
        let discH: CGFloat
        let discCenterY: CGFloat
        let bgAlpha: CGFloat
        let discAlpha: CGFloat
        let cornerFrac: CGFloat
        let gloss: CGFloat
        let trayOut: CGFloat
        let machineAlpha: CGFloat
        // 全套回退 YMBox Android DetailDiscTransition 参数
        // （用户 2026-12-13：全部换回 YMBox 那套，慢慢修）：
        // 进场 980ms（前段 480ms 海报收碟、后段托盘时间轴
        // q 0→1），出场出碟段 430ms + 交棒段 210ms 两段
        // 线性倒放，交棒后详情放大 360ms（ReturnMs）。
        func clamp01(_ x: CGFloat) -> CGFloat { min(max(x, 0), 1) }
        let discInCard = unit * 0.56
        let discInTray = unit * 0.36
        if isExit {
            // p: 1→0.55（430ms）→0（210ms），q=0.20+p*0.80
            let p: CGFloat = t < 0.43
                ? 1 - 0.45 * CGFloat(t / 0.43)
                : max(0.55 - 0.55 * CGFloat((t - 0.43) / 0.21), 0)
            let q = 0.20 + p * 0.80
            let exitFadeIn = clamp01((1 - q) / 0.14)
            machineAlpha = exitFadeIn * clamp01((q - 0.20) / 0.14)
            trayOut = clamp01((1 - q) / 0.36) * clamp01((q - 0.20) / 0.14)
            let fly = clamp01((q - 0.20) / 0.44)
            let handOverY = trayOutY + unit * 0.45
            let trayCY = lerp(trayInsideY, trayOutY, trayOut)
            if t <= Self.handOverTime {
                discW = lerp(discInCard, discInTray, fly)
                discH = discW
                discCenterY = lerp(handOverY, trayCY, fly)
                bgAlpha = 1
                discAlpha = exitFadeIn
                cornerFrac = 0.5
                gloss = 1
            } else {
                // 交棒后放大成海报头（ReturnMs 360ms smoothstep）
                let r = segment(t, Self.handOverTime, Self.exitTotalDuration)
                discW = lerp(discInCard, w, r)
                discH = lerp(discInCard, posterH, r)
                discCenterY = lerp(handOverY, posterCenterY, r)
                bgAlpha = 1 - r
                discAlpha = 1 - segment(t, 0.88, Self.exitTotalDuration)
                cornerFrac = 0.5 * (1 - r)
                gloss = 1 - r
            }
        } else {
            let p = CGFloat(min(t / Self.enterDuration, 1))
            let introFrac: CGFloat = 480.0 / 980.0
            let introT = clamp01(p / introFrac)
            let flyP = clamp01((p - introFrac) / (1 - introFrac))
            let introEase = introT * introT * (3 - 2 * introT)
            let q = flyP
            machineAlpha = clamp01(q / 0.08)
                * (1 - clamp01((q - 0.88) / 0.12))
            trayOut = clamp01(q / 0.25)
                * (1 - clamp01((q - 0.50) / 0.35))
            let fly = clamp01((q - 0.25) / 0.25)
            let introStart = min(unit * 1.06, (h * 0.40 - slotCenterY) * 2)
            let baseSize = lerp(introStart, discInCard, introEase)
            let baseY = lerp(h * 0.40, h * 0.50, introEase)
            let trayCY = lerp(trayInsideY, trayOutY, trayOut)
            discW = lerp(baseSize, discInTray, fly)
            discH = discW
            discCenterY = lerp(baseY, trayCY, fly * fly)
            bgAlpha = clamp01((introT - 0.34) / 0.50)
            discAlpha = clamp01((introT - 0.28) / 0.30)
                * (1 - clamp01((q - 0.88) / 0.12))
            cornerFrac = 0.5 * clamp01((introT - 0.28) / 0.30)
            gloss = clamp01((introT - 0.28) / 0.30)
        }
        let trayCenterY = lerp(trayInsideY, trayOutY, trayOut)
        let cornerRadius = min(discW, discH) * cornerFrac

        return ZStack(alignment: .topLeading) {
            Color.black.opacity(bgAlpha)

            DiscTray(glow: trayOut)
                .frame(width: trayW, height: trayH)
                .offset(x: trayX, y: trayCenterY - trayH * 0.5)
                .opacity(machineAlpha)

            DiscCard(posterURL: posterURL, gloss: gloss)
                .frame(width: discW, height: discH)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                .offset(x: (w - discW) * 0.5, y: discCenterY - discH * 0.5)
                .opacity(discAlpha)

            // 机身画在光碟之上：托盘/光碟缩回时上沿被机身
            // 盖住即钻进入口，不再用 mask 硬切（旧 mask 在
            // 入场海报段还会切掉碟顶）。
            DiscMachineBody(open: trayOut, slotWidth: slotW)
                .frame(width: bodyW, height: bodyH)
                .offset(x: bodyX, y: bodyTop)
                .opacity(machineAlpha)
        }
        .frame(width: w, height: h, alignment: .topLeading)
    }

    /// smootherstep 分段：[a,b] 内 0→1，起止一二阶导数皆零。
    private func segment(_ t: Double, _ a: Double, _ b: Double) -> CGFloat {
        let x = min(max((t - a) / (b - a), 0), 1)
        return CGFloat(x * x * x * (x * (x * 6 - 15) + 10))
    }

    /// Catmull-Rom 速度的 Hermite 样条：穿过全部关键帧且
    /// 速度连续；首尾速度为零（起于静止、终于静止），
    /// 中间关键帧速度取相邻弦斜率均值，交棒不减速。
    private func spline(_ t: Double,
                        _ keys: [(Double, CGFloat)]) -> CGFloat {
        guard let first = keys.first, let last = keys.last else { return 0 }
        if t <= first.0 { return first.1 }
        if t >= last.0 { return last.1 }
        var i = 0
        while i < keys.count - 2, t > keys[i + 1].0 { i += 1 }
        let (t0, v0) = keys[i]
        let (t1, v1) = keys[i + 1]
        let dt = t1 - t0
        let m0: CGFloat = i == 0 ? 0
            : (v1 - keys[i - 1].1) / CGFloat(t1 - keys[i - 1].0)
        let m1: CGFloat = i == keys.count - 2 ? 0
            : (keys[i + 2].1 - v0) / CGFloat(keys[i + 2].0 - t0)
        let x = CGFloat((t - t0) / dt)
        let x2 = x * x
        let x3 = x2 * x
        return (2 * x3 - 3 * x2 + 1) * v0
            + (x3 - 2 * x2 + x) * CGFloat(dt) * m0
            + (-2 * x3 + 3 * x2) * v1
            + (x3 - x2) * CGFloat(dt) * m1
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
