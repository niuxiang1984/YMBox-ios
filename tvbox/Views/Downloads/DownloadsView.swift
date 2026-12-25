import SwiftUI

struct DownloadsView: View {
    @ObservedObject var manager: OfflineDownloadManager
    /// 记录页内嵌时标题由记录页左上角大标题承担（多选计数除外）。
    var embeddedInRecords = false
    @Environment(\.recordsSegmentActive) private var segmentActive
    @State private var pendingRemoval: OfflineDownload?
    @State private var errorMessage: String?
    /// 批量删除多选态。
    @State private var selecting = false
    @State private var selection: Set<UUID> = []
    @State private var confirmBatchRemoval = false
    /// 点行/点播放按钮要播的那集（程序化导航，不用行内
    /// NavigationLink：行 onTapGesture 会吞掉 link 的点击，
    /// 只剩长按能触发——用户 2026-12-20 真机报）。
    @State private var playingItem: OfflineDownload?

    var body: some View {
        Group {
            if manager.downloads.isEmpty {
                ContentUnavailableView("还没有下载", systemImage: "arrow.down.circle",
                    description: Text("在影片详情页选择线路和剧集，然后点击“下载”即可离线观看。"))
            } else {
                List {
                    ForEach(manager.downloads) { item in
                        row(item)
                            .padding(.vertical, 8)
                            .listRowBackground(Color.clear)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if segmentActive && selecting {
                                    if selection.contains(item.id) { selection.remove(item.id) }
                                    else { selection.insert(item.id) }
                                } else if item.status == .completed,
                                          manager.localURL(for: item) != nil {
                                    playingItem = item
                                }
                            }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(segmentActive ? (selecting ? "已选 \(selection.count) 项" : (embeddedInRecords ? "" : "下载管理")) : "")
        .toolbar {
            if segmentActive && !manager.downloads.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        selecting.toggle()
                        if !selecting { selection.removeAll() }
                    } label: {
                        GlassToolbarText(
                            title: selecting ? "取消" : "多选")
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                HStack {
                    Button(selection.count == manager.downloads.count ? "全不选" : "全选") {
                        selection = selection.count == manager.downloads.count
                            ? [] : Set(manager.downloads.map(\.id))
                    }
                    Spacer()
                    Button("删除 \(selection.count) 项", role: .destructive) {
                        confirmBatchRemoval = true
                    }
                    .disabled(selection.isEmpty)
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
            } else if let error = manager.storageError {
                Text(error).font(.callout).foregroundStyle(AppTheme.primary).padding()
            } else {
                Text("下载保存在此设备；退出应用会暂停任务。")
                    .font(.caption).foregroundStyle(.secondary).padding(10)
            }
        }
        .themedPageBackground()
        .navigationDestination(isPresented: Binding(
            get: { playingItem != nil },
            set: { if !$0 { playingItem = nil } }
        )) {
            if let item = playingItem {
                OfflinePlaybackView(queue: OfflinePlaybackQueue.make(
                    from: manager.downloads, startingAt: item,
                    localURL: { manager.localURL(for: $0) }))
            }
        }
        .confirmationDialog("删除这份下载及其本地文件？", isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
        ), titleVisibility: .visible) {
            if let item = pendingRemoval {
                Button("删除下载", role: .destructive) {
                    Task {
                        do { try await manager.remove(item.id) }
                        catch { errorMessage = OfflineDownloadError.message(for: error) }
                    }
                }
            }
        }
        .confirmationDialog("删除选中的 \(selection.count) 份下载及其本地文件？",
                            isPresented: $confirmBatchRemoval, titleVisibility: .visible) {
            Button("删除 \(selection.count) 项", role: .destructive) {
                let ids = selection
                selection.removeAll()
                selecting = false
                Task {
                    for id in ids {
                        do { try await manager.remove(id) }
                        catch { errorMessage = OfflineDownloadError.message(for: error) }
                    }
                }
            }
        }
        .alert("下载提示", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("好") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func row(_ item: OfflineDownload) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                if selecting {
                    Image(systemName: selection.contains(item.id) ? "checkmark.circle.fill" : "circle")
                        .font(.title2)
                        .foregroundStyle(selection.contains(item.id) ? AppTheme.primary : .secondary)
                } else {
                    Image(systemName: item.status == .completed ? "checkmark.circle.fill" : "arrow.down.circle")
                        .font(.title2).foregroundStyle(AppTheme.primary)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.title).font(.headline).lineLimit(2)
                    Text("\(item.episodeName) · \(item.flag)").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                if !selecting { actions(item) }
            }
            if item.status != .completed {
                if let fraction = item.fractionCompleted { ProgressView(value: fraction).tint(AppTheme.primary) }
                else if [.preparing, .downloading].contains(item.status) { YimiPetalLoadingView(size: 20) }
            }
            HStack {
                Text(item.errorMessage ?? item.status.title).foregroundStyle(item.status == .failed ? AppTheme.primary : .secondary)
                Spacer()
                if item.totalSegments > 0 { Text("\(item.completedSegments)/\(item.totalSegments) 片段") }
                Text(byteLabel(item))
                if let speed = manager.speeds[item.id], speed > 0 {
                    Text("\(ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file))/s")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .disabled(manager.removing.contains(item.id))
    }

    private func byteLabel(_ item: OfflineDownload) -> String {
        func format(_ bytes: Int64) -> String { bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        let downloaded = format(item.receivedBytes)
        if item.status != .completed, let total = item.totalBytes, total > 0 { return "\(downloaded) / \(format(total))" }
        return downloaded
    }

    private func actions(_ item: OfflineDownload) -> some View {
        HStack(spacing: 14) {
            switch item.status {
            case .completed:
                if manager.localURL(for: item) != nil {
                    // 恢复旧版紧凑胶囊（▶+播放文字），但保留普通
                    // Button 程序化导航保证可点：旧 NavigationLink
                    // 会被行 onTapGesture 吞掉只剩长按。
                    // 不用 Label：外层 borderless 样式下真机只剩
                    // 图标且胶囊被撑大（用户 2026-12-21 截图）；
                    // 显式 HStack+固定尺寸锁死旧版大小。
                    Button { playingItem = item } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "play.fill")
                            Text("播放")
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 72, height: 32)
                        .background(AppTheme.primary, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                } else {
                    Button("重新下载") { perform { try manager.resume(item.id) } }
                        .buttonStyle(.borderless)
                }
            case .queued, .preparing, .downloading:
                Button { perform { try manager.pause(item.id) } } label: { Image(systemName: "pause.fill") }
                    .buttonStyle(.borderless)
                    .help("暂停下载").accessibilityLabel("暂停下载")
            case .paused, .failed:
                Button { perform { try manager.resume(item.id) } } label: {
                    Image(systemName: item.status == .failed ? "arrow.clockwise" : "play.fill")
                }
                .buttonStyle(.borderless)
                .help("继续下载").accessibilityLabel("继续下载")
            }
            Button(role: .destructive) { pendingRemoval = item } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .help("删除下载").accessibilityLabel("删除下载")
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { errorMessage = OfflineDownloadError.message(for: error) }
    }
}

/// 同一部剧的已下载连播队列：同接口同影片的已完成集，
/// 按集号排序；同集多线路只留一份（优先点开的那条线路）。
struct OfflinePlaybackQueue {
    struct Entry: Identifiable {
        let download: OfflineDownload
        let url: URL
        var id: UUID { download.id }
    }

    let entries: [Entry]
    let startIndex: Int

    static func make(from downloads: [OfflineDownload], startingAt item: OfflineDownload,
                     localURL: (OfflineDownload) -> URL?) -> OfflinePlaybackQueue {
        var byEpisode: [String: Entry] = [:]
        for candidate in downloads where candidate.status == .completed
            && candidate.sourceIdentity == item.sourceIdentity
            && candidate.videoID == item.videoID {
            guard let url = localURL(candidate) else { continue }
            let key = candidate.episodeName
            if let existing = byEpisode[key] {
                // 同集重复下载：点开的线路优先，其次先下载的。
                if existing.download.flag != item.flag, candidate.flag == item.flag {
                    byEpisode[key] = Entry(download: candidate, url: url)
                }
            } else {
                byEpisode[key] = Entry(download: candidate, url: url)
            }
        }
        let sorted = byEpisode.values.sorted {
            let a = episodeNumber($0.download.episodeName)
            let b = episodeNumber($1.download.episodeName)
            if a != b { return (a ?? .max) < (b ?? .max) }
            return $0.download.createdAt < $1.download.createdAt
        }
        let start = sorted.firstIndex { $0.download.episodeName == item.episodeName } ?? 0
        return OfflinePlaybackQueue(entries: sorted, startIndex: start)
    }

    /// 下载队列排序集号：共用 EpisodeNumberParser，
    /// `[1.6GB]03.mkv…` 这类标题不再按大小数字排。
    private static func episodeNumber(_ name: String) -> Int? {
        EpisodeNumberParser.parse(name)
    }
}

struct OfflinePlaybackView: View {
    let queue: OfflinePlaybackQueue
    @State private var index: Int

    init(queue: OfflinePlaybackQueue) {
        self.queue = queue
        _index = State(initialValue: queue.startIndex)
    }

    private var entry: OfflinePlaybackQueue.Entry? {
        queue.entries.indices.contains(index) ? queue.entries[index] : queue.entries.first
    }
    private var url: URL { entry?.url ?? URL(fileURLWithPath: "/") }
    private var title: String {
        guard let entry else { return "" }
        return "\(entry.download.title) · \(entry.download.episodeName)"
    }
    private var canPrevious: Bool { index > 0 }
    private var canNext: Bool { index + 1 < queue.entries.count }

    /// 播完/片尾自动下一集已下载；闭包捕获当集序号，
    /// 旧集迟到的 ended 回调不连跳两集。
    @discardableResult
    private func advance(from captured: Int) -> Bool {
        guard index == captured, canNext else { return false }
        index += 1
        return true
    }
    @StateObject private var system = SystemPlayerSessionController()
    @StateObject private var ks = AetherPlayerSessionController()
    #if os(iOS)
    @Environment(\.dismiss) private var dismiss
    @State private var fullScreen = false
    #endif

    var body: some View {
        Group {
            #if os(iOS)
            // 播放只有全屏（用户 2026-12-12）：进页直接全屏，
            // 返回退出播放并退回下载列表，不留内联小窗。
            Color.black
            #else
            player
            #endif
        }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .navigationTitle(title)
            #if os(iOS)
            .onAppear {
                PlayerOrientation.beginExplicitPlaybackEntry()
                fullScreen = true
            }
            .fullScreenCover(isPresented: $fullScreen, onDismiss: {
                system.stop(); ks.stop()
                dismiss()
            }) {
                FullScreenPlayerView(urlString: url.absoluteString,
                                     onPlaybackEnded: { advance(from: index) },
                                     canPlayNext: canNext,
                                     onPlayNext: { advance(from: index) },
                                     canPlayPrevious: canPrevious,
                                     onPlayPrevious: { if canPrevious { index -= 1 } },
                                     systemController: system,
                                     aetherController: ks,
                                     fallbackBadgeTitle: title)
            }
            #else
            .onDisappear {
                system.stop(); ks.stop()
            }
            #endif
    }

    #if os(macOS)
    private var player: some View {
        PlayerView(urlString: url.absoluteString,
                   onPlaybackEnded: { advance(from: index) },
                   onToggleFullScreen: {
                       (NSApp.keyWindow ?? NSApp.mainWindow)?.toggleFullScreen(nil)
                   }, canPlayNext: canNext, onPlayNext: { advance(from: index) },
                   systemController: system, aetherController: ks)
    }
    #endif
}
