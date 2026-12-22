import SwiftUI
import SwiftData
#if os(iOS)
import UIKit
#endif

/// 继续观看：历史最多 12 条，16:9 卡。iPad 对齐 Rex
/// （2026-12-18 截图口径）：左下裸文字「看到 mm:ss」+
/// 贴图底进度条，图下第一行片名 + 第x季·第x集（灰字
/// 同行），第二行左相对时间、右「···」菜单，标题右侧
/// 只显「›」进历史。手机保持原样（用户同日明确只改
/// iPad）：标题右侧无入口，「看到」黑胶囊无进度条，
/// 图下片名一行、「第x集 · 时间」一行，无菜单。
/// 字段来源 VodRecord：dataJson(VodPlaybackState: episodeIndex/progressSeconds)、
/// playNote、updateTime；缺续播状态时降级用 playNote，皆缺只显示相对时间。
struct ContinueWatchingRow: View {
    @Environment(\.homeHeroTextColor) private var heroTextColor
    @Environment(\.homePushAction) private var pushAction
    @Environment(\.modelContext) private var modelContext
    /// 容器宽（首页传入）：iPad 卡宽按竖 3/横 4 整齐
    /// 排满算，手机约半屏。
    var containerWidth: CGFloat = 390
    /// 容器高（首页传入），判横竖屏定一排张数。
    var containerHeight: CGFloat = 800
    @Query(sort: \VodRecord.updateTime, order: .reverse)
    private var allRecords: [VodRecord]
    @StateObject private var apiConfig = ApiConfig.shared
    /// 接口隔离：只显示当前接口的历史（旧全局记录迁移认领后同口径）。
    private var records: [VodRecord] {
        allRecords.filter {
            $0.configId == apiConfig.currentConfigId
        }
    }
    /// 当前集剧照（元数据）：vodId → still URL，缺失回退海报。
    @State private var stillURLs: [String: URL] = [:]

    private var isPadDevice: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad
        #else
        return false
        #endif
    }

    var body: some View {
        let items = Array(records.prefix(12))
        Group {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                // iPad 标题右侧只显「›」进历史；手机原样
                // 右侧无入口。
                if isPadDevice {
                    HomeSectionHeader(title: "继续观看",
                                      onAll: { pushAction?.pushHistory() },
                                      chevronOnly: true)
                } else {
                    HomeSectionHeader(title: "继续观看")
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(items) { item in
                            // 程序化入栈而非值型 NavigationLink：懒加载行里
                            // 详情自绘返回弹出后链接激活态不重置，第二次点
                            // 同卡无反应（真机 2026-12-12）。
                            card(item, width: cardWidth)
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
        }
        .task(id: records.prefix(12).map(\.vodId).joined(separator: ",")) {
            await loadStills()
        }
    }

    private func loadStills() async {
        for item in records.prefix(12) where stillURLs[item.vodId] == nil {
            guard let match = await TmdbService.shared.match(
                name: item.vodName, year: "") else { continue }
            let state = playbackState(from: item)
            let episode = displayEpisodeNumber(item, state: state)
            let episodes = await TmdbService.shared.seasonEpisodes(
                match: match, season: state?.seasonNumber ?? 1)
            if let still = episodes.first(where: {
                $0.episodeNumber == episode
            })?.stillPath,
               let url = TmdbSettings.imageURL(path: still, size: "w500") {
                stillURLs[item.vodId] = url
            }
        }
    }

    /// 卡宽（用户 2026-12-18）：iPad 自适应大小，竖屏
    /// 一排基本 3 个、横屏 4 个，按边距 16×2 + 间距
    /// 12×(n−1) 整齐排满、右缘同距 16 无 peek；公式与
    /// Hero 首屏几何共用。手机约半屏一张不变。
    private var cardWidth: CGFloat {
        HeroCarouselView.continueCardWidth(
            containerWidth: containerWidth,
            isPad: isPadDevice,
            isWide: containerWidth > containerHeight)
    }

    private func card(_ item: VodRecord, width: CGFloat) -> some View {
        let state = playbackState(from: item)
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                pushAction?.pushVideo(video(from: item))
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    ZStack(alignment: .bottomLeading) {
                        CachedAsyncImage(
                            url: stillURLs[item.vodId]
                                ?? URL.posterURL(from: item.vodPic),
                            keepPreviousOnURLChange: true,
                            previewURLs: [URL.posterURL(from: item.vodPic)]
                                .compactMap { $0 }
                        ) { image in
                            image.resizable().aspectRatio(contentMode: .fill)
                        } placeholder: {
                            Rectangle().fill(Color.primary.opacity(0.08))
                                .overlay(Image(systemName: "film.fill").foregroundStyle(.secondary))
                        }
                        .frame(width: width, height: width * 9 / 16)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                        if isPadDevice {
                            // iPad Rex 口径：裸文字压图左下
                            // （无胶囊底），进度条贴图底、
                            // 左右留边。
                            VStack(alignment: .leading, spacing: 5) {
                                if let label = progressLabel(item, state: state) {
                                    Text(label)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.white)
                                        .shadow(color: .black.opacity(0.55),
                                                radius: 3, y: 1)
                                }
                                if let fraction = progressFraction(state) {
                                    GeometryReader { geometry in
                                        ZStack(alignment: .leading) {
                                            Capsule().fill(Color.white.opacity(0.35))
                                            Capsule().fill(Color.white)
                                                .frame(width: geometry.size.width
                                                       * fraction)
                                        }
                                    }
                                    .frame(height: 2.5)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.bottom, 8)
                            .frame(width: width, alignment: .leading)
                        } else if let label = progressLabel(item, state: state) {
                            // 手机原样：黑胶囊压图左下，无进度条。
                            Text(label)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.65),
                                            in: Capsule())
                                .padding(8)
                        }
                    }
                    if isPadDevice {
                        // iPad 第一行：片名 + 第x季·第x集灰字同行。
                        HStack(spacing: 6) {
                            Text(item.vodName)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(heroTextColor ?? Color.primary)
                                .lineLimit(1)
                            if let episodeText = episodeText(item, state: state) {
                                Text(episodeText)
                                    .font(.system(size: 12))
                                    .foregroundStyle((heroTextColor ?? Color.secondary)
                                        .opacity(heroTextColor == nil ? 1 : 0.75))
                                    .lineLimit(1)
                                    .layoutPriority(-1)
                            }
                        }
                    } else {
                        // 手机原样：片名一行、「第x集 · 时间」一行。
                        Text(item.vodName)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(heroTextColor ?? Color.primary)
                            .lineLimit(1)
                        Text(phoneSubtitle(item, state: state))
                            .font(.system(size: 12))
                            .foregroundStyle((heroTextColor ?? Color.secondary)
                                .opacity(heroTextColor == nil ? 1 : 0.75))
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isPadDevice {
                // iPad 第二行：左相对时间、右「···」菜单。
                HStack(spacing: 0) {
                    Text(Self.relativeText(item.updateTime))
                        .font(.system(size: 12))
                        .foregroundStyle((heroTextColor ?? Color.secondary)
                            .opacity(heroTextColor == nil ? 1 : 0.75))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Menu {
                        Button(role: .destructive) {
                            modelContext.delete(item)
                            try? modelContext.save()
                        } label: {
                            Label("删除记录", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle((heroTextColor ?? Color.secondary)
                                .opacity(heroTextColor == nil ? 1 : 0.75))
                            .frame(width: 28, height: 18)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("\(item.vodName)更多操作")
                }
            }
        }
        .frame(width: width, alignment: .leading)
    }

    /// 手机原副标题：「第x集 · 相对时间」，无续播状态
    /// 只显相对时间（不带季数）。
    private func phoneSubtitle(_ item: VodRecord,
                               state: VodPlaybackState?) -> String {
        let relative = Self.relativeText(item.updateTime)
        guard state != nil else { return relative }
        let episode = displayEpisodeNumber(item, state: state)
        return "第\(episode)集 · \(relative)"
    }

    private func progressFraction(_ state: VodPlaybackState?) -> CGFloat? {
        guard let state, state.progressSeconds > 0,
              let duration = state.durationSeconds, duration > 0 else {
            return nil
        }
        return min(max(state.progressSeconds / duration, 0), 1)
    }

    private func episodeText(_ item: VodRecord,
                             state: VodPlaybackState?) -> String? {
        guard state != nil else { return nil }
        let episode = displayEpisodeNumber(item, state: state)
        if let season = state?.seasonNumber, season > 0 {
            return "第\(season)季 · 第\(episode)集"
        }
        return "第\(episode)集"
    }

    private func progressLabel(_ item: VodRecord, state: VodPlaybackState?) -> String? {
        if let state, state.progressSeconds > 0 {
            return "看到 \(Self.timeText(state.progressSeconds))"
        }
        let note = item.playNote.trimmingCharacters(in: .whitespaces)
        return note.isEmpty ? nil : note
    }

    /// 显示集号用解析集号（S01E01→第1集），不用列表序号：
    /// 资源列表可乱序（28,29,30,1,2…，第1集在列表第4个
    /// 曾误显第4集，用户 2026-12-17）。新记录存有
    /// episodeNumber；旧记录从集名/playNote 再解析
    /// （playNote 尾部进度时间先剥掉防数字拼接误解析）。
    private func displayEpisodeNumber(_ item: VodRecord,
                                      state: VodPlaybackState?) -> Int {
        if let number = state?.episodeNumber, number > 0 { return number }
        for source in [state?.episodeName, item.playNote] {
            guard var text = source?.trimmingCharacters(in: .whitespaces),
                  !text.isEmpty else { continue }
            text = text.replacingOccurrences(
                of: #"\s+\d+:\d{2}(:\d{2})?$"#,
                with: "", options: .regularExpression)
            if let number = DetailEpisodeSheet.extractEpisodeNumber(from: text),
               number > 0 {
                return number
            }
        }
        return (state?.episodeIndex ?? 0) + 1
    }

    private func playbackState(from item: VodRecord) -> VodPlaybackState? {
        guard let data = item.dataJson.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(VodPlaybackState.self, from: data)
    }

    private func video(from item: VodRecord) -> Movie.Video {
        Movie.Video(id: item.vodId, name: item.vodName, pic: item.vodPic, sourceKey: item.sourceKey)
    }

    static func timeText(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    static func relativeText(_ date: Date) -> String {
        let interval = Date().timeIntervalSince(date)
        if interval < 60 { return "刚刚" }
        if interval < 3600 { return "\(Int(interval / 60))分钟前" }
        if interval < 86400 { return "\(Int(interval / 3600))小时前" }
        if interval < 86400 * 30 { return "\(Int(interval / 86400))天前" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日"
        return formatter.string(from: date)
    }
}
