import SwiftUI

/// 左下媒体徽章行（对齐 YMBox Android PlayerBadges.PlayerBadgeRow）：
/// Logo 下方一排，高度 22（字号量级 ×1.5 的 iOS 适配），间距 4，
/// 图标只约束高度、宽度按自身比例、上限高 ×6。
/// 图标为 SVG 真渲染图（BadgeSVGRenderer）；渲染失败的徽章隐藏，
/// 不显文字徽章；全部失败整行不占高。
struct BadgeRowView: View {
    /// 匹配候选串（片源元数据 + 标题 + 分辨率 + 原始地址 + 运行时事实）。
    let sources: [String]

    @ObservedObject private var store = BadgeStore.shared
    @State private var badges: [MediaBadge] = []
    @State private var images: [String: PlatformImage] = [:]
    @State private var finishedLoading = false

    private var taskKey: String {
        Self.stableTaskKey(sources: sources, revision: store.revision)
    }

    /// 稳定键：抹掉候选里的易变数值（遥测码率/帧率/音频码率
    /// 逐秒抖动）。旧版候选一变就重启 .task，匹配+串行渲染
    /// 被反复取消，徽章永远落不了地、诊断永远「匹配中」。
    /// 真正的事实变化（分辨率/编码/声道/标题）仍触发重匹配，
    /// 匹配本身仍用完整候选。
    static func stableTaskKey(sources: [String], revision: Int) -> String {
        let volatile = try? NSRegularExpression(
            pattern: #"[0-9]+(\.[0-9]+)?\s*(Mbps|kbps|fps)"#,
            options: [.caseInsensitive])
        let normalized = sources.map { source -> String in
            guard let volatile else { return source }
            return volatile.stringByReplacingMatches(
                in: source,
                range: NSRange(source.startIndex..., in: source),
                withTemplate: "")
        }
        return normalized.joined(separator: "\u{1}") + "|\(revision)"
    }

    var body: some View {
        Group {
            if !badges.isEmpty, !(finishedLoading && images.isEmpty) {
                HStack(alignment: .bottom, spacing: 4) {
                    ForEach(badges) { badge in
                        if let image = images[badge.id] {
                            badgeImage(image, name: badge.name)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: 22, alignment: .bottomLeading)
                .clipped()
            }
        }
        .task(id: taskKey) {
            // 独立任务渲染：控制栏隐藏/播放失败使本行卸载时
            // .task 取消曾把渲染与诊断一起杀掉，诊断永远停在
            // 「待渲染」、本地图标也上不了屏。命中即渲染，
            // 不随视图生命周期取消。
            let sources = sources
            Task { @MainActor in
                await reload(sources: sources)
            }
        }
    }

    @ViewBuilder
    private func badgeImage(_ image: PlatformImage, name: String) -> some View {
        #if os(macOS)
        Image(nsImage: image)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(height: 22)
            .frame(maxWidth: 132, alignment: .leading)
            .accessibilityLabel(name)
        #else
        Image(uiImage: image)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(height: 22)
            .frame(maxWidth: 132, alignment: .leading)
            .accessibilityLabel(name)
        #endif
    }

    private func reload(sources: [String]) async {
        finishedLoading = false
        let result = await BadgeStore.shared.match(candidates: sources)
        let matched = result.badges
        badges = matched
        // 已缓存图先出，缺的并发取图：渲染器内部串行渲染，
        // 但下载并发——旧版逐枚 await，一枚死服务器图标
        // （8s×2）堵住后面所有本地图标。
        var loaded: [String: PlatformImage] = [:]
        for badge in matched {
            if let image = images[badge.id] {
                loaded[badge.id] = image
            }
        }
        images = loaded
        // 本地图标优先渲染上屏，远程死服务器图标不堵本地。
        let missing = matched.filter { loaded[$0.id] == nil }
            .sorted { a, b in
                let la = BadgeSVGRenderer.localIconFileName(from: a.imageURL)
                    .map { BadgeSVGRenderer.bundledIconData(fileName: $0) != nil } ?? false
                let lb = BadgeSVGRenderer.localIconFileName(from: b.imageURL)
                    .map { BadgeSVGRenderer.bundledIconData(fileName: $0) != nil } ?? false
                return la && !lb
            }
        if !missing.isEmpty {
            let box = BadgeImageBox()
            await withTaskGroup(of: Void.self) { group in
                for badge in missing {
                    group.addTask {
                        if let image = await BadgeSVGRenderer.shared
                            .image(for: badge.imageURL) {
                            box.store(image, id: badge.id)
                            box.markReady(badge.id)
                        } else {
                            box.markFailed()
                        }
                    }
                }
                // 合并已就绪图（取图并发、合并在主线程）。
                var drained = 0
                while drained < missing.count {
                    // 不因视图卸载取消：渲染跑完写诊断。
                    let ready = box.drain()
                    for (id, image) in ready {
                        if let image { images[id] = image }
                    }
                    drained += ready.count
                    if drained < missing.count {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                }
            }
            for (id, image) in box.drain() {
                if let image { images[id] = image }
            }
        }
        finishedLoading = true
        // 渲染结果进诊断：命中/渲染/行显示数、本地图标、
        // 失败名与断点（按代次续写，不被旧任务覆盖）。
        let localCount = matched.filter { badge in
            BadgeSVGRenderer.localIconFileName(from: badge.imageURL)
                .map { BadgeSVGRenderer.bundledIconData(fileName: $0) != nil }
                ?? false
        }.count
        let failed = matched.filter { images[$0.id] == nil }
        let breakpoint: String
        if matched.isEmpty {
            breakpoint = "断点: 无命中，行不显示"
        } else if images.isEmpty {
            breakpoint = "断点: 命中但渲染全失败，行不显示"
        } else if !failed.isEmpty {
            breakpoint = "断点: 部分图标渲染失败"
        } else {
            breakpoint = "断点: 正常显示"
        }
        let perBadge = matched.map { badge in
            "· \(badge.name) [\(badge.groupId)] "
                + "\(URL(string: badge.imageURL)?.lastPathComponent ?? badge.imageURL) "
                + "host=\(URL(string: badge.imageURL)?.host ?? "?") "
                + (images[badge.id] != nil ? "显示" : "未显示")
                + " · " + BadgeSVGRenderer.shared.outcome(for: badge.imageURL)
        }.joined(separator: "\n")
        BadgeStore.shared.appendRenderDiagnostic(
            generation: result.generation,
            text: "渲染 \(images.count)/\(matched.count)"
                + " · 行显示 \(images.count)"
                + " · 本地图标 \(localCount)"
                + "（可读 \(BadgeSVGRenderer.bundledIconCount)/27）"
                + " · 网络图标 \(matched.count - localCount)"
                + (failed.isEmpty ? ""
                   : " · 失败 \(failed.map(\.name).joined(separator: ","))")
                + "\n" + breakpoint
                + (perBadge.isEmpty ? "" : "\n逐枚:\n" + perBadge))
    }
}

/// 并发取图结果盒（PlatformImage 非 Sendable，任务组只回 Void，
/// 图经锁盒回主线程合并）。
private final class BadgeImageBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: PlatformImage] = [:]
    private var ready: [String] = []
    private var failed = 0

    func store(_ image: PlatformImage, id: String) {
        lock.lock()
        storage[id] = image
        lock.unlock()
    }

    func markReady(_ id: String) {
        lock.lock()
        ready.append(id)
        lock.unlock()
    }

    func markFailed() {
        lock.lock()
        failed += 1
        lock.unlock()
    }

    /// 取走已就绪图；失败计数以空图占位计入完成数。
    func drain() -> [(String, PlatformImage?)] {
        lock.lock()
        defer { lock.unlock() }
        var out: [(String, PlatformImage?)] = ready.map {
            ($0, storage[$0])
        }
        ready.removeAll()
        while failed > 0 {
            failed -= 1
            out.append(("", nil))
        }
        return out
    }
}
