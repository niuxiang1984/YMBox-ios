import AVFoundation
import SwiftUI

// MARK: - 拖动进度预览画面（对齐 Rex「拖动时预览画面」）
//
// Rex 用 FFmpeg 内核解码取帧、系统内核禁用；KSPlayer 2.3.4 只有
// thumbnailImageAtCurrentTime（当前帧），无任意时间取帧 API，第二
// 实例 seek 取帧会干扰 NowPlaying/音频会话，故两引擎统一走
// AVAssetImageGenerator：系统引擎与 KS 的 HLS/MP4 可取帧，MKV 等
// 系统不支持的容器取帧失败静默，只显时间气泡不假装。
// 节流：目标时间变化进入新 5 秒桶或停顿 120ms 才请求，过期结果
// 按代次丢弃；缓存按集（地址）+5 秒桶，上限 60 张 LRU。

@MainActor
final class SeekPreviewThumbnailProvider: ObservableObject {
    /// 当前应显示的预览图；nil 只显时间气泡。
    @Published private(set) var image: PlatformImage?

    private var sourceKey: String = ""
    private var asset: AVAsset?
    private var cache: [Int: PlatformImage] = [:]
    private var cacheOrder: [Int] = []
    private var generation = 0
    private var pendingTask: Task<Void, Never>?
    private var currentGenerator: AVAssetImageGenerator?
    private var lastRequestedBucket: Int?
    /// 当前正拖动的桶；松手清 nil。在途抽帧松手不取消、
    /// 跑完进桶，但完成时 displayBucket 已空/换桶则
    /// 只进桶不上屏。
    private var displayBucket: Int?
    private var lastLogState: String?

    private static let bucketSeconds = 5.0
    private static let cacheLimit = 60

    /// AVAsset 抽帧兜底适用范围：本地文件、回环代理
    /// （网盘/净化/预缓冲，地址可复用）、HLS、MP4/MOV。
    /// 远程直链 MKV 等不兜底：系统解不了且第二连接可能
    /// 消费一次性地址；那类只靠 AE 缓存帧（已播段）。
    static func fallbackEligible(urlString: String) -> Bool {
        guard let url = URL(string: urlString) else { return false }
        if url.isFileURL { return true }
        let ext = url.pathExtension.lowercased()
        // 回环 spider 代理无扩展名（网盘 MKV 常态）：AVAsset
        // 解不了 MKV 容器，旧版按回环放行恒抽帧失败还抢
        // 带宽；只放行可解形态：自家 playlist/direct.mp4，
        // 以及 spider 回环 HLS（localhost:9988/spider/…/*.m3u8，
        // AVAsset 可解 HLS，旧版漏放行连兜底都不试），
        // 其余靠 AE 缓存帧。
        if url.host == "127.0.0.1" || url.host == "localhost" {
            return ["/playlist.m3u8", "/localplaylist.m3u8"]
                .contains(url.path)
                || url.path.hasSuffix("/m3u8")
                || ["m3u8", "m3u", "mp4", "mov", "m4v"].contains(ext)
        }
        if ["m3u8", "m3u", "mp4", "mov", "m4v"].contains(ext) {
            return true
        }
        return urlString.lowercased().contains(".m3u8")
    }

    /// 切集/换线时调用：地址变化清缓存与在途请求。
    func configure(urlString: String, headers: [String: String]) {
        let key = urlString
        guard key != sourceKey else { return }
        sourceKey = key
        generation += 1
        pendingTask?.cancel()
        pendingTask = nil
        currentGenerator?.cancelAllCGImageGeneration()
        currentGenerator = nil
        cache.removeAll()
        cacheOrder.removeAll()
        lastRequestedBucket = nil
        displayBucket = nil
        image = nil
        guard let url = URL(string: urlString), !urlString.isEmpty else {
            asset = nil
            return
        }
        if url.isFileURL {
            asset = AVURLAsset(url: url)
        } else if headers.isEmpty {
            asset = AVURLAsset(url: url)
        } else {
            asset = AVURLAsset(
                url: url,
                options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        }
    }

    /// 松手：不取消在途抽帧，让它跑完进桶，下次拖同
    /// 位置秒出；完成时 displayBucket 已空，只进桶
    /// 不上屏。切集/退出走 configure/cancel 真取消。
    func endScrubbing() {
        displayBucket = nil
    }

    /// 拖动预览目标秒数；nil 且 enabled 表示拖动结束
    /// （同 endScrubbing，松手不取消在途抽帧）；
    /// enabled 为假是开关关，真取消并清图。
    func request(seconds: Double?, enabled: Bool) {
        if seconds == nil, enabled {
            endScrubbing()
            return
        }
        guard enabled, let seconds, seconds.isFinite, seconds >= 0,
              asset != nil else {
            pendingTask?.cancel()
            pendingTask = nil
            displayBucket = nil
            if !enabled { image = nil }
            return
        }
        let bucket = Int(seconds / Self.bucketSeconds)
        displayBucket = bucket
        if let cached = cache[bucket] {
            touch(bucket)
            image = cached
            lastRequestedBucket = bucket
            return
        }
        guard bucket != lastRequestedBucket else { return }
        lastRequestedBucket = bucket
        generation += 1
        let requestGeneration = generation
        pendingTask?.cancel()
        // 停顿 120ms 再取帧：快速拖动只在落点附近请求，
        // 避免每个像素都打一次解码/网络。
        pendingTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled, let self,
                  self.generation == requestGeneration else { return }
            await self.fetch(bucket: bucket, generation: requestGeneration)
        }
    }

    func cancel() {
        generation += 1
        displayBucket = nil
        pendingTask?.cancel()
        pendingTask = nil
        currentGenerator?.cancelAllCGImageGeneration()
        currentGenerator = nil
    }

    private func fetch(bucket: Int, generation requestGeneration: Int) async {
        guard let asset else { return }
        currentGenerator?.cancelAllCGImageGeneration()
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 180)
        generator.requestedTimeToleranceBefore =
            CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter =
            CMTime(seconds: 1, preferredTimescale: 600)
        currentGenerator = generator
        let target = Double(bucket) * Self.bucketSeconds
            + Self.bucketSeconds / 2
        let time = CMTime(seconds: target, preferredTimescale: 600)
        // 抽帧 4 秒封顶：连接慢时不无限等（曾拖动等 20 秒
        // 才报未命中），超时取消生成只显时间气泡。
        let cgImage: CGImage? = await withTaskGroup(
            of: CGImage?.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    generator.generateCGImagesAsynchronously(
                        forTimes: [NSValue(time: time)]
                    ) { _, cgImage, _, result, error in
                        if result != .succeeded, let error {
                            Task { @MainActor [weak self] in
                                self?.logOnce("错误",
                                    "AVAsset抽帧错误 \(error.localizedDescription)")
                            }
                        }
                        continuation.resume(
                            returning: result == .succeeded
                                ? cgImage : nil)
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                generator.cancelAllCGImageGeneration()
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard generation == requestGeneration else { return }
        currentGenerator = nil
        guard let cgImage else {
            logOnce("失败", "AVAsset抽帧失败 \(Int(target))s")
            // 取帧失败（MKV 等容器/网络）：保留上一张或只显时间，
            // 不闪烁；本次拖动同桶不重复请求。松手后才失败的
            // 清记录，下次拖同位置可重试，不被旧失败堵住。
            if displayBucket != bucket {
                lastRequestedBucket = nil
            }
            return
        }
        logOnce("命中", "AVAsset抽帧命中 \(Int(target))s")
        let preview = Self.platformImage(cgImage)
        // 松手后跑完的也进桶；仅仍在拖同一桶才上屏。
        store(preview, bucket: bucket)
        if displayBucket == bucket {
            image = preview
        }
    }

    private func logOnce(_ state: String, _ line: String) {
        guard lastLogState != state else { return }
        lastLogState = state
        AppDiagnosticStore.shared.appendSeekPreviewNote(line)
    }

    private func store(_ preview: PlatformImage, bucket: Int) {
        cache[bucket] = preview
        touch(bucket)
        while cacheOrder.count > Self.cacheLimit {
            let evicted = cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }

    private func touch(_ bucket: Int) {
        cacheOrder.removeAll { $0 == bucket }
        cacheOrder.append(bucket)
    }

    private static func platformImage(_ cgImage: CGImage) -> PlatformImage {
        #if os(macOS)
        return NSImage(
            cgImage: cgImage,
            size: NSSize(width: cgImage.width, height: cgImage.height))
        #else
        return UIImage(cgImage: cgImage)
        #endif
    }
}

/// 预览窗口：160×90 圆角、描边+阴影，拖动预览开关开时
/// 拖动显（关时调用方连小窗一起不渲染）；有预览图显图，
/// 无图显暗色占位，时间胶囊恒叠图内底部。
struct SeekPreviewThumbnailView: View {
    let image: PlatformImage?
    let seconds: Double

    var body: some View {
        ZStack(alignment: .bottom) {
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 160, height: 90)
                    .clipped()
            } else {
                Color.black.opacity(0.72)
                    .frame(width: 160, height: 90)
                    .overlay {
                        Image(systemName: "photo")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(.white.opacity(0.45))
                    }
            }
            Text(seconds.durationString)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.65), in: Capsule())
                .padding(.bottom, 5)
        }
        .frame(width: 160, height: 90)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.white.opacity(0.35), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
        .allowsHitTesting(false)
    }
}

private extension Image {
    init(platformImage: PlatformImage) {
        #if os(macOS)
        self.init(nsImage: platformImage)
        #else
        self.init(uiImage: platformImage)
        #endif
    }
}
