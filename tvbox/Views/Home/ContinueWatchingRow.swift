import SwiftUI
import SwiftData

/// 继续观看：历史最多 12 条，16:9 卡约半屏宽，
/// 左下「看到 mm:ss」胶囊，图下片名 + 第x集·x小时前。
/// 字段来源 VodRecord：dataJson(VodPlaybackState: episodeIndex/progressSeconds)、
/// playNote、updateTime；缺续播状态时降级用 playNote，皆缺只显示相对时间。
struct ContinueWatchingRow: View {
    @Environment(\.homeHeroTextColor) private var heroTextColor
    @Environment(\.homePushAction) private var pushAction
    /// 长按删除单条历史（连带记录-历史，同一份 VodRecord）。
    @Environment(\.modelContext) private var modelContext
    /// 容器宽（首页传入），卡宽约半屏。
    var containerWidth: CGFloat = 390
    @Query(sort: \VodRecord.updateTime, order: .reverse)
    private var records: [VodRecord]
    /// 当前集剧照（元数据）：vodId → still URL，缺失回退海报。
    @State private var stillURLs: [String: URL] = [:]

    var body: some View {
        let items = Array(records.prefix(12))
        Group {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HomeSectionHeader(title: "继续观看")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(items) { item in
                            // 程序化入栈而非值型 NavigationLink：懒加载行里
                            // 详情自绘返回弹出后链接激活态不重置，第二次点
                            // 同卡无反应（真机 2026-12-12）。
                            Button {
                                pushAction?.pushVideo(video(from: item))
                            } label: {
                                card(item, width: cardWidth)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) {
                                    deleteRecord(item)
                                } label: {
                                    Label("删除记录", systemImage: "trash")
                                }
                            }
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

    /// 删除单条历史：VodRecord 与记录-历史同一份，删掉两处一起消失。
    private func deleteRecord(_ item: VodRecord) {
        stillURLs[item.vodId] = nil
        modelContext.delete(item)
        do {
            try modelContext.save()
        } catch {
            print("删除历史记录失败: \(error)")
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

    /// 竖屏约半屏一张（两列），宽屏上限 260。
    private var cardWidth: CGFloat {
        min(260, max(150, (containerWidth - 16 * 2 - 12) / 2))
    }

    private func card(_ item: VodRecord, width: CGFloat) -> some View {
        let state = playbackState(from: item)
        return VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                CachedAsyncImage(url: stillURLs[item.vodId] ?? URL.posterURL(from: item.vodPic)) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    Rectangle().fill(Color.primary.opacity(0.08))
                        .overlay(Image(systemName: "film.fill").foregroundStyle(.secondary))
                }
                .frame(width: width, height: width * 9 / 16)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 12))

                if let label = progressLabel(item, state: state) {
                    Text(label)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.65), in: Capsule())
                        .padding(8)
                }
            }
            Text(item.vodName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(heroTextColor ?? Color.primary)
                .lineLimit(1)
            Text(subtitle(item, state: state))
                .font(.system(size: 12))
                .foregroundStyle((heroTextColor ?? Color.secondary).opacity(heroTextColor == nil ? 1 : 0.75))
                .lineLimit(1)
        }
        .frame(width: width, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func progressLabel(_ item: VodRecord, state: VodPlaybackState?) -> String? {
        if let state, state.progressSeconds > 0 {
            return "看到 \(Self.timeText(state.progressSeconds))"
        }
        let note = item.playNote.trimmingCharacters(in: .whitespaces)
        return note.isEmpty ? nil : note
    }

    private func subtitle(_ item: VodRecord, state: VodPlaybackState?) -> String {
        let ago = Self.relativeText(item.updateTime)
        if state != nil {
            return "第\(displayEpisodeNumber(item, state: state))集 · \(ago)"
        }
        return ago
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
