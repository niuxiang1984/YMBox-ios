import SwiftUI

// MARK: - 选集弹窗

/// 选集弹窗（对齐 Android）：底部 60% 屏高，标题「{片名} 选集」，
/// 图文/列表切换 + 正倒序开关（偏好持久化），线路 chip（>1 条时），
/// 分组行（集数超分组大小时），打开定位当前组/当前集，点集关弹窗立即播放。
/// 清晰度选项移入此弹窗，显示在当前集行下（无可选清晰度时不显示）。
struct DetailEpisodeSheet: View {
    let title: String
    let flags: [String]
    let selectedFlag: String
    let episodes: [VodInfo.Episode]
    let selectedIndex: Int
    let isPlaying: Bool
    let qualityOptions: [PlaybackQualityOption]
    let selectedQualityId: String
    let primary: Color
    let onSelectFlag: (String) -> Void
    let onSelectQuality: (PlaybackQualityOption) -> Void
    let onSelectEpisode: (Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 图文（graphic）/ 列表（list）偏好持久化。
    @AppStorage("detail_episode_sheet_mode") private var mode = "graphic"
    /// 正倒序与详情页选集区共用同一偏好。
    @AppStorage("detail_episode_descending") private var descending = false
    @State private var currentGroup = 0

    private var isGraphic: Bool { mode != "list" }

    /// 分组大小：≤100 集 20，>100 集 60，>400 集 120。
    private var groupSize: Int {
        if episodes.count > 400 { return 120 }
        if episodes.count > 100 { return 60 }
        return 20
    }

    private var groupCount: Int {
        max(1, (episodes.count + groupSize - 1) / groupSize)
    }

    /// 显示顺序的绝对集索引（倒序时反转）。
    private var orderedIndices: [Int] {
        let indices = Array(episodes.indices)
        return descending ? indices.reversed() : indices
    }

    /// 列表模式列数：按最长集名 ≤4 字 4 列、≤12 字 2 列、更长 1 列。
    private var listColumnCount: Int {
        let longest = episodes.map { $0.name.count }.max() ?? 0
        if longest <= 4 { return 4 }
        if longest <= 12 { return 2 }
        return 1
    }

    var body: some View {
        VStack(spacing: 12) {
            header
            if flags.count > 1 {
                flagRow
            }
            // 分组行与剧集列表共用一个 ScrollViewProxy，分组点按才能滚列表。
            ScrollViewReader { proxy in
                VStack(spacing: 12) {
                    if episodes.count > groupSize {
                        groupRow(proxy: proxy)
                    }
                    episodeList(proxy: proxy)
                }
            }
        }
        .padding(.top, 16)
        #if os(iOS)
        .presentationDetents([.fraction(0.60)])
        .presentationDragIndicator(.visible)
        #else
        .frame(minWidth: 520, idealWidth: 620, minHeight: 440, idealHeight: 560)
        #endif
        .onAppear {
            currentGroup = group(of: selectedIndex)
        }
        .onChange(of: selectedFlag) { _, _ in
            currentGroup = group(of: selectedIndex)
        }
        .onChange(of: descending) { _, _ in
            currentGroup = group(of: selectedIndex)
        }
    }

    /// 某集在显示顺序中所属分组。
    private func group(of index: Int) -> Int {
        guard let position = orderedIndices.firstIndex(of: index) else { return 0 }
        return min(position / groupSize, groupCount - 1)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("\(title) 选集")
                .font(.system(size: 16, weight: .semibold))
                .lineLimit(1)
            Spacer()
            // 图文/列表切换：图标表示当前模式。
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    mode = isGraphic ? "list" : "graphic"
                }
            } label: {
                Image(systemName: isGraphic ? "rectangle.grid.1x2" : "square.grid.2x2")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Color.primary)
                    .frame(width: 38, height: 38)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isGraphic ? "切换到列表模式" : "切换到图文模式")

            // 正倒序开关：倒序时 primary 描边/字色。
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    descending.toggle()
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(descending ? primary : Color.primary)
                    .frame(width: 38, height: 38)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(descending ? primary : Color.primary.opacity(0.14),
                                          lineWidth: descending ? 1 : 0.5)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(descending ? "切换为正序" : "切换为倒序")
        }
        .padding(.horizontal, 16)
    }

    /// 线路行：chip 高 36 全圆角无填充，选中 1 描边，字 14。
    private var flagRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(flags, id: \.self) { flag in
                    let selected = flag == selectedFlag
                    Button { onSelectFlag(flag) } label: {
                        Text(flag)
                            .font(.system(size: 14, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? primary : Color.primary.opacity(0.8))
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                            .overlay(
                                Capsule().strokeBorder(
                                    selected ? primary : Color.primary.opacity(0.28),
                                    lineWidth: 1
                                )
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                }
            }
            .padding(.horizontal, 16)
        }
    }

    /// 分组行：标签「1 - 20」（显示顺序位置），点按滚到该组首集。
    private func groupRow(proxy: ScrollViewProxy) -> some View {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(0..<groupCount, id: \.self) { group in
                        let start = group * groupSize + 1
                        let end = min((group + 1) * groupSize, episodes.count)
                        let selected = group == currentGroup
                        Button {
                            currentGroup = group
                            let targetPosition = group * groupSize
                            if orderedIndices.indices.contains(targetPosition) {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                                    proxy.scrollTo("episode-\(orderedIndices[targetPosition])", anchor: .top)
                                }
                            }
                        } label: {
                            Text("\(start) - \(end)")
                                .font(.system(size: 13, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? primary : Color.primary.opacity(0.8))
                                .padding(.horizontal, 12)
                                .frame(height: 32)
                                .overlay(
                                    Capsule().strokeBorder(
                                        selected ? primary : Color.primary.opacity(0.28),
                                        lineWidth: 1
                                    )
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? [.isSelected] : [])
                    }
                }
                .padding(.horizontal, 16)
            }
    }

    private func episodeList(proxy: ScrollViewProxy) -> some View {
            ScrollView(showsIndicators: false) {
                if isGraphic {
                    LazyVStack(spacing: 8) {
                        ForEach(orderedIndices, id: \.self) { index in
                            graphicRow(index: index)
                                .id("episode-\(index)")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                } else {
                    LazyVGrid(
                        columns: Array(
                            repeating: GridItem(.flexible(), spacing: 8),
                            count: listColumnCount
                        ),
                        spacing: 8
                    ) {
                        ForEach(orderedIndices, id: \.self) { index in
                            listCell(index: index)
                                .id("episode-\(index)")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }
            }
            .onAppear {
                // 打开定位当前集（分组行高亮已由 currentGroup 定位当前组）。
                guard episodes.indices.contains(selectedIndex) else { return }
                DispatchQueue.main.async {
                    proxy.scrollTo("episode-\(selectedIndex)", anchor: .center)
                }
            }
    }

    /// 图文行：圆角 12 padding 8，选中底 primary .16 + 描边；
    /// 左剧照 96×54 圆角 8（无 TMDB 空块 + 集号徽标），右集名 + 播放中胶囊。
    private func graphicRow(index: Int) -> some View {
        let episode = episodes[index]
        let isCurrent = index == selectedIndex
        return VStack(alignment: .leading, spacing: 8) {
            Button { onSelectEpisode(index) } label: {
                HStack(alignment: .top, spacing: 12) {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(primary.opacity(0.14))
                        .frame(width: 96, height: 54)
                        .overlay(alignment: .bottomLeading) {
                            Text("\(index + 1)")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.black.opacity(0.55), in: Capsule())
                                .padding(4)
                        }
                        .overlay(
                            Image(systemName: "play.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(primary.opacity(0.7))
                        )

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text(episode.name)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(isCurrent ? primary : Color.primary)
                                .multilineTextAlignment(.leading)
                            if isCurrent && isPlaying {
                                Text("播放中")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(primary, in: Capsule())
                            }
                            Spacer(minLength: 0)
                        }
                        // 无 TMDB 单集简介，不显示简介行。
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(8)
                .background(
                    isCurrent ? primary.opacity(0.16) : Color.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: 12)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(isCurrent ? primary : Color.clear, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isCurrent ? [.isSelected] : [])

            // 清晰度移入选集弹窗：当前集行下可选（逻辑沿用详情页原清晰度选择）。
            if isCurrent, qualityOptions.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Text("清晰度")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                        ForEach(qualityOptions) { option in
                            let selected = option.id == selectedQualityId
                            Button { onSelectQuality(option) } label: {
                                Text(option.name)
                                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? primary : Color.primary.opacity(0.8))
                                    .padding(.horizontal, 12)
                                    .frame(height: 32)
                                    .overlay(
                                        Capsule().strokeBorder(
                                            selected ? primary : Color.primary.opacity(0.28),
                                            lineWidth: 1
                                        )
                                    )
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? [.isSelected] : [])
                        }
                    }
                }
                .padding(.horizontal, 8)
            }
        }
    }

    /// 列表格：高 40 chip 字 13，选中 primary 描边/字 + 浅底。
    private func listCell(index: Int) -> some View {
        let episode = episodes[index]
        let isCurrent = index == selectedIndex
        return Button { onSelectEpisode(index) } label: {
            Text(episode.name)
                .font(.system(size: 13, weight: isCurrent ? .semibold : .medium))
                .foregroundStyle(isCurrent ? primary : Color.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(
                    isCurrent ? primary.opacity(0.16) : Color.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: 10)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(isCurrent ? primary : Color.primary.opacity(0.12), lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
    }
}

// MARK: - 换源弹窗

/// 换源弹窗（对齐 Android）：底部 62% 屏高，左栏 152 站源勾选列表，
/// 右栏结果卡（海报 64×64 圆角 12、片名 16 SemiBold、备注 12）。
/// 用 `SourceService.searchAll` 搜勾选站源，点结果切源重载详情。
struct DetailSourceSwitchSheet: View {
    let keyword: String
    let currentVideo: Movie.Video
    let primary: Color
    let onSelect: (Movie.Video) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var sources: [SourceBean] = []
    @State private var checkedKeys: Set<String> = []
    @State private var results: [Movie.Video] = []
    @State private var isSearching = false
    @State private var hasSearched = false
    @State private var searchTask: Task<Void, Never>?
    @State private var searchGeneration = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("换源")
                    .font(.system(size: 16, weight: .semibold))
                Text(keyword)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button {
                    startSearch()
                } label: {
                    Text("搜索")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 34)
                        .background(primary, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isSearching || checkedKeys.isEmpty)
                .opacity(checkedKeys.isEmpty ? 0.45 : 1)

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
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            HStack(alignment: .top, spacing: 0) {
                sourceList
                    .frame(width: 152)
                Divider()
                resultList
                    .frame(maxWidth: .infinity)
            }
        }
        #if os(iOS)
        .presentationDetents([.fraction(0.62)])
        .presentationDragIndicator(.visible)
        #else
        .frame(minWidth: 640, idealWidth: 760, minHeight: 460, idealHeight: 580)
        #endif
        .onAppear {
            guard sources.isEmpty else { return }
            let searchable = ApiConfig.shared.getSearchableSources()
                .filter { $0.isSupportedInSwift }
            sources = searchable
            // 默认勾选与全局搜索相同的优先站源（上限 12），其余可手动勾选后重搜。
            let prioritized = SourceService.prioritizedSearchSources(
                searchable, homeSource: ApiConfig.shared.homeSourceBean
            )
            checkedKeys = Set(prioritized.map(\.key))
            startSearch()
        }
        .onDisappear {
            searchTask?.cancel()
        }
    }

    private var sourceList: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(sources) { source in
                    let checked = checkedKeys.contains(source.key)
                    Button {
                        if checked {
                            checkedKeys.remove(source.key)
                        } else {
                            checkedKeys.insert(source.key)
                        }
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: checked ? "checkmark.square.fill" : "square")
                                .font(.system(size: 17))
                                .foregroundStyle(checked ? primary : Color.secondary)
                            Text(source.name)
                                .font(.system(size: 14, weight: checked ? .semibold : .regular))
                                .foregroundStyle(Color.primary)
                                .multilineTextAlignment(.leading)
                                .lineLimit(2)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(checked ? [.isSelected] : [])
                }
            }
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var resultList: some View {
        if isSearching && results.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在搜索其它片源…")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if hasSearched && results.isEmpty {
            Text("没有搜到其它片源")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 10) {
                    ForEach(results, id: \.resourceID) { result in
                        resultCard(result)
                    }
                    if isSearching {
                        ProgressView()
                            .padding(.vertical, 8)
                    }
                }
                .padding(12)
            }
        }
    }

    private func resultCard(_ result: Movie.Video) -> some View {
        Button { onSelect(result) } label: {
            HStack(alignment: .top, spacing: 12) {
                CachedAsyncImage(url: URL.posterURL(from: result.pic)) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    VodCardView.placeholderColor(for: result.name)
                        .overlay(
                            Text(VodCardView.placeholderInitial(for: result.name))
                                .font(.system(size: 26, weight: .bold))
                                .foregroundStyle(.white)
                        )
                }
                .frame(width: 64, height: 64)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 12))

                VStack(alignment: .leading, spacing: 4) {
                    Text(result.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                    if !result.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(result.note)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text(ApiConfig.shared.getSource(key: result.sourceKey)?.name ?? result.sourceKey)
                        .font(.system(size: 12))
                        .foregroundStyle(primary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(10)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
    }

    private func startSearch() {
        let checked = sources.filter { checkedKeys.contains($0.key) }
        guard !checked.isEmpty else { return }
        searchTask?.cancel()
        searchGeneration += 1
        let generation = searchGeneration
        isSearching = true
        hasSearched = false
        results = []
        let currentID = currentVideo.resourceID
        searchTask = Task { @MainActor in
            let found = await SourceService.shared.searchAll(
                keyword: keyword,
                sources: checked
            ) { partial in
                guard searchGeneration == generation else { return }
                results = Self.otherSources(partial, excluding: currentID)
            }
            guard !Task.isCancelled, searchGeneration == generation else { return }
            results = Self.otherSources(found, excluding: currentID)
            isSearching = false
            hasSearched = true
        }
    }

    /// 排除当前源当前影片本身，并按资源标识去重。
    private static func otherSources(_ videos: [Movie.Video], excluding currentID: String) -> [Movie.Video] {
        var seen = Set<String>()
        return videos.filter { video in
            video.resourceID != currentID && seen.insert(video.resourceID).inserted
        }
    }
}
