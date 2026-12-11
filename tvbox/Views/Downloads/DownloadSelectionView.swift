import SwiftUI

/// 下载选集弹窗（对齐 Android 形态）：线路 chip / 4 列网格 / 状态行 /
/// 全选 / 开始下载。逻辑复用现有 `OfflineDownloadManager.enqueue`，
/// 线路可在弹窗内切换（不改变详情页当前播放线路）。
struct DownloadSelectionView: View {
    let info: VodInfo
    let flag: String
    let selectedIndex: Int
    @ObservedObject var manager: OfflineDownloadManager
    /// 详情页整页 primary（海报取色）；默认种子色。
    var primary: Color = AppTheme.primary

    @Environment(\.dismiss) private var dismiss
    @State private var chosenFlag: String = ""
    @State private var selected: Set<Int> = []
    @State private var notice: String?
    @State private var added = false

    init(info: VodInfo, flag: String, selectedIndex: Int,
         manager: OfflineDownloadManager, primary: Color = AppTheme.primary) {
        self.info = info
        self.flag = flag
        self.selectedIndex = selectedIndex
        self._manager = ObservedObject(wrappedValue: manager)
        self.primary = primary
        // 首帧即有线路/选中集，避免 onAppear 前网格闪空。
        let initialFlag = info.playFlags.contains(flag) ? flag : (info.playFlags.first ?? flag)
        self._chosenFlag = State(initialValue: initialFlag)
        let count = info.playUrlMap[initialFlag]?.count ?? 0
        self._selected = State(initialValue: (0..<count).contains(selectedIndex) ? [selectedIndex] : [])
    }

    private var episodes: [VodInfo.Episode] { info.playUrlMap[chosenFlag] ?? [] }
    private var flags: [String] { info.playFlags }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("下载")
                    .font(.system(size: 18, weight: .semibold))
                Text(info.name)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }

            if flags.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(flags, id: \.self) { line in
                            let isChosen = line == chosenFlag
                            Button {
                                chosenFlag = line
                                // 切线路后默认选中同序号集（越界则第一集）。
                                let fallback = episodes.indices.contains(selectedIndex) ? selectedIndex : 0
                                selected = episodes.isEmpty ? [] : [min(fallback, episodes.count - 1)]
                            } label: {
                                Text(line)
                                    .font(.system(size: 14, weight: isChosen ? .semibold : .medium))
                                    .foregroundStyle(isChosen ? Color.white : Color.primary.opacity(0.8))
                                    .padding(.horizontal, 14)
                                    .frame(height: 36)
                                    .background(isChosen ? primary : Color.clear, in: Capsule())
                                    .overlay(
                                        Capsule().strokeBorder(
                                            isChosen ? Color.clear : Color.primary.opacity(0.28),
                                            lineWidth: 1
                                        )
                                    )
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isChosen ? [.isSelected] : [])
                        }
                    }
                }
            }

            ScrollView(showsIndicators: false) {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4),
                    spacing: 8
                ) {
                    ForEach(Array(episodes.enumerated()), id: \.offset) { index, episode in
                        let isSelected = selected.contains(index)
                        Button {
                            if isSelected {
                                selected.remove(index)
                            } else {
                                selected.insert(index)
                            }
                        } label: {
                            Text(episode.name)
                                .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? Color.white : Color.primary)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                                .background(
                                    isSelected ? primary : Color.primary.opacity(0.05),
                                    in: RoundedRectangle(cornerRadius: 12)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12)
                                        .strokeBorder(
                                            isSelected ? Color.clear : Color.primary.opacity(0.12),
                                            lineWidth: 0.5
                                        )
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                    }
                }
                .padding(.vertical, 2)
            }

            // 状态行：已选/总集数 + 支持范围说明。
            HStack(spacing: 8) {
                Text("已选 \(selected.count) / 共 \(episodes.count) 集")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("支持直链与普通点播 M3U8")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 12) {
                Button(selected.count == episodes.count && !episodes.isEmpty ? "取消全选" : "全选") {
                    selected = selected.count == episodes.count ? [] : Set(episodes.indices)
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.primary)
                .padding(.horizontal, 18)
                .frame(height: 44)
                .glassCapsule()
                .buttonStyle(.plain)
                .disabled(episodes.isEmpty)

                Button {
                    enqueue()
                } label: {
                    Text(selected.isEmpty ? "开始下载" : "开始下载 \(selected.count) 集")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(primary, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(selected.isEmpty)
                .opacity(selected.isEmpty ? 0.45 : 1)
            }
        }
        .padding(16)
        #if os(iOS)
        .presentationDetents([.fraction(0.65), .large])
        .presentationDragIndicator(.visible)
        #else
        .frame(minWidth: 480, idealWidth: 560, minHeight: 420, idealHeight: 520)
        #endif
        .onAppear {
            if chosenFlag.isEmpty {
                chosenFlag = flags.contains(flag) ? flag : (flags.first ?? flag)
            }
            if episodes.indices.contains(selectedIndex) {
                selected = [selectedIndex]
            }
        }
        .alert(added ? "已加入下载管理" : "无法添加下载", isPresented: Binding(
            get: { notice != nil }, set: { if !$0 { notice = nil; if added { dismiss() } } }
        )) {
            Button("好") { notice = nil; if added { dismiss() } }
        } message: { Text(notice ?? "") }
    }

    private func enqueue() {
        guard let source = ApiConfig.shared.getSource(key: info.sourceKey) else {
            notice = OfflineDownloadError.sourceUnavailable.localizedDescription
            return
        }
        do {
            let requested = selected.sorted().filter { episodes.indices.contains($0) }.map { episodes[$0] }
            try manager.enqueue(info: info, episodes: requested, flag: chosenFlag, source: source, configURL: ApiConfig.shared.configUrl)
            added = true
            notice = "可在下载管理中查看进度、暂停或继续，已完成的内容可直接离线播放。"
        } catch { notice = OfflineDownloadError.message(for: error) }
    }
}
