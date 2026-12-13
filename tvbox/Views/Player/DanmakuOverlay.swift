import SwiftUI

/// 弹幕渲染层：滚动弹幕按播放时间定位（暂停即冻结、拖动即跳位），
/// 顶部/底部弹幕居中停留。轨道贪心分配，溢出丢弃防糊屏。
/// 设置（透明度/字号/速度/行数/随机颜色/花式/图标）读 HawkConfig
/// 弹幕键，与设置页、播放器弹幕设置弹窗同键同步。
/// 速度口径对齐 Android：speed 为时长因子（超慢 2.4/慢 1.8/
/// 适中 1.5/快 1.0），值越大越慢；默认 1.5 时与旧版同速。
struct DanmakuOverlay: View {
    let items: [DanmakuItem]
    /// 当前播放时间（秒）。
    let currentTime: Double
    let isPlaying: Bool

    @AppStorage(HawkConfig.DANMAKU_ALPHA) private var alpha = 1.0
    @AppStorage(HawkConfig.DANMAKU_SIZE) private var sizeScale = 0.8
    @AppStorage(HawkConfig.DANMAKU_SPEED) private var speed = 1.5
    @AppStorage(HawkConfig.DANMAKU_MAX_LINE) private var maxLine = 3
    @AppStorage(HawkConfig.DANMAKU_RANDOM_COLOR) private var randomColor = false
    @AppStorage(HawkConfig.DANMAKU_FANCY) private var fancy = true
    @AppStorage(HawkConfig.DANMAKU_ICON) private var icon = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 轨道分配缓存：items/尺寸/设置变化时重算，避免逐帧贪心。
    @State private var lanes: [Int: Int] = [:]
    @State private var layouts: [Int: DanmakuLayout] = [:]
    @State private var laneKey = ""
    /// 时间插值锚点：currentTime 上层低频更新（约 0.5s），
    /// 直接定位表现为弹幕一顿一顿；TimelineView 内按
    /// 墙钟插值到 60fps 平滑滚动，锚点随 currentTime 校准。
    @State private var anchorTime: Double = 0
    @State private var anchorDate = Date()

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            let fontSize = Self.fontSize(height: height, scale: sizeScale)
            // 默认 1.5 与旧版 width/12*1.5 同速；因子越大越慢（Android 口径）。
            let speedPx = max(width, 1) / 8 * CGFloat(1.5 / max(speed, 0.2))
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isPlaying)) { context in
                let effectiveTime = isPlaying
                    ? anchorTime + context.date.timeIntervalSince(anchorDate)
                    : currentTime
                ZStack(alignment: .topLeading) {
                    ForEach(activeItems(width: width, fontSize: fontSize,
                                        speedPx: speedPx, at: effectiveTime),
                            id: \.item.id) { entry in
                        DanmakuItemView(
                            item: entry.item,
                            layout: entry.layout,
                            textColor: color(of: entry.item),
                            alpha: min(max(alpha, 0.1), 1),
                            elapsed: effectiveTime - entry.item.time,
                            reduceMotion: reduceMotion)
                        .drawingGroup()
                        .offset(x: entry.x,
                                y: entry.y(fontSize: fontSize, height: height)
                                    - entry.layout.extraTop)
                    }
                }
                .frame(width: width, height: height, alignment: .topLeading)
            }
            .onAppear {
                anchorTime = currentTime
                anchorDate = Date()
                recomputeLanes(width: width, fontSize: fontSize, speedPx: speedPx)
            }
            .onChange(of: currentTime) { _, newValue in
                // 偏差超 0.35s（拖动/校准）才重锚，避免每帧跳。
                let predicted = anchorTime + Date().timeIntervalSince(anchorDate)
                if abs(newValue - predicted) > 0.35 || !isPlaying {
                    anchorTime = newValue
                    anchorDate = Date()
                }
            }
            .onChange(of: items) { _, _ in
                recomputeLanes(width: width, fontSize: fontSize, speedPx: speedPx)
            }
            .onChange(of: width) { _, _ in
                recomputeLanes(width: width, fontSize: fontSize, speedPx: speedPx)
            }
            .onChange(of: maxLine) { _, _ in
                recomputeLanes(width: width, fontSize: fontSize, speedPx: speedPx)
            }
            .onChange(of: fancy) { _, _ in
                recomputeLanes(width: width, fontSize: fontSize, speedPx: speedPx)
            }
            .onChange(of: icon) { _, _ in
                recomputeLanes(width: width, fontSize: fontSize, speedPx: speedPx)
            }
            .onChange(of: sizeScale) { _, _ in
                recomputeLanes(width: width, fontSize: fontSize, speedPx: speedPx)
            }
            .onChange(of: speed) { _, _ in
                recomputeLanes(width: width, fontSize: fontSize, speedPx: speedPx)
            }
        }
        .allowsHitTesting(false)
        .clipped()
    }

    private static func fontSize(height: CGFloat, scale: Double) -> CGFloat {
        min(24, max(13, height * 0.052)) * CGFloat(min(max(scale, 0.6), 2.0)) / 0.8
    }

    private func color(of item: DanmakuItem) -> Color {
        if randomColor {
            return DanmakuFancy.randomColor(text: item.text, time: item.time)
        }
        guard let rgb = item.colorRGB else { return .white }
        return Color(
            red: Double((rgb >> 16) & 0xFF) / 255,
            green: Double((rgb >> 8) & 0xFF) / 255,
            blue: Double(rgb & 0xFF) / 255)
    }

    private struct ActiveEntry {
        let item: DanmakuItem
        let layout: DanmakuLayout
        let x: CGFloat
        let lane: Int
        let isFixed: Bool

        func y(fontSize: CGFloat, height: CGFloat) -> CGFloat {
            let lineHeight = fontSize * 1.35
            if isFixed {
                return item.mode == 4
                    ? height - lineHeight * CGFloat(lane + 1) - 8
                    : 8 + lineHeight * CGFloat(lane)
            }
            return 6 + lineHeight * CGFloat(lane)
        }
    }

    private func activeItems(width: CGFloat, fontSize: CGFloat,
                             speedPx: CGFloat, at now: Double) -> [ActiveEntry] {
        guard !items.isEmpty, width > 0 else { return [] }
        let traverse = Double(width + 1200) / Double(speedPx)
        let windowStart = now - max(traverse, 4)
        // items 已按时间排序，二分找窗口起点。
        var low = 0
        var high = items.count
        while low < high {
            let mid = (low + high) / 2
            if items[mid].time < windowStart { low = mid + 1 } else { high = mid }
        }
        var result: [ActiveEntry] = []
        var index = low
        while index < items.count, items[index].time <= now {
            let item = items[index]
            index += 1
            guard let lane = lanes[item.id], lane >= 0 else { continue }
            guard let layout = layouts[item.id] else { continue }
            if item.mode == 4 || item.mode == 5 {
                guard now - item.time <= 4 else { continue }
                result.append(ActiveEntry(
                    item: item, layout: layout,
                    x: max((width - layout.spanWidth) / 2, 0),
                    lane: lane, isFixed: true))
            } else {
                let x = width - CGFloat(now - item.time) * speedPx
                guard x > -layout.spanWidth - 40 else { continue }
                result.append(ActiveEntry(
                    item: item, layout: layout, x: x,
                    lane: lane, isFixed: false))
            }
            if result.count >= 60 { break }
        }
        return result
    }

    /// 贪心分轨：同轨上一条完全入屏（尾部离开右边缘）后才放下一条，
    /// 跨度含图标与装饰额外宽。
    private func recomputeLanes(width: CGFloat, fontSize: CGFloat, speedPx: CGFloat) {
        // 指纹含首尾时间与中段文本：切集后条数相同也不能复用旧轨道。
        let fingerprint = items.isEmpty ? "empty"
            : "\(items.count)|\(items.first?.time ?? 0)|\(items.last?.time ?? 0)"
                + "|\(items[items.count / 2].text.hashValue)"
        let key = "\(fingerprint)|\(Int(width))|\(maxLine)|\(speed)|\(fancy)|\(icon)|\(sizeScale)"
        guard key != laneKey, width > 0 else { return }
        laneKey = key
        let lineCount = min(max(maxLine, 1), 15)
        var laneFreeAt = [Double](repeating: -Double.infinity, count: lineCount)
        var fixedFreeAt = [Double](repeating: -Double.infinity, count: 4)
        var assigned: [Int: Int] = [:]
        assigned.reserveCapacity(items.count)
        var measured: [Int: DanmakuLayout] = [:]
        measured.reserveCapacity(items.count)
        for item in items {
            measured[item.id] = DanmakuLayout.measure(
                item: item, fontSize: fontSize, fancy: fancy, icon: icon)
            if item.mode == 4 || item.mode == 5 {
                if let lane = fixedFreeAt.firstIndex(where: { $0 <= item.time }) {
                    fixedFreeAt[lane] = item.time + 4
                    assigned[item.id] = lane
                } else {
                    assigned[item.id] = -1
                }
                continue
            }
            let layout = measured[item.id]!
            let enterDuration = Double(layout.spanWidth + 24) / Double(max(speedPx, 1))
            if let lane = laneFreeAt.firstIndex(where: { $0 <= item.time }) {
                laneFreeAt[lane] = item.time + enterDuration
                assigned[item.id] = lane
            } else {
                assigned[item.id] = -1
            }
        }
        lanes = assigned
        layouts = measured
    }
}
