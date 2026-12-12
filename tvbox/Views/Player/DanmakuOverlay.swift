import SwiftUI

/// 弹幕渲染层：滚动弹幕按播放时间定位（暂停即冻结、拖动即跳位），
/// 顶部/底部弹幕居中停留。轨道贪心分配，溢出丢弃防糊屏。
/// 设置（透明度/字号/速度/行数）读 HawkConfig 弹幕键，与设置页同键。
struct DanmakuOverlay: View {
    let items: [DanmakuItem]
    /// 当前播放时间（秒）。
    let currentTime: Double
    let isPlaying: Bool

    @AppStorage(HawkConfig.DANMAKU_ALPHA) private var alpha = 1.0
    @AppStorage(HawkConfig.DANMAKU_SIZE) private var sizeScale = 0.8
    @AppStorage(HawkConfig.DANMAKU_SPEED) private var speed = 1.5
    @AppStorage(HawkConfig.DANMAKU_MAX_LINE) private var maxLine = 3

    /// 轨道分配缓存：items/尺寸/设置变化时重算，避免逐帧贪心。
    @State private var lanes: [Int: Int] = [:]
    @State private var laneKey = ""

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            let fontSize = Self.fontSize(height: height, scale: sizeScale)
            let speedPx = max(width, 1) / 12 * max(speed, 0.2)
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isPlaying)) { _ in
                ZStack(alignment: .topLeading) {
                    ForEach(activeItems(width: width, speedPx: speedPx), id: \.item.id) { entry in
                        Text(entry.item.text)
                            .font(.system(size: fontSize, weight: .semibold))
                            .foregroundStyle(color(of: entry.item).opacity(alpha))
                            .shadow(color: .black.opacity(0.75), radius: 1, x: 0, y: 1)
                            .lineLimit(1)
                            .fixedSize()
                            .offset(x: entry.x, y: entry.y(fontSize: fontSize, height: height))
                    }
                }
                .frame(width: width, height: height, alignment: .topLeading)
            }
            .onAppear { recomputeLanes(width: width, fontSize: fontSize, speedPx: speedPx) }
            .onChange(of: items.count) { _, _ in
                recomputeLanes(width: width, fontSize: fontSize, speedPx: speedPx)
            }
            .onChange(of: width) { _, _ in
                recomputeLanes(width: width, fontSize: fontSize, speedPx: speedPx)
            }
            .onChange(of: maxLine) { _, _ in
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
        guard let rgb = item.colorRGB else { return .white }
        return Color(
            red: Double((rgb >> 16) & 0xFF) / 255,
            green: Double((rgb >> 8) & 0xFF) / 255,
            blue: Double(rgb & 0xFF) / 255)
    }

    private struct ActiveEntry {
        let item: DanmakuItem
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

    private func activeItems(width: CGFloat, speedPx: CGFloat) -> [ActiveEntry] {
        guard !items.isEmpty, width > 0 else { return [] }
        let traverse = Double(width + 600) / Double(speedPx)
        let windowStart = currentTime - max(traverse, 4)
        // items 已按时间排序，二分找窗口起点。
        var low = 0
        var high = items.count
        while low < high {
            let mid = (low + high) / 2
            if items[mid].time < windowStart { low = mid + 1 } else { high = mid }
        }
        var result: [ActiveEntry] = []
        var index = low
        while index < items.count, items[index].time <= currentTime {
            let item = items[index]
            index += 1
            guard let lane = lanes[item.id], lane >= 0 else { continue }
            if item.mode == 4 || item.mode == 5 {
                guard currentTime - item.time <= 4 else { continue }
                let textWidth = estimatedWidth(item.text, fontSize: 18)
                result.append(ActiveEntry(
                    item: item, x: max((width - textWidth) / 2, 0),
                    lane: lane, isFixed: true))
            } else {
                let x = width - CGFloat(currentTime - item.time) * speedPx
                guard x > -estimatedWidth(item.text, fontSize: 18) - 40 else { continue }
                result.append(ActiveEntry(item: item, x: x, lane: lane, isFixed: false))
            }
            if result.count >= 120 { break }
        }
        return result
    }

    private func estimatedWidth(_ text: String, fontSize: CGFloat) -> CGFloat {
        CGFloat(text.count) * fontSize * 0.95
    }

    /// 贪心分轨：同轨上一条完全入屏（尾部离开右边缘）后才放下一条。
    private func recomputeLanes(width: CGFloat, fontSize: CGFloat, speedPx: CGFloat) {
        let key = "\(items.count)|\(Int(width))|\(maxLine)|\(speed)"
        guard key != laneKey, width > 0 else { return }
        laneKey = key
        let lineCount = min(max(maxLine, 1), 15)
        var laneFreeAt = [Double](repeating: -Double.infinity, count: lineCount)
        var fixedFreeAt = [Double](repeating: -Double.infinity, count: 4)
        var assigned: [Int: Int] = [:]
        assigned.reserveCapacity(items.count)
        for item in items {
            if item.mode == 4 || item.mode == 5 {
                if let lane = fixedFreeAt.firstIndex(where: { $0 <= item.time }) {
                    fixedFreeAt[lane] = item.time + 4
                    assigned[item.id] = lane
                } else {
                    assigned[item.id] = -1
                }
                continue
            }
            let textWidth = estimatedWidth(item.text, fontSize: fontSize)
            let enterDuration = Double(textWidth + 24) / Double(max(speedPx, 1))
            if let lane = laneFreeAt.firstIndex(where: { $0 <= item.time }) {
                laneFreeAt[lane] = item.time + enterDuration
                assigned[item.id] = lane
            } else {
                assigned[item.id] = -1
            }
        }
        lanes = assigned
    }
}
