import SwiftUI
import SwiftData

/// 追剧日历（对齐 YMBox Android FollowingPage）：
/// 周条选日 / 本周分组 / 未获取播出信息分组，只显示已添加追剧的剧集，
/// 点击卡片进详情，长按标记已看/清除记录/移除；管理页含自动同步收藏、
/// 我的追剧移除、可导入的剧（本地收藏）。排期来自 TMDB 单集 air_date，
/// 6 小时过期刷新，下拉强制刷新；站源备注变化仍标记「有更新」。
struct FollowView: View {
    var isActive: Bool = true
    var embeddedInRecords: Bool = false
    @Environment(\.recordsSegmentActive) private var segmentActive

    @StateObject private var store = FollowStore.shared
    @Query(sort: \VodCollect.updateTime, order: .reverse)
    private var allFavorites: [VodCollect]
    @StateObject private var apiConfig = ApiConfig.shared
    /// 接口隔离：只显示当前接口的收藏（旧全局记录迁移认领后同口径）。
    private var favorites: [VodCollect] {
        allFavorites.filter {
            $0.configId == apiConfig.currentConfigId
        }
    }
    @State private var selectedItem: FollowItem?
    @State private var isChecking = false
    @State private var manageOpen = false
    @State private var selectedDay: Int = Self.todayIndex()
    @State private var weekOffset = 0
    @State private var weekView = false

    private static let weekdayLabels = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]

    private static func todayIndex() -> Int {
        // Calendar weekday: 1=周日 … 7=周六 → 周一起始下标。
        (Calendar.current.component(.weekday, from: Date()) + 5) % 7
    }

    private var weekDates: [Date] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let monday = calendar.date(byAdding: .day, value: -Self.todayIndex() + weekOffset * 7, to: today) ?? today
        return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: monday) }
    }

    private func dateKey(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: date)
    }

    private struct Entry: Identifiable {
        var item: FollowItem
        var day: FollowCalendarDay
        var id: String { item.id + "|" + day.date }
    }

    private var byDate: [String: [Entry]] {
        var result: [String: [Entry]] = [:]
        for item in store.currentItems {
            for day in item.calendarDays {
                result[day.date, default: []].append(Entry(item: item, day: day))
            }
        }
        return result.mapValues { $0.sorted { $0.day.from < $1.day.from } }
    }

    private var unscheduled: [FollowItem] {
        store.currentItems.filter { $0.calendarDays.isEmpty }
    }

    private var weekCount: Int {
        weekDates.reduce(0) { $0 + (byDate[dateKey($1)]?.count ?? 0) }
    }

    private var importableFavorites: [VodCollect] {
        favorites.filter { !store.isFollowing(vodId: $0.vodId, sourceKey: $0.sourceKey) }
    }

    var body: some View {
        Group {
            if embeddedInRecords {
                content
            } else {
                NavigationStack { content }
            }
        }
        .task(id: isActive) {
            guard isActive else { return }
            await checkUpdates(force: false)
        }
        .sheet(isPresented: $manageOpen) {
            manageSheet
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            weekBar
                .padding(.horizontal, 6)
                .padding(.top, 8)
            sectionTitle
            if store.currentItems.isEmpty {
                EmptyStateView(
                    icon: "calendar.badge.clock",
                    title: "追剧日历还是空的",
                    message: "在详情页点「追剧」就能加进来，或在管理追剧里从收藏导入。"
                )
                .padding(40)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                calendarList
            }
        }
        .themedPageBackground(paused: manageOpen || selectedItem != nil)
        .enableSwipeBack()
        .navigationTitle(segmentActive && !embeddedInRecords ? "追剧日历" : "")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if segmentActive {
            ToolbarItem(placement: .automatic) {
                if isChecking {
                    YimiPetalLoadingView(size: 20)
                } else {
                    Button {
                        manageOpen = true
                    } label: {
                        // calendar.badge.gearshape 不是有效 SF Symbol，
                        // 系统渲染成空圆（用户 2026-12-21 截图右上角
                        // 管理钮无图标）；改竖排三点，与首页顶栏
                        // 搜索设置钮同形态。
                        Image(systemName: "ellipsis")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.primary)
                            .rotationEffect(.degrees(90))
                            .frame(width: 40, height: 40)
                            .glassCircle()
                    }
                    .accessibilityLabel("管理追剧")
                }
            }
            }
        }
        .navigationDestination(item: $selectedItem) { item in
            DetailView(video: item.video)
        }
        #if os(iOS)
        .safeAreaInset(edge: .bottom) {
            Color.clear.frame(height: DockLayout.bottomInset(legacy: 84))
        }
        #endif
    }

    // MARK: - 周条

    private var weekBar: some View {
        HStack(spacing: 3) {
            weekArrow(systemName: "chevron.left") {
                weekView = false
                weekOffset = max(weekOffset - 1, -8)
            }
            ForEach(Array(weekDates.enumerated()), id: \.offset) { index, date in
                dayChip(index: index, date: date)
            }
            weekChip
            weekArrow(systemName: "chevron.right") {
                weekView = false
                weekOffset = min(weekOffset + 1, 8)
            }
        }
    }

    private func weekArrow(systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func dayChip(index: Int, date: Date) -> some View {
        let selected = !weekView && index == selectedDay
        let isToday = Calendar.current.isDateInToday(date)
        return Button {
            weekView = false
            selectedDay = index
        } label: {
            VStack(spacing: 2) {
                Text("\(Calendar.current.component(.day, from: date))")
                    .font(.title3.weight(isToday || selected ? .semibold : .regular))
                Text(Self.weekdayLabels[index])
                    .font(.caption2)
                    .foregroundStyle(isToday ? AppTheme.primary : Color.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(selected ? AppTheme.primary.opacity(0.18) : Color.primary.opacity(0.06))
            )
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private var weekChip: some View {
        Button {
            weekView.toggle()
            if weekView { weekOffset = 0 }
        } label: {
            VStack(spacing: 2) {
                Text("本周")
                    .font(.caption2.weight(weekView ? .semibold : .regular))
                    .foregroundStyle(weekView ? AppTheme.primary : Color.secondary)
                Image(systemName: "calendar")
                    .font(.system(size: 16))
                    .foregroundStyle(weekView ? AppTheme.primary : Color.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(weekView ? AppTheme.primary.opacity(0.18) : Color.primary.opacity(0.06))
            )
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private var sectionTitle: some View {
        let text: String
        if weekView {
            text = "本周更新 · \(weekCount) 部"
        } else {
            let date = weekDates[selectedDay]
            let count = byDate[dateKey(date)]?.count ?? 0
            text = "\(monthDayText(date)) \(Self.weekdayLabels[selectedDay]) · \(count) 部更新"
        }
        return Text(text)
            .font(.headline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 4)
    }

    private func monthDayText(_ date: Date) -> String {
        let calendar = Calendar.current
        return "\(calendar.component(.month, from: date))月\(calendar.component(.day, from: date))日"
    }

    private func shortDateText(_ key: String) -> String {
        // yyyy-MM-dd → M月d日
        let parts = key.split(separator: "-")
        guard parts.count == 3, let month = Int(parts[1]), let day = Int(parts[2]) else { return key }
        return "\(month)月\(day)日"
    }

    // MARK: - 日历列表

    private var calendarList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if weekView {
                    ForEach(Array(weekDates.enumerated()), id: \.offset) { index, date in
                        let entries = byDate[dateKey(date)] ?? []
                        if !entries.isEmpty {
                            Text("\(Self.weekdayLabels[index]) · \(shortDateText(dateKey(date)))")
                                .font(.headline)
                                .padding(.top, 8)
                            ForEach(entries) { entry in
                                calendarCard(item: entry.item, day: entry.day,
                                             dayLabel: Self.weekdayLabels[index])
                            }
                        }
                    }
                } else {
                    let entries = byDate[dateKey(weekDates[selectedDay])] ?? []
                    if entries.isEmpty {
                        Text(weekCount == 0 ? "这一周没有更新" : "这一天没有更新")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 24)
                    }
                    ForEach(entries) { entry in
                        calendarCard(item: entry.item, day: entry.day,
                                     dayLabel: Self.weekdayLabels[selectedDay])
                    }
                }

                if !unscheduled.isEmpty {
                    Text("未获取播出信息")
                        .font(.headline)
                        .padding(.top, 12)
                    Text("\(unscheduled.count) 部剧集没拿到播出日，下拉刷新可重试")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(unscheduled) { item in
                        calendarCard(item: item, day: nil, dayLabel: "")
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .refreshable {
            await checkUpdates(force: true)
        }
    }

    private func calendarCard(item: FollowItem, day: FollowCalendarDay?, dayLabel: String) -> some View {
        Button {
            store.markSeen(id: item.id)
            selectedItem = item
        } label: {
            HStack(spacing: 12) {
                poster(url: item.pic, width: 62)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(item.name)
                            .font(.headline)
                            .lineLimit(1)
                        if item.hasUpdate {
                            Text("有更新")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(AppTheme.primary))
                        }
                    }
                    Text(airText(item: item, day: day, dayLabel: dayLabel))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    HStack(spacing: 8) {
                        ProgressView(value: item.watchedProgress)
                            .tint(AppTheme.primary)
                        if let day {
                            watchedPill(watched: item.isWatched(day))
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 22)
                    .fill(Color.primary.opacity(0.06))
            )
            .contentShape(RoundedRectangle(cornerRadius: 22))
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let day {
                Button {
                    store.setWatched(id: item.id, season: day.season, episode: day.to)
                } label: {
                    Label("标记看到 S\(day.season)E\(day.to)", systemImage: "checkmark")
                }
            } else if let last = item.calendarDays.last {
                Button {
                    store.setWatched(id: item.id, season: last.season, episode: last.to)
                } label: {
                    Label("标记看到最新一集", systemImage: "checkmark")
                }
            }
            Button {
                store.setWatched(id: item.id, season: 0, episode: 0)
            } label: {
                Label("清除观看记录", systemImage: "arrow.counterclockwise")
            }
            Button(role: .destructive) {
                store.remove(id: item.id)
            } label: {
                Label("移除追剧", systemImage: "trash")
            }
        }
    }

    private func airText(item: FollowItem, day: FollowCalendarDay?, dayLabel: String) -> String {
        guard let day else {
            return item.latestNote.isEmpty ? "播出日待更新" : item.latestNote
        }
        let episode = day.from == day.to ? "第\(day.from)集" : "第\(day.from)-\(day.to)集"
        return "\(episode) · \(shortDateText(day.date)) \(dayLabel)"
    }

    private func watchedPill(watched: Bool) -> some View {
        Text(watched ? "已看" : "未看")
            .font(.caption2)
            .foregroundStyle(watched ? Color.secondary : AppTheme.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(
                Capsule().fill(watched ? Color.primary.opacity(0.08) : AppTheme.primary.opacity(0.14))
            )
    }

    private func poster(url: String, width: CGFloat) -> some View {
        CachedAsyncImage(url: URL.posterURL(from: url)) { image in
            image.resizable().aspectRatio(2 / 3, contentMode: .fill)
        } placeholder: {
            Rectangle().fill(Color.gray.opacity(0.3))
                .aspectRatio(2 / 3, contentMode: .fill)
                .overlay(Image(systemName: "film").foregroundColor(.gray))
        }
        .frame(width: width, height: width * 1.5)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - 管理追剧

    private var manageSheet: some View {
        NavigationStack {
            List {
                Section("设置") {
                    Toggle(isOn: $store.autoSyncFavorites) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("自动同步收藏到追剧日历")
                            Text("收藏匹配到的电视剧会自动添加到追剧日历")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onChange(of: store.autoSyncFavorites) { _, enabled in
                        if enabled {
                            Task { await checkUpdates(force: false) }
                        }
                    }
                }
                Section("我的追剧") {
                    if store.currentItems.isEmpty {
                        Text("还没有追剧").foregroundStyle(.secondary)
                    }
                    ForEach(store.currentItems) { item in
                        manageRow(name: item.name, pic: item.pic,
                                  icon: "trash", tint: .red) {
                            store.remove(id: item.id)
                        }
                    }
                }
                Section("可导入的剧（本地收藏）") {
                    ForEach(importableFavorites) { favorite in
                        manageRow(name: favorite.vodName, pic: favorite.vodPic,
                                  icon: "plus.circle.fill", tint: AppTheme.primary) {
                            store.add(vodId: favorite.vodId, sourceKey: favorite.sourceKey,
                                      name: favorite.vodName, pic: favorite.vodPic)
                            Task { await checkUpdates(force: false) }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .themedPageBackground()
            .navigationTitle("管理追剧")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { manageOpen = false } label: { GlassToolbarText(title: "完成") }.buttonStyle(.plain)
                }
            }
            .refreshable {
                await checkUpdates(force: true)
            }
        }
    }

    private func manageRow(name: String, pic: String, icon: String, tint: Color,
                           action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            poster(url: pic, width: 44)
            Text(name)
                .font(.headline)
                .lineLimit(1)
            Spacer()
            Button(action: action) {
                Image(systemName: icon)
                    .font(.system(size: 20))
                    .foregroundStyle(tint)
            }
            .buttonStyle(.plain)
        }
        .listRowBackground(Color.clear)
    }

    // MARK: - 更新检查（站源备注 + TMDB 排期）

    /// 自动同步收藏（开关开时）→ 逐项刷新：站源备注对比 + TMDB 排期。
    /// 排期 6 小时内且已有排期时跳过 TMDB（Android staleOnly 口径），
    /// 下拉 force 全刷。最多 3 路并发，单项失败静默。
    @MainActor
    private func checkUpdates(force: Bool) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }

        if store.autoSyncFavorites {
            for favorite in importableFavorites {
                store.add(vodId: favorite.vodId, sourceKey: favorite.sourceKey,
                          name: favorite.vodName, pic: favorite.vodPic)
            }
        }

        let targets = store.currentItems
        guard !targets.isEmpty else { return }
        var index = 0
        while index < targets.count {
            if Task.isCancelled { return }
            let chunk = Array(targets[index..<min(index + 3, targets.count)])
            index += chunk.count
            await withTaskGroup(of: Void.self) { group in
                for item in chunk {
                    group.addTask { @MainActor in
                        await refresh(item: item, force: force)
                    }
                }
            }
        }
    }

    @MainActor
    private func refresh(item: FollowItem, force: Bool) async {
        // 接口隔离：检查中途切接口，B 的站源数据不许写回
        // A 的追剧条目。
        let itemConfigId = item.configId ?? ""
        guard ApiConfig.shared.currentConfigId == itemConfigId else { return }
        // 站源备注（有更新标记）。
        if let source = await ApiConfig.shared.getSource(key: item.sourceKey),
           let info = try? await SourceService.shared.getDetail(sourceBean: source, vodId: item.vodId),
           ApiConfig.shared.currentConfigId == itemConfigId {
            store.applyCheck(id: item.id, newNote: info.note, newPic: info.pic)
        }
        // TMDB 排期：已有排期且 6 小时内同步过则跳过（非强制）。
        let stale = item.syncedAt.map { Date().timeIntervalSince($0) > 6 * 3600 } ?? true
        guard force || stale || item.calendarDays.isEmpty else { return }
        guard let match = await TmdbService.shared.match(name: item.name, year: item.year ?? ""),
              match.mediaType == "tv" else {
            store.applySchedule(id: item.id, tmdbId: 0, schedule: [])
            return
        }
        var schedule: [FollowScheduleEpisode] = []
        for season in (match.seasons ?? []).filter({ $0.seasonNumber > 0 }) {
            let episodes = await TmdbService.shared.seasonEpisodes(match: match, season: season.seasonNumber)
            schedule += episodes.compactMap { episode in
                guard episode.airDate.count >= 10 else { return nil }
                return FollowScheduleEpisode(date: String(episode.airDate.prefix(10)),
                                             season: episode.seasonNumber,
                                             episode: episode.episodeNumber)
            }
        }
        store.applySchedule(id: item.id, tmdbId: match.id, schedule: schedule)
    }
}
