import SwiftUI

// MARK: - 选集弹窗

/// 选集弹窗（对齐 YMBox Android DetailEpisodes.kt EpisodeSheet）：
/// 横屏右侧滑入抽屉（宽 min(420, 屏宽 42%)，左圆角 36，
/// 点遮罩/右滑关闭）；竖屏恢复系统 sheet（用户 2026-12-12：
/// 半屏玻璃透海报，上滑全屏流光壁纸，见 detailSheetStyle）。
/// 横屏抽屉播放器之上玻璃底白字（glassTintAlpha 0.08 口径），
/// 详情页流光背景主题字色；竖屏系统 sheet 两处都主题字色。
/// 标题「{片名} 选集」+ 图文/列表切换
/// （偏好持久化默认图文）+ 正倒序（与详情选集区共用偏好）；
/// 线路 chip（>1，播放中切换立刻重播当前集）、清晰度 chip
/// 独立一行（>1）、分组 chip「1 - 20」点按滚动，打开定位
/// 当前组/当前集，点集关弹窗立即播放。
/// 图文行对齐 EpisodeRichRow：序号 + TMDB 剧照 + 集标题
/// （TMDB 集名优先，兜底源集名）+ 两行简介，当前集种子色
/// 0.16 底 + 0.85 描边 +「播放中」；元数据按集号对齐
/// （源集名提取集号，提取不到按序位，倒序/切线路不错位），
/// 无 TMDB 匹配占位块 + 源集名兜底，不造假。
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
    /// TMDB 集元数据：按详情映射序位（季集已解析）与按集号两份，
    /// 切线路集数变化时按集号兜底对齐。
    var episodeMetaByIndex: [Int: TmdbEpisodeInfo] = [:]
    var episodeMetaByNumber: [Int: TmdbEpisodeInfo] = [:]
    /// true = 播放器之上（横屏抽屉玻璃白字）；false = 详情页。
    var overPlayer: Bool = false
    let onSelectFlag: (String) -> Void
    let onSelectQuality: (PlaybackQualityOption) -> Void
    let onSelectEpisode: (Int) -> Void
    let onClose: () -> Void
    /// true = 竖屏系统 sheet 呈现（半屏玻璃→全屏流光壁纸，
    /// 主题字色）；false = 横屏右侧抽屉 overlay。
    var inSystemSheet: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 图文（graphic）/ 列表（list）偏好持久化，默认图文
    /// （Android KV EPISODE_SHEET_RICH 默认开）。
    @AppStorage("detail_episode_sheet_mode") private var mode = "graphic"
    /// 正倒序与详情页选集区共用同一偏好。
    @AppStorage("detail_episode_descending") private var descending = false
    @State private var currentGroup = 0
    @State private var appeared = false
    @State private var closing = false
    @State private var dragOffset: CGFloat = 0
    /// 各集提取的集号（与 episodes 同序，nil = 提取不到按序位）。
    @State private var episodeNumbers: [Int?] = []
    /// 显示顺序/列表列数缓存：旧版 orderedIndices 与
    /// listColumnCount 在 body 里逐帧重算（全集 map/reverse），
    /// 抽屉滑入动画每帧都陪跑；只在打开/切线路/正倒序时算。
    @State private var orderedIndicesCache: [Int] = []
    @State private var listColumnsCache: (drawer: Int, sheet: Int) = (2, 4)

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

    /// 显示顺序的绝对集索引（倒序时反转，缓存见 prepare）。
    private var orderedIndices: [Int] {
        // 切线路后 episodes 先换、onChange prepare 后到，
        // 旧缓存集数与新线路不一致时现算，防 graphicRow
        // episodes[index] 越界 SIGTRAP（2026-12-14 换线闪退）。
        guard orderedIndicesCache.count == episodes.count else {
            return descending ? Array(episodes.indices.reversed())
                              : Array(episodes.indices)
        }
        return orderedIndicesCache
    }

    /// 列表模式列数（Android 口径）：最长集名 ≤4 字时右侧抽屉
    /// 2 列、底部 4 列；≤12 字 2 列；更长 1 列。
    private func listColumnCount(slideFromEnd: Bool) -> Int {
        slideFromEnd ? listColumnsCache.drawer : listColumnsCache.sheet
    }

    private static func computeListColumns(
        episodes: [VodInfo.Episode]) -> (drawer: Int, sheet: Int) {
        let longest = episodes.map { $0.name.count }.max() ?? 0
        if longest <= 4 { return (2, 4) }
        if longest <= 12 { return (2, 2) }
        return (1, 1)
    }

    // MARK: 颜色口径（横屏抽屉播放器之上白字 / 其余主题字，选中种子色）

    /// 仅横屏抽屉在播放器之上用白字；竖屏系统 sheet 半屏玻璃
    /// 与全屏流光壁纸都随主题字色（浅黑/深白）可读。
    private var glassWhiteText: Bool { overPlayer && !inSystemSheet }

    private var textPrimary: Color { glassWhiteText ? .white : Color.primary }
    private var textSecondary: Color {
        glassWhiteText ? Color.white.opacity(0.72) : Color.secondary
    }
    /// chip 未选中字色（Android SheetTextChip：播放器之上 #C9CDD4，
    /// 详情 onSurface 72%）。
    private var chipTextUnselected: Color {
        glassWhiteText
            ? Color(red: 0.79, green: 0.80, blue: 0.83)
            : Color.primary.opacity(0.72)
    }
    /// chip 选中描边（Android：播放器之上白 0.9，详情种子色 0.85）。
    private var chipBorderSelected: Color {
        glassWhiteText ? Color.white.opacity(0.9) : primary.opacity(0.85)
    }

    var body: some View {
        Group {
            if inSystemSheet {
                systemSheetContent
            } else {
                drawerContent
            }
        }
        .onAppear {
            prepare()
            if !inSystemSheet {
                if reduceMotion {
                    appeared = true
                } else {
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.28)) {
                            appeared = true
                        }
                    }
                }
            }
        }
        .onChange(of: selectedFlag) { _, _ in
            prepare()
        }
        .onChange(of: descending) { _, _ in
            orderedIndicesCache = descending
                ? Array(episodes.indices.reversed())
                : Array(episodes.indices)
            currentGroup = group(of: selectedIndex)
        }
    }

    /// 打开/切线路时定位当前组并重提取集号。集号正则全集
    /// 提取放后台（千集剧主线程逐集正则正卡在抽屉滑入首帧），
    /// 到达前 numberAt 按序位兜底；顺序/列数同步缓存。
    private func prepare() {
        orderedIndicesCache = descending
            ? Array(episodes.indices.reversed())
            : Array(episodes.indices)
        listColumnsCache = Self.computeListColumns(episodes: episodes)
        currentGroup = group(of: selectedIndex)
        let names = episodes.map(\.name)
        Task.detached(priority: .userInitiated) {
            let numbers = names.map { Self.extractEpisodeNumber(from: $0) }
            await MainActor.run {
                // 切线路后旧集号不覆盖新线路（集数不同即弃）。
                if numbers.count == episodes.count {
                    episodeNumbers = numbers
                }
            }
        }
    }

    /// 竖屏系统 sheet：半屏玻璃透海报，上滑全屏流光壁纸
    /// （detailSheetStyle）；列表区随 detent 高度伸展。
    private var systemSheetContent: some View {
        content(slideFromEnd: false, insets: EdgeInsets(), trailingPad: 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: .top)
        #if os(iOS)
            .detailSheetStyle(detents: [.fraction(0.60), .large])
        #else
            .frame(minWidth: 520, idealWidth: 620,
                   minHeight: 480, idealHeight: 640)
        #endif
    }

    /// 横屏右侧抽屉 overlay（播放器/详情同规则）。
    private var drawerContent: some View {
        GeometryReader { geometry in
            // 调用方以 ignoresSafeArea 呈现：geometry.size 为全屏，
            // safeAreaInsets 仍为设备安全区（同 PlayerChrome 口径），
            // 仅用于面板内容避让刘海/Home 条。
            let insets = geometry.safeAreaInsets
            let full = geometry.size
            let slideFromEnd = full.width > full.height
            let panelWidth = slideFromEnd ? min(420, full.width * 0.42) : full.width
            let panelHeight = slideFromEnd ? full.height : full.height * 0.60
            let hiddenOffset = (closing || !appeared)
                ? (slideFromEnd ? panelWidth : panelHeight) : 0

            ZStack(alignment: slideFromEnd ? .trailing : .bottom) {
                Color.black
                    .opacity(appeared && !closing ? 0.35 : 0)
                    .contentShape(Rectangle())
                    .onTapGesture { requestClose() }
                    .accessibilityLabel("关闭选集")

                panel(slideFromEnd: slideFromEnd, insets: insets,
                      panelWidth: panelWidth, panelHeight: panelHeight)
                    .frame(width: panelWidth, height: panelHeight)
                    .offset(
                        x: slideFromEnd ? hiddenOffset + dragOffset : 0,
                        y: slideFromEnd ? 0 : hiddenOffset + dragOffset
                    )
            }
            .frame(width: full.width, height: full.height)
            // 不在容器挂 .animation：旧版滑入动画作用域覆盖
            // 整个抽屉，列表布局/图片上图/scrollTo 定位全被
            // 卷进动画逐帧插值。动画只挂在 appeared/closing
            // 状态变更处（withAnimation），只动面板 offset
            // 与遮罩 opacity。
        }
    }

    /// 关闭：先滑出动画再通知父级移除；点集时回调立即执行
    /// （Android dismissAnimated + onEpisodeClick 同步口径）。
    private func requestClose(action: (() -> Void)? = nil) {
        if inSystemSheet {
            // 系统 sheet：回调立即执行，父级置 false 后由
            // 系统播放收起动画，不等抽屉滑出。
            action?()
            onClose()
            return
        }
        guard !closing else { return }
        withAnimation(reduceMotion ? nil : .easeIn(duration: 0.26)) {
            closing = true
        }
        action?()
        if reduceMotion {
            onClose()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) {
                onClose()
            }
        }
    }

    /// 某集在显示顺序中所属分组。
    private func group(of index: Int) -> Int {
        guard let position = orderedIndices.firstIndex(of: index) else { return 0 }
        return min(position / groupSize, groupCount - 1)
    }

    // MARK: 面板

    private func panelShape(slideFromEnd: Bool) -> UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: 36,
            bottomLeadingRadius: slideFromEnd ? 36 : 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: slideFromEnd ? 0 : 36,
            style: .continuous
        )
    }

    /// 弹窗内容本体：横屏抽屉与竖屏系统 sheet 共用
    /// （标题/线路/清晰度/分组/图文列表全保留）。
    private func content(slideFromEnd: Bool, insets: EdgeInsets,
                         trailingPad: CGFloat,
                         panelWidth: CGFloat = 0,
                         panelHeight: CGFloat = 0) -> some View {
        VStack(spacing: 0) {
            header(slideFromEnd: slideFromEnd, insets: insets,
                   panelWidth: panelWidth, panelHeight: panelHeight)
            if flags.count > 1 {
                chipRow(items: flags.map { flag in
                    (text: flag, selected: flag == selectedFlag,
                     action: { onSelectFlag(flag) })
                }, trailingPad: trailingPad)
                Spacer().frame(height: 8)
            }
            // 清晰度独立 chip 行（Android 位置：线路行后、分组行前）。
            if qualityOptions.count > 1 {
                chipRow(items: qualityOptions.map { option in
                    (text: option.name, selected: option.id == selectedQualityId,
                     action: { onSelectQuality(option) })
                }, trailingPad: trailingPad)
                Spacer().frame(height: 12)
            }
            // 分组行与剧集列表共用一个 ScrollViewProxy，分组点按才能滚列表。
            ScrollViewReader { proxy in
                VStack(spacing: 0) {
                    if episodes.count > groupSize {
                        groupRow(proxy: proxy, trailingPad: trailingPad)
                        Spacer().frame(height: 8)
                    }
                    episodeList(proxy: proxy, slideFromEnd: slideFromEnd,
                                insets: insets, trailingPad: trailingPad)
                }
            }
        }
    }

    /// 横屏抽屉面板：内容 + 玻璃/流光底 + 圆角描边阴影。
    private func panel(slideFromEnd: Bool, insets: EdgeInsets,
                       panelWidth: CGFloat, panelHeight: CGFloat) -> some View {
        let shape = panelShape(slideFromEnd: slideFromEnd)
        let trailingPad: CGFloat = slideFromEnd ? insets.trailing : 0
        return content(slideFromEnd: slideFromEnd, insets: insets,
                       trailingPad: trailingPad,
                       panelWidth: panelWidth, panelHeight: panelHeight)
        .modifier(EpisodePanelGlass(shape: shape, overPlayer: overPlayer))
        // 阴影半径收小：大半径阴影在玻璃面板逐帧平移时
        // 每帧重栅格整块面板轮廓，是抽屉卡帧一环。
        .shadow(color: Color.black.opacity(0.25), radius: 12,
                x: slideFromEnd ? -4 : 0, y: slideFromEnd ? 0 : -4)
    }

    @ViewBuilder
    private func header(slideFromEnd: Bool, insets: EdgeInsets,
                        panelWidth: CGFloat, panelHeight: CGFloat) -> some View {
        let base = VStack(spacing: 0) {
            if !slideFromEnd && !inSystemSheet {
                Capsule()
                    .fill(textPrimary.opacity(0.35))
                    .frame(width: 36, height: 5)
                    .padding(.top, 8)
            }
            HStack(spacing: 2) {
                Text("\(title) 选集")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 12)
                // 图文/列表切换：图文时种子色（Android richMode primary）。
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        mode = isGraphic ? "list" : "graphic"
                    }
                } label: {
                    Image(systemName: isGraphic ? "sparkles" : "list.bullet")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(isGraphic ? primary : textPrimary)
                        .frame(width: 38, height: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isGraphic ? "切换到列表模式" : "切换到图文模式")

                // 正倒序：倒序时种子色。
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        descending.toggle()
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(descending ? primary : textPrimary)
                        .frame(width: 38, height: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(descending ? "切换为正序" : "切换为倒序")
            }
            .padding(.leading, 16)
            .padding(.trailing, 16 + (slideFromEnd ? insets.trailing : 0))
            .padding(.top, inSystemSheet ? 20
                     : (slideFromEnd ? insets.top + 14 : 8))
            .padding(.bottom, 4)
        }
        .contentShape(Rectangle())
        if inSystemSheet {
            // 系统 sheet 自带拖拽柄与下滑关闭，不挂自绘手势
            // 免得与系统 detent 拖拽抢手势。
            base
        } else {
            // 拖拽关闭只挂标题区（Android sheetDragState 同口径，
            // 不与列表滚动抢手势）：右滑超 1/4 或快速甩动关闭。
            base.simultaneousGesture(
            DragGesture(minimumDistance: 8)
                .onChanged { value in
                    let translation = slideFromEnd
                        ? value.translation.width : value.translation.height
                    // 拖拽位移量化 1pt：逐事件写状态重算整抽屉
                    // body，亚像素变化只添 diff 不添跟手感。
                    let quantized = max(0, translation).rounded()
                    if quantized != dragOffset { dragOffset = quantized }
                }
                .onEnded { value in
                    let dimension = slideFromEnd ? panelWidth : panelHeight
                    let velocity = slideFromEnd
                        ? value.velocity.width : value.velocity.height
                    if dragOffset > dimension * 0.25 || velocity > 900 {
                        requestClose()
                    } else {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                            dragOffset = 0
                        }
                    }
                }
            )
        }
    }

    /// 纯文字 chip 行（Android SheetTextChip：高 36，无填充，
    /// 选中中空描边胶囊 + 半粗，未选中灰字）。
    private func chipRow(
        items: [(text: String, selected: Bool, action: () -> Void)],
        trailingPad: CGFloat
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    textChip(text: item.text, selected: item.selected,
                             fontSize: 14, action: item.action)
                }
            }
            .horizontalDirectionLock()
            .padding(.leading, 16)
            .padding(.trailing, 16 + trailingPad)
        }
    }

    private func textChip(text: String, selected: Bool, fontSize: CGFloat,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: fontSize,
                              weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? textPrimary : chipTextUnselected)
                .lineLimit(1)
                .padding(.horizontal, selected ? 10 : 2)
                .frame(height: 36)
                .overlay {
                    if selected {
                        Capsule().strokeBorder(chipBorderSelected, lineWidth: 1)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    /// 分组行：标签「1 - 20」（显示顺序位置），点按滚到该组首集。
    private func groupRow(proxy: ScrollViewProxy, trailingPad: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(0..<groupCount, id: \.self) { group in
                    let start = group * groupSize + 1
                    let end = min((group + 1) * groupSize, episodes.count)
                    textChip(text: "\(start) - \(end)",
                             selected: group == currentGroup, fontSize: 14) {
                        currentGroup = group
                        let targetPosition = group * groupSize
                        if orderedIndices.indices.contains(targetPosition) {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                                proxy.scrollTo("episode-\(orderedIndices[targetPosition])",
                                               anchor: .top)
                            }
                        }
                    }
                }
            }
            .horizontalDirectionLock()
            .padding(.leading, 16)
            .padding(.trailing, 16 + trailingPad)
        }
    }

    private func episodeList(proxy: ScrollViewProxy, slideFromEnd: Bool,
                             insets: EdgeInsets, trailingPad: CGFloat) -> some View {
        ScrollView(showsIndicators: false) {
            if isGraphic {
                LazyVStack(spacing: 8) {
                    ForEach(orderedIndices, id: \.self) { index in
                        graphicRow(index: index)
                            .id("episode-\(index)")
                    }
                }
                .padding(.top, 4)
                .padding(.leading, 16)
                .padding(.trailing, 16 + trailingPad)
                .padding(.bottom, insets.bottom + 16)
            } else {
                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(.flexible(), spacing: 8),
                        count: listColumnCount(slideFromEnd: slideFromEnd)
                    ),
                    spacing: 8
                ) {
                    ForEach(orderedIndices, id: \.self) { index in
                        listCell(index: index)
                            .id("episode-\(index)")
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 16 + trailingPad)
                .padding(.bottom, insets.bottom + 16)
            }
        }
        .onAppear {
            // 打开定位当前集：等抽屉滑入动画落位再定位，
            // 旧版滑入同帧 scrollTo 触发整列布局+图片上图，
            // 与玻璃面板平移抢帧。系统 sheet 无滑入动画，
            // 短延迟即可。
            guard episodes.indices.contains(selectedIndex) else { return }
            let delay = inSystemSheet ? 0.05 : 0.32
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                proxy.scrollTo("episode-\(selectedIndex)", anchor: .center)
            }
        }
        .onChange(of: mode) { _, _ in
            guard episodes.indices.contains(selectedIndex) else { return }
            DispatchQueue.main.async {
                proxy.scrollTo("episode-\(selectedIndex)", anchor: .center)
            }
        }
    }

    // MARK: 图文行（EpisodeRichRow）

    /// 集号：源集名提取，提取不到按序位（Android numberAt）。
    private func numberAt(_ index: Int) -> Int {
        if episodeNumbers.indices.contains(index),
           let number = episodeNumbers[index], number > 0 {
            return number
        }
        return index + 1
    }

    /// 元数据对齐：序位映射（季集已解析）集号吻合优先；
    /// 切线路集号不吻合时按集号取；提取集号明显不合理
    /// （如综艺日期名）时信任序位映射；都对不上返回 nil
    /// 走占位兜底，不拿错集剧照凑数。
    private func metaAt(_ index: Int) -> TmdbEpisodeInfo? {
        let extracted = episodeNumbers.indices.contains(index)
            ? episodeNumbers[index] : nil
        if let byIndex = episodeMetaByIndex[index] {
            if extracted == nil || extracted == byIndex.episodeNumber
                || (extracted ?? 0) > episodes.count + 50 {
                return byIndex
            }
        }
        if let number = extracted, let byNumber = episodeMetaByNumber[number] {
            return byNumber
        }
        if extracted == nil {
            return episodeMetaByNumber[index + 1]
        }
        return nil
    }

    @ViewBuilder
    private func graphicRow(index: Int) -> some View {
        if episodes.indices.contains(index) {
            graphicRowContent(index: index)
        }
    }

    private func graphicRowContent(index: Int) -> some View {
        let episode = episodes[index]
        let isCurrent = index == selectedIndex
        let meta = metaAt(index)
        let rowTitle = (meta?.name.isEmpty == false) ? meta!.name : episode.name
        let overview = meta?.overview ?? ""
        return Button {
            requestClose { onSelectEpisode(index) }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                ZStack(alignment: .topLeading) {
                    CachedAsyncImage(url: meta?.stillURL, maxPixelSize: 320) { image in
                        image.resizable().aspectRatio(contentMode: .fill)
                    } placeholder: {
                        Rectangle()
                            .fill(primary.opacity(0.14))
                            .overlay(
                                Image(systemName: "play.fill")
                                    .font(.system(size: 16))
                                    .foregroundStyle(primary.opacity(0.7))
                            )
                    }
                    .frame(width: 96, height: 54)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    Text("\(numberAt(index))")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.black.opacity(0.58),
                                    in: RoundedRectangle(cornerRadius: 6))
                        .padding(4)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(rowTitle)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(isCurrent ? primary : textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if isCurrent && isPlaying {
                            Text("播放中")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(primary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(primary.opacity(0.18), in: Capsule())
                                .fixedSize()
                        }
                        Spacer(minLength: 0)
                    }
                    if !overview.isEmpty {
                        Text(overview)
                            .font(.system(size: 12))
                            .lineSpacing(3)
                            .foregroundStyle(
                                isCurrent && glassWhiteText ? Color.white : textSecondary
                            )
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    } else if let meta, !metaCaption(meta).isEmpty {
                        // 无简介时显播出日期/时长（刮削数据，不造假）。
                        Text(metaCaption(meta))
                            .font(.system(size: 12))
                            .foregroundStyle(textSecondary)
                            .lineLimit(1)
                    }
                }
                .padding(.top, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8)
            .background(
                isCurrent
                    ? primary.opacity(0.16)
                    : (glassWhiteText ? Color.white.opacity(0.06)
                                  : Color.primary.opacity(0.04)),
                in: RoundedRectangle(cornerRadius: 12)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(isCurrent ? primary.opacity(0.85) : Color.clear,
                                  lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(rowTitle)
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
    }

    private func metaCaption(_ meta: TmdbEpisodeInfo) -> String {
        var parts: [String] = []
        if !meta.airDate.isEmpty { parts.append(meta.airDate) }
        if let runtime = meta.runtimeMinutes, runtime > 0 {
            parts.append("\(runtime)分钟")
        }
        return parts.joined(separator: " · ")
    }

    /// 列表格：高 40 胶囊 chip 字 13，选中中空描边（SheetTextChip）。
    @ViewBuilder
    private func listCell(index: Int) -> some View {
        if episodes.indices.contains(index) {
            listCellContent(index: index)
        }
    }

    private func listCellContent(index: Int) -> some View {
        let episode = episodes[index]
        let isCurrent = index == selectedIndex
        return Button {
            requestClose { onSelectEpisode(index) }
        } label: {
            Text(episode.name)
                .font(.system(size: 13, weight: isCurrent ? .semibold : .medium))
                .foregroundStyle(isCurrent ? textPrimary : chipTextUnselected)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .overlay {
                    if isCurrent {
                        Capsule().strokeBorder(chipBorderSelected, lineWidth: 1)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
    }

    /// 集号提取（移植 Android EpisodeMatcher.extractEpisodeNumber）：
    /// 去括号注/年份/清晰度编码后匹配 ep/第/e/分隔符 + 数字，
    /// 兜底全串数字拼接；提取不到返回 nil。
    static func extractEpisodeNumber(from name: String) -> Int? {
        var text = name
        text = text.replacingOccurrences(
            of: "\\[.*?\\]|\\(.*?\\)", with: "", options: .regularExpression)
        text = text.replacingOccurrences(
            of: "\\b(19|20)\\d{2}\\b", with: "", options: .regularExpression)
        text = text.lowercased().replacingOccurrences(
            of: "2160p|1080p|720p|480p|4k|h26[45]|x26[45]|mp4",
            with: "", options: .regularExpression)
        if let regex = try? NSRegularExpression(
            pattern: "(?:ep|第|e|[-.\\s])\\s?(\\d{1,4})",
            options: [.caseInsensitive]
        ), let match = regex.firstMatch(
            in: text, range: NSRange(text.startIndex..., in: text)
        ), match.numberOfRanges > 1,
           let range = Range(match.range(at: 1), in: text),
           let number = Int(text[range]) {
            return number
        }
        let digits = text.filter { $0.isNumber }
        return digits.isEmpty ? nil : Int(digits)
    }
}

/// 选集抽屉液态玻璃：播放器上与倍速/音轨/字幕/弹幕弹窗同一
/// trueGlass 口径；详情页（非播放器上）保持流光壁纸底。
private struct EpisodePanelGlass: ViewModifier {
    let shape: UnevenRoundedRectangle
    let overPlayer: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if overPlayer {
            content.trueGlass(in: shape)
        } else {
            content
                .background { FlowingLightBackground() }
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(Color.primary.opacity(0.10),
                                       lineWidth: 0.5)
                }
        }
    }
}

// MARK: - 选集呈现分流（横屏抽屉 / 竖屏系统 sheet）

/// 选集弹窗呈现：横屏右侧抽屉 overlay，竖屏系统 sheet
/// （半屏玻璃→全屏流光壁纸）。方向由根视图尺寸判定，
/// 打开期间旋转自动切换呈现方式（图文/列表/倒序偏好
/// 持久化不丢，当前组重新定位）。
struct EpisodeSheetPresenter<SheetContent: View,
                             DrawerContent: View>: ViewModifier {
    @Binding var isPresented: Bool
    let sheetContent: () -> SheetContent
    let drawerContent: () -> DrawerContent
    @State private var isLandscape = false

    func body(content: Content) -> some View {
        content
            .background {
                GeometryReader { geometry in
                    Color.clear
                        .onAppear {
                            isLandscape = geometry.size.width
                                > geometry.size.height
                        }
                        .onChange(of: geometry.size) { _, size in
                            isLandscape = size.width > size.height
                        }
                }
            }
            .overlay {
                if isPresented && isLandscape {
                    drawerContent()
                        .ignoresSafeArea()
                        .zIndex(6)
                }
            }
            .sheet(isPresented: Binding(
                get: { isPresented && !isLandscape },
                set: { if !$0 { isPresented = false } }
            )) {
                sheetContent()
            }
    }
}

extension View {
    func episodeSheetPresenter<SheetContent: View,
                               DrawerContent: View>(
        isPresented: Binding<Bool>,
        @ViewBuilder sheetContent: @escaping () -> SheetContent,
        @ViewBuilder drawerContent: @escaping () -> DrawerContent
    ) -> some View {
        modifier(EpisodeSheetPresenter(
            isPresented: isPresented,
            sheetContent: sheetContent,
            drawerContent: drawerContent))
    }
}

// MARK: - 换源弹窗

/// 换源弹窗：底部 62% 屏高可上滑全屏（半屏玻璃→全屏流光
/// 壁纸，detailSheetStyle 不变）。与搜索页一样全站搜索
/// （`SourceService.searchAll` 不传站源=全部可搜索站，并发
/// 限流+单站超时+流式 partial 先到先出），不再勾选站点；
/// 左栏同搜索页站源栏（宽 140、过滤框、「全部」默认选中、
/// 其后为已有结果的站点按首现顺序流式增长，选中种子色底
/// 白字），点选左站只过滤右侧结果（全部=所有站结果），
/// 不重搜。右栏结果卡不变（海报 64×64 圆角 12、片名 16
/// SemiBold、备注 12、来源名），点结果切源重载详情。
struct DetailSourceSwitchSheet: View {
    let keyword: String
    let currentVideo: Movie.Video
    let primary: Color
    let onSelect: (Movie.Video) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var results: [Movie.Video] = []
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var searchGeneration = 0
    @State private var hasStartedSearch = false
    /// 左栏选定站点 key；nil=「全部」（默认，同搜索页）。
    @State private var selectedSource: String?
    @State private var siteQuery = ""

    /// 结果中出现的站点（按首现顺序，即到达顺序，同搜索页
    /// SourceSection）；只列已有结果的站，流式到达时左栏增长。
    private struct SourceSection: Identifiable {
        let key: String
        let name: String
        let isCloud: Bool
        let count: Int
        var id: String { key }
    }

    private var sections: [SourceSection] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for video in results {
            if counts[video.sourceKey] == nil { order.append(video.sourceKey) }
            counts[video.sourceKey, default: 0] += 1
        }
        return order.map { key in
            let bean = ApiConfig.shared.getSource(key: key)
            return SourceSection(
                key: key,
                name: bean?.name ?? key,
                isCloud: bean?.isSearchOnly ?? (key == SourceBean.cloudPanKey),
                count: counts[key] ?? 0
            )
        }
    }

    /// 右侧结果：全部=所有站结果，选站=该站结果（纯过滤，不重搜）。
    private var filteredResults: [Movie.Video] {
        guard let selectedSource else { return results }
        return results.filter { $0.sourceKey == selectedSource }
    }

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
                .disabled(isSearching)
                .opacity(isSearching ? 0.45 : 1)

                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .frame(width: 34, height: 34)
                        .glassCircle(clear: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            HStack(alignment: .top, spacing: 0) {
                sourceRail
                    .frame(width: 140)
                Divider().padding(.top, 8).padding(.bottom, 12)
                resultList
                    .frame(maxWidth: .infinity)
            }
        }
        #if os(iOS)
        .detailSheetStyle(detents: [.fraction(0.62), .large])
        #else
        .frame(minWidth: 640, idealWidth: 760, minHeight: 460, idealHeight: 580)
        #endif
        .onAppear {
            // 打开即全站搜（同搜索页默认口径）；detent 变化等
            // 重复 onAppear 不重搜，重搜走顶部「搜索」按钮。
            guard !hasStartedSearch else { return }
            hasStartedSearch = true
            startSearch()
        }
        .onDisappear {
            searchTask?.cancel()
        }
    }

    // MARK: 左栏（同搜索页站源栏：过滤框 + 全部 + 有结果站点）

    private var sourceRail: some View {
        let query = siteQuery.trimmingCharacters(in: .whitespaces)
        let visibleSites = query.isEmpty
            ? sections
            : sections.filter { $0.name.localizedCaseInsensitiveContains(query) }
        return ScrollView(showsIndicators: false) {
            LazyVStack(spacing: 4) {
                railFilterField
                railItem(name: "全部", icon: "square.grid.2x2",
                         count: results.count,
                         isSelected: selectedSource == nil) {
                    selectedSource = nil
                }
                ForEach(visibleSites) { section in
                    railItem(name: section.name,
                             icon: section.isCloud ? "externaldrive" : nil,
                             count: section.count,
                             isSelected: selectedSource == section.key) {
                        selectedSource = section.key
                    }
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 10)
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
    }

    private var railFilterField: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            TextField("过滤", text: $siteQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 14, weight: .medium))
                .submitLabel(.search)
                #if os(iOS)
                .autocapitalization(.none)
                .autocorrectionDisabled()
                #endif
            if !siteQuery.isEmpty {
                Button { siteQuery = "" } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空过滤")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))
    }

    private func railItem(name: String, icon: String?, count: Int,
                          isSelected: Bool,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon).font(.system(size: 13))
                }
                Text(name)
                    .font(.system(size: 14, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 12))
                        .foregroundStyle(isSelected ? Color.white.opacity(0.75) : Color.secondary)
                }
            }
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .padding(.leading, 10)
            .padding(.trailing, 8)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? primary : Color.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 16))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    // MARK: 右栏（选定站点资源，全部=所有站）

    @ViewBuilder
    private var resultList: some View {
        if isSearching && results.isEmpty {
            VStack(spacing: 12) {
                YimiPetalLoadingView(size: 32)
                Text("正在搜索其它片源…")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if results.isEmpty && !isSearching {
            Text("没有搜到其它片源")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredResults.isEmpty {
            // 选定站结果只增不减，正常不会走到；兜底同搜索页文案。
            Text("该站点暂无结果")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 10) {
                    ForEach(filteredResults, id: \.resourceID) { result in
                        resultCard(result)
                    }
                    if isSearching {
                        YimiPetalLoadingView(size: 32)
                            .padding(.vertical, 8)
                    }
                }
                .padding(12)
            }
            .scrollDismissesKeyboard(.immediately)
        }
    }

    private func resultCard(_ result: Movie.Video) -> some View {
        Button { onSelect(result) } label: {
            HStack(alignment: .top, spacing: 12) {
                CachedAsyncImage(url: URL.posterURL(from: result.pic), maxPixelSize: 192) { image in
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
        searchTask?.cancel()
        searchGeneration += 1
        let generation = searchGeneration
        isSearching = true
        results = []
        // 重搜回到「全部」并清站点过滤（同搜索页提交重置选站）。
        selectedSource = nil
        siteQuery = ""
        let currentID = currentVideo.resourceID
        searchTask = Task { @MainActor in
            // 不传站源=全站搜（同搜索页默认）：searchAll 内部
            // 双车道并发限流、单站超时、流式 partial。
            let found = await SourceService.shared.searchAll(
                keyword: keyword
            ) { partial in
                guard searchGeneration == generation else { return }
                results = Self.otherSources(partial, excluding: currentID)
            }
            guard !Task.isCancelled, searchGeneration == generation else { return }
            results = Self.otherSources(found, excluding: currentID)
            isSearching = false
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
