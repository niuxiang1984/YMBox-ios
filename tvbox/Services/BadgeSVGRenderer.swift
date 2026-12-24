import Foundation
import WebKit
import CryptoKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 徽章 SVG 真渲染（用户明确不要文字兜底）：徽章图全是 .svg，
/// iOS 原生不支持，用共享 WKWebView 串行渲染成透明底高清图，
/// 内存 + 磁盘（Caches/BadgeSVG）缓存。下载/渲染失败重试一次，
/// 仍失败返回 nil，调用方隐藏该枚（不显文字徽章）。
///
/// 本地优先（对齐 YMBox-TV MediaBadgeIconLoader）：通用徽章
/// 78 枚（心悦包前 78 条：分辨率/来源/动态范围/编码/音频/
/// 字幕语言/容器）全随包内置 Resources/BadgeIcons，按 URL
/// 文件名命中直接读本地 SVG 渲染、不联网（心悦包 97% 图标在
/// 不可达的 agentos 服务器上，常用徽章不能陪葬；原缺的 51 枚
/// 如简中 zhcn/3D three/MP4 mp4 为同风格自绘白框字徽章）；
/// 发布组等长尾未命中才联网 + 磁盘缓存。
/// 下载在串行渲染链之外并发进行，死服务器的超时不再堵住后面
/// 的徽章；空白快照判失败且不入缓存（旧版离屏快照若产出空白
/// 图会被磁盘缓存永久保存，徽章永远不显）。
@MainActor
final class BadgeSVGRenderer {
    static let shared = BadgeSVGRenderer()

    /// 渲染目标高度（pt）：显示高 22 的 3 倍图。
    private static let renderHeight: CGFloat = 66
    /// 宽度上限（对齐 Android widthIn max = height * 6，显示口径）。
    private static let maxAspect: CGFloat = 6

    private var memoryCache: [String: PlatformImage] = [:]
    private var failedAt: [String: Date] = [:]
    /// 逐枚图标最近一次取图结果（诊断用）：来源
    /// 本地/内存缓存/磁盘缓存/远程 + 成败原因。
    private var lastOutcomes: [String: String] = [:]



    func outcome(for urlString: String) -> String {
        lastOutcomes[urlString.trimmingCharacters(
            in: .whitespacesAndNewlines)] ?? "未取图"
    }
    /// 串行链：渲染逐个进行，不阻塞播放、不并发抢 WebView。
    private var chain: Task<PlatformImage?, Never>?
    private var webView: WKWebView?
    private var idleReleaseTask: Task<Void, Never>?
    private let navDelegate = BadgeSVGNavDelegate()

    private init() {}

    /// 取徽章图（本地内置 > 内存/磁盘缓存 > 联网；失败重试
    /// 一次后 nil）。
    func image(for urlString: String) async -> PlatformImage? {
        let key = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, URL(string: key) != nil else {
            lastOutcomes[key] = "失败: 图标地址无效"
            return nil
        }

        // 本地优先：78 枚通用图标另有预渲染 PNG 随包
        // （BadgeIcons/*.png，高 66），直接解码上屏，
        // 不经 WKWebView 快照链——真机徽章命中却整行不显，
        // 断点在快照渲染/视图生命周期，预渲染图绕开整条链。
        if let fileName = Self.localIconFileName(from: key),
           let png = Self.bundledPNGData(fileName: fileName),
           let image = PlatformImage(data: png),
           Self.hasVisiblePixels(image) {
            lastOutcomes[key] = "本地预渲染PNG·\(Int(image.size.width))x\(Int(image.size.height))"
            return image
        }
        // 本地 SVG 次之：文件名命中内置 78 枚直接读本地，
        // 不联网、不读旧磁盘缓存（旧缓存可能是空白图）。
        // 缓存键带 local: 前缀，与联网图分开。
        if let fileName = Self.localIconFileName(from: key),
           let data = Self.bundledIconData(fileName: fileName) {
            let localKey = "local:\(fileName)"
            if let cached = memoryCache[localKey] {
                lastOutcomes[key] = "本地内置·内存缓存命中"
                return cached
            }
            if let disk = Self.readDiskCache(key: localKey) {
                memoryCache[localKey] = disk
                lastOutcomes[key] = "本地内置·磁盘缓存命中"
                return disk
            }
            if let image = await renderQueued(data: data, cacheKey: localKey,
                                              normalize: false) {
                lastOutcomes[key] = "本地内置·渲染成功"
                return image
            }
            lastOutcomes[key] = "本地内置渲染失败，转远程"
            // 本地渲染失败再试联网同名图（不直接放弃）。
        }

        if let cached = memoryCache[key] {
            lastOutcomes[key] = "远程·内存缓存命中"
            return cached
        }
        if let disk = Self.readDiskCache(key: key) {
            memoryCache[key] = disk
            lastOutcomes[key] = "远程·磁盘缓存命中"
            return disk
        }
        if let failed = failedAt[key],
           Date().timeIntervalSince(failed) < 60 {
            lastOutcomes[key] = "失败: 60秒失败冷却中"
            return nil
        }
        // 下载在渲染链外并发且只试一次、4s 超时：旧版 8s×2
        // 一枚死链图标拖住整行完成与诊断导出十几秒，本地图标
        // 早已上屏却等不到汇总。失败有 60s 冷却，下次匹配再试。
        guard let url = URL(string: key) else { return nil }
        let result = await Self.download(url: url)
        let data = result.data
        let downloadNote = result.note
        guard let data else {
            failedAt[key] = Date()
            lastOutcomes[key] = "失败: 远程" + downloadNote
            return nil
        }
        let image = await renderQueued(data: data, cacheKey: key)
        if image == nil {
            failedAt[key] = Date()
            lastOutcomes[key] = "失败: 远程下载成功（\(data.count)字节）但渲染失败/空白"
        } else {
            failedAt[key] = nil
            lastOutcomes[key] = "远程·下载渲染成功（\(data.count)字节）"
        }
        return image
    }

    /// TMDB SVG logo 渲染入口（图片加载层统一调用，
    /// 详情/Hero/播放器 logo 渲染点自动可显 SVG）：
    /// 按长边 maxLongEdge 定画布（徽章的 66 高/归一化
    /// 裁边口径不适用于 logo 大图），不裁边不归一化，
    /// 透明底原样。cacheKey 须含尺寸档位防串档。
    func image(forSVGData data: Data, cacheKey: String,
               maxLongEdge: CGFloat) async -> PlatformImage? {
        if let cached = memoryCache[cacheKey] { return cached }
        if let disk = Self.readDiskCache(key: cacheKey) {
            memoryCache[cacheKey] = disk
            return disk
        }
        let aspect = Self.aspectRatio(svgData: data)
        let cappedAspect = min(max(aspect, 0.1), 16)
        let height = aspect > 1
            ? max(48, maxLongEdge / cappedAspect)
            : maxLongEdge
        return await renderQueued(data: data, cacheKey: cacheKey,
                                  normalize: false,
                                  targetHeight: height,
                                  maxAspect: 16)
    }

    /// 手动清图片缓存时一并清 SVG 渲染图（内存 + 磁盘）：
    /// 本地徽章下次取图重渲染，远程徽章/logo 重下载。
    func clearRenderedCache() {
        memoryCache.removeAll()
        failedAt.removeAll()
        lastOutcomes.removeAll()
        guard let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first
        else { return }
        let dir = caches.appendingPathComponent("BadgeSVG",
                                                isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    /// 串行渲染一段 SVG/位图数据（渲染逐个进行，不并发抢
    /// WebView）；成功写内存 + 磁盘缓存，失败重试一次。
    /// targetHeight/maxAspect 默认徽章口径（高 66、宽上限
    /// 高×6），logo 入口传大图口径。
    private func renderQueued(data: Data,
                              cacheKey: String,
                              normalize: Bool = true,
                              targetHeight: CGFloat = BadgeSVGRenderer.renderHeight,
                              maxAspect: CGFloat = BadgeSVGRenderer.maxAspect) async -> PlatformImage? {
        if let cached = memoryCache[cacheKey] { return cached }
        // 个别包 imageURL 实际是位图：能直接解码就直出。
        if !Self.looksLikeSVG(data), let raw = PlatformImage(data: data),
           Self.hasVisiblePixels(raw) {
            let image = normalize ? Self.normalizedForDisplay(raw) : raw
            memoryCache[cacheKey] = image
            Self.writeDiskCache(key: cacheKey, image: image)
            return image
        }
        guard Self.looksLikeSVG(data) else { return nil }
        let previous = chain
        let task = Task<PlatformImage?, Never> { @MainActor [weak self] in
            _ = await previous?.value
            guard let self else { return nil }
            if let cached = self.memoryCache[cacheKey] { return cached }
            for attempt in 0..<2 {
                if attempt > 0 {
                    // 首试失败多为窗口未就绪/快照空白，隔一拍
                    // 再试，旧版立即重试同样条件再失败一次。
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                if let image = await self.renderOnce(svgData: data,
                                                     normalize: normalize,
                                                     targetHeight: targetHeight,
                                                     maxAspect: maxAspect) {
                    self.memoryCache[cacheKey] = image
                    Self.writeDiskCache(key: cacheKey, image: image)
                    return image
                }
            }
            return nil
        }
        chain = task
        let result = await task.value
        scheduleIdleRelease()
        return result
    }

    // MARK: - 本地内置图标

    /// URL 文件名（去 query/fragment、百分号解码；对齐 TV
    /// fileNameOf）。只认 .svg，避免同名位图误命中。
    nonisolated static func localIconFileName(from urlString: String) -> String? {
        var value = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cut = value.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            value = String(value[..<cut])
        }
        let name = value.components(separatedBy: "/").last ?? ""
        let decoded = name.removingPercentEncoding ?? name
        guard decoded.lowercased().hasSuffix(".svg"), decoded.count > 4
        else { return nil }
        return decoded
    }

    /// 随包 75 枚通用图标 SVG 文件名（hdr-x/hdr10-c/hdr10p-c 三枚大 SVG 已删，只留预渲染 PNG）（诊断逐枚验可读，定位打包
    /// 方式变化导致整批失效；与 Resources/BadgeIcons 一一对应）。
    nonisolated static let bundledIconNames = [
        "1080p-a.svg", "480p-b.svg", "4Kx-1.svg", "5.1-d.svg",
        "7.1-d.svg", "720p-b.svg", "8k.svg", "aac.svg",
        "av1.svg", "avc-1.svg", "bdrip.svg", "bit10.svg",
        "bit12.svg", "bit8.svg", "blu-raydisc.svg", "ch512.svg",
        "ch514.svg", "ch714.svg", "complete.svg", "director.svg",
        "dolby-atmos-x.svg", "dolby-digital-x.svg",
        "dolby-digitalplus-x.svg", "dolby-vision-x.svg",
        "dts-hd-ma.svg", "dts-hd.svg", "dts-x.svg", "dts.svg",
        "dual.svg", "dvd.svg", "en.svg", "flac.svg",
        "guopei.svg",
        "hdrvivid.svg", "hdrip.svg", "hdtv.svg", "hevc-1.svg",
        "hfr.svg", "highbit.svg", "hlg.svg", "hot.svg",
        "imax-e.svg", "imax.svg", "iso.svg", "jp.svg",
        "kr.svg", "lossless.svg", "lpcm.svg", "mkv.svg",
        "mp4.svg", "nosub.svg", "P5-b.svg", "P7-b.svg",
        "P8-b.svg", "remux.svg", "sdr-a.svg", "subemb.svg",
        "subeng.svg", "subext.svg", "subfx.svg", "subin.svg",
        "taipei.svg", "three.svg", "true-hd-1.svg", "u-hd-blu-ray.svg",
        "uncut.svg", "vvc.svg", "webdl.svg", "webrip.svg",
        "yue.svg", "zhcn.svg", "zhencai.svg", "zhsub.svg",
        "zhsuben.svg", "zhtw.svg",
    ]

    private nonisolated static let bundledLock = NSLock()
    // mutable stored property 不能标 nonisolated；两处缓存的
    // 全部读写都在 bundledLock 内，故 nonisolated(unsafe)。
    private nonisolated(unsafe) static var bundledCache: [String: Data] = [:]
    private nonisolated(unsafe) static var bundledCountCache: Int?

    /// 75 枚中实际可读数（诊断用，结果缓存）。
    nonisolated static var bundledIconCount: Int {
        bundledLock.lock()
        let cached = bundledCountCache
        bundledLock.unlock()
        if let cached { return cached }
        let count = bundledIconNames.filter {
            bundledIconData(fileName: $0) != nil
        }.count
        bundledLock.lock()
        bundledCountCache = count
        bundledLock.unlock()
        return count
    }

    /// 读内置图标（Resources/BadgeIcons folder 资源；兜底包根
    /// 目录，防打包方式变化时整批失效）。结果缓存，旧版每次
    /// 调用都读盘+扫 SVG，诊断里逐枚调用也在主线程读盘。
    nonisolated static func bundledIconData(fileName: String) -> Data? {
        bundledLock.lock()
        let cached = bundledCache[fileName]
        bundledLock.unlock()
        if let cached { return cached }
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        let url = Bundle.main.url(forResource: base, withExtension: ext,
                                  subdirectory: "BadgeIcons")
            ?? Bundle.main.url(forResource: base, withExtension: ext)
        guard let url, let data = try? Data(contentsOf: url),
              !data.isEmpty, looksLikeSVG(data)
        else { return nil }
        bundledLock.lock()
        bundledCache[fileName] = data
        bundledLock.unlock()
        return data
    }

    /// 读预渲染 PNG（与 SVG 同名，BadgeIcons 目录）。
    nonisolated static func bundledPNGData(fileName: String) -> Data? {
        let base = (fileName as NSString).deletingPathExtension
        let url = Bundle.main.url(forResource: base, withExtension: "png",
                                  subdirectory: "BadgeIcons")
            ?? Bundle.main.url(forResource: base, withExtension: "png")
        guard let url, let data = try? Data(contentsOf: url),
              !data.isEmpty else { return nil }
        return data
    }

    /// 空闲释放渲染 WebView：常驻 WKWebView 进程占内存，
    /// 后台易被系统杀进程（切回像冷启动）。30 秒无渲染即释放，
    /// 下次渲染重建；内存缓存上限 64 枚，磁盘缓存不受影响。
    private func scheduleIdleRelease() {
        idleReleaseTask?.cancel()
        idleReleaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard !Task.isCancelled else { return }
            self?.releaseResidentResources()
        }
    }

    func releaseResidentResources() {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        discardWebView()
        if memoryCache.count > 64 {
            memoryCache = Dictionary(uniqueKeysWithValues: Array(memoryCache.prefix(64)))
        }
    }

    // MARK: - 单次渲染

    private func renderOnce(svgData data: Data,
                            normalize: Bool = true,
                            targetHeight: CGFloat = BadgeSVGRenderer.renderHeight,
                            maxAspect: CGFloat = BadgeSVGRenderer.maxAspect) async -> PlatformImage? {
        let aspect = Self.aspectRatio(svgData: data)
        let width = min(max(targetHeight * aspect, 12),
                        targetHeight * maxAspect)
        let webView = makeWebView(width: width, height: targetHeight)
        if webView.superview == nil {
            // 全屏转场中可能暂无 key window：等窗口就绪再挂，
            // 未挂载快照必空白且会被误判渲染失败。
            try? await Task.sleep(nanoseconds: 150_000_000)
            attach(webView)
            guard webView.superview != nil else { return nil }
        }
        // SVG 包进 HTML 以 <img> 铺满画布再快照：直接以
        // image/svg+xml 文档加载 + JS 改根节点尺寸的旧路子
        // 在真机上产出过空白图（徽章整行不显），HTML 文档
        // 渲染路径可靠得多；宽高比已按 viewBox 定框，不变形。
        // 中文徽章豆腐块：远程包 SVG 的 text 常只写
        // Windows 字体（微软雅黑等）或不写 font-family，
        // SVG 以 <img> 加载是隔离文档、不继承页面字体，
        // WebKit 无 CJK 回退就出 □□。渲染前给 SVG 内注入
        // 样式强制系统 CJK 字体回退链（PingFang SC 等系统
        // 字体在 SVG 图像文档内可用），不改图形本身。
        let renderData = Self.svgWithCJKFontFallback(data)
        let html = """
            <!DOCTYPE html><html><head><meta charset="utf-8">\
            <meta name="viewport" content="width=device-width,initial-scale=1">\
            <style>html,body{margin:0;padding:0;background:transparent;\
            width:100%;height:100%;overflow:hidden}\
            img{display:block;width:100%;height:100%}</style></head>\
            <body><img src="data:image/svg+xml;base64,\(renderData.base64EncodedString())">\
            </body></html>
            """
        let loaded = await navDelegate.load(
            webView: webView, data: Data(html.utf8),
            mimeType: "text/html", baseURL: nil)
        guard loaded else {
            discardWebView()
            return nil
        }
        // 等一帧布局/字体落定再快照。
        try? await Task.sleep(nanoseconds: 60_000_000)
        let config = WKSnapshotConfiguration()
        config.rect = CGRect(x: 0, y: 0, width: width,
                             height: targetHeight)
        config.snapshotWidth = NSNumber(value: Double(width))
        config.afterScreenUpdates = true
        // 快照加 3s 超时：takeSnapshot 回调偶发不回时旧版
        // continuation 永挂，串行渲染链被一枚徽章堵死、后面
        // 全部徽章与诊断汇总永远等不到。超时判失败并弃用
        // WebView（迟到回调由 ResumeOnce 吞掉，不重复 resume）。
        let image: PlatformImage? = await withCheckedContinuation { continuation in
            let once = BadgeResumeOnce(continuation)
            webView.takeSnapshot(with: config) { image, _ in
                once.resume(image)
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                once.resume(nil)
            }
        }
        // 空白（全透明）快照判失败：不缓存、不显示，重试/联网
        // 兜底还有机会；缓存了就永久空白。
        guard let image, image.size.width > 0, image.size.height > 0,
              Self.hasVisiblePixels(image)
        else {
            discardWebView()
            return nil
        }
        // 本地成套徽章等高画布已统一（同 UZN 固定集口径），
        // 不裁边；只裁远程未知徽章的留白。
        return normalize ? Self.normalizedForDisplay(image) : image
    }


    /// 统一视觉字号：远程徽章 SVG 画布留白/字号各异，
    /// 等高缩放后纯字徽章（如中文字幕）字明显小于自绘
    /// 白框徽章。按 alpha 内容裁边后重排到高 66 画布：
    /// 带框徽章框高对齐自绘框（60），纯字/标志内容高
    /// 对齐自绘字高（37，font 40/72×66）；宽度随之等比，
    /// 上限高×6。裁边后内容已达目标高时近乎原样。
    nonisolated static func normalizedForDisplay(
        _ image: PlatformImage
    ) -> PlatformImage {
        #if os(macOS)
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &rect,
                                          context: nil, hints: nil)
        else { return image }
        #else
        guard let cgImage = image.cgImage else { return image }
        #endif
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0,
              let context = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return image }
        context.draw(cgImage, in: CGRect(x: 0, y: 0,
                                         width: width, height: height))
        guard let pixels = context.data else { return image }
        let buffer = pixels.bindMemory(to: UInt8.self,
                                       capacity: width * height * 4)
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width where buffer[(y * width + x) * 4 + 3] > 8 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return image }
        // 带框判定：内容顶/底行 alpha 覆盖大半宽度（框的
        // 上下边），纯字徽章顶行只有笔画。
        func rowCoverage(_ y: Int) -> Double {
            var count = 0
            for x in minX...maxX
            where buffer[(y * width + x) * 4 + 3] > 8 { count += 1 }
            return Double(count) / Double(maxX - minX + 1)
        }
        let boxed = rowCoverage(minY) > 0.6 && rowCoverage(maxY) > 0.6
        let contentW = CGFloat(maxX - minX + 1)
        let contentH = CGFloat(maxY - minY + 1)
        let targetH: CGFloat = boxed ? 60 : 37
        let scale = targetH / contentH
        let canvasH = 66
        let canvasW = max(12, min(canvasH * 6,
                                  Int((contentW * scale).rounded()) + 6))
        guard let cropped = cgImage.cropping(to: CGRect(
                x: minX, y: minY, width: Int(contentW),
                height: Int(contentH))),
              let out = CGContext(
                data: nil, width: canvasW, height: canvasH,
                bitsPerComponent: 8, bytesPerRow: canvasW * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return image }
        let drawW = min(CGFloat(canvasW - 6), contentW * scale)
        let drawH = drawW * contentH / contentW
        out.interpolationQuality = .high
        out.draw(cropped, in: CGRect(
            x: (CGFloat(canvasW) - drawW) / 2,
            y: (CGFloat(canvasH) - drawH) / 2,
            width: drawW, height: drawH))
        guard let result = out.makeImage() else { return image }
        #if os(macOS)
        return NSImage(cgImage: result,
                       size: NSSize(width: canvasW, height: canvasH))
        #else
        return UIImage(cgImage: result)
        #endif
    }

    /// 图里是否有可见像素（抽样 alpha 通道；全透明 = 空白）。
    nonisolated static func hasVisiblePixels(_ image: PlatformImage) -> Bool {
        #if os(macOS)
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &rect,
                                          context: nil, hints: nil)
        else { return false }
        #else
        guard let cgImage = image.cgImage else { return false }
        #endif
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0,
              let context = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        context.draw(cgImage, in: CGRect(x: 0, y: 0,
                                         width: width, height: height))
        guard let pixels = context.data else { return false }
        let buffer = pixels.bindMemory(to: UInt8.self,
                                       capacity: width * height * 4)
        // 抽样步长约 37 像素一探，足够判空白且不耗时。
        var offset = 3
        let total = width * height * 4
        while offset < total {
            if buffer[offset] > 8 { return true }
            offset += 37 * 4
        }
        return false
    }

    private func makeWebView(width: CGFloat,
                             height: CGFloat = BadgeSVGRenderer.renderHeight) -> WKWebView {
        // 框在窗口内原点、压在 app UI 之下（见 attach）：旧版
        // 放到屏幕外 x=-2000，WKWebView 对屏外区域快照可能
        // 直接给空白图。
        let frame = CGRect(x: 0, y: 0, width: width,
                           height: height)
        if let webView {
            webView.frame = frame
            attach(webView)
            return webView
        }
        let config = WKWebViewConfiguration()
        let created = WKWebView(frame: frame, configuration: config)
        created.isOpaque = false
        created.backgroundColor = .clear
        #if os(iOS)
        created.scrollView.backgroundColor = .clear
        created.scrollView.isScrollEnabled = false
        if #available(iOS 15.0, *) {
            created.underPageBackgroundColor = .clear
        }
        #endif
        created.navigationDelegate = navDelegate
        webView = created
        attach(created)
        return created
    }

    /// 挂进窗口层级最底层（未挂载/屏外的 WKWebView 快照可能
    /// 空白）；压在 app UI 之下不闪现、不挡触摸。
    private func attach(_ webView: WKWebView) {
        webView.isUserInteractionEnabled = false
        #if os(iOS)
        guard webView.superview == nil else { return }
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        window?.insertSubview(webView, at: 0)
        #else
        guard webView.superview == nil else { return }
        if let content = (NSApp.keyWindow ?? NSApp.mainWindow)?.contentView {
            content.addSubview(webView, positioned: .below, relativeTo: nil)
        }
        #endif
    }

    private func discardWebView() {
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
    }

    // MARK: - 下载 / 解析

    private nonisolated static func download(
        url: URL
    ) async -> (data: Data?, note: String) {
        var request = URLRequest(url: url)
        // 死服务器快速失败：4s 单次（见 image(for:)）。
        request.timeoutInterval = 4
        request.setValue(BadgeStore.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("image/svg+xml,image/*,*/*;q=0.8",
                         forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) {
                return (nil, "下载 HTTP \(http.statusCode)")
            }
            guard !data.isEmpty else { return (nil, "下载空响应") }
            return (data, "下载成功")
        } catch {
            return (nil, "下载错误 \((error as NSError).code)")
        }
    }

    /// 给 SVG 注入 CJK 字体回退样式（见 renderOnce 注释）：
    /// 插在根 <svg ...> 开标签之后；解析不到根标签原样返回。
    nonisolated static func svgWithCJKFontFallback(_ data: Data) -> Data {
        guard let text = String(data: data, encoding: .utf8),
              let root = text.range(of: "<svg", options: .caseInsensitive),
              let close = text.range(of: ">", range: root.upperBound..<text.endIndex)
        else { return data }
        // 自闭合根标签无内容可注入。
        if text[..<close.lowerBound].hasSuffix("/") { return data }
        let style = "<style>text,tspan{font-family:-apple-system,"
            + "'PingFang SC','Hiragino Sans GB','Noto Sans CJK SC',"
            + "'Microsoft YaHei',sans-serif !important}</style>"
        var out = text
        out.insert(contentsOf: style, at: close.upperBound)
        return Data(out.utf8)
    }

    nonisolated static func looksLikeSVG(_ data: Data) -> Bool {
        let head = data.prefix(2048)
        guard let text = String(data: head, encoding: .utf8) else {
            return false
        }
        return text.lowercased().contains("<svg")
    }

    /// 从 viewBox（优先）或 width/height 属性算宽高比；取不到按 3。
    private nonisolated static func aspectRatio(svgData: Data) -> CGFloat {
        guard let text = String(data: svgData.prefix(8192), encoding: .utf8)
        else { return 3 }
        if let viewBox = firstMatch(in: text,
                                    pattern: #"viewBox\s*=\s*["']([^"']+)["']"#) {
            let parts = viewBox
                .components(separatedBy: CharacterSet(charactersIn: " ,"))
                .filter { !$0.isEmpty }
                .compactMap { Double($0) }
            if parts.count == 4, parts[2] > 0, parts[3] > 0 {
                return CGFloat(parts[2] / parts[3])
            }
        }
        let width = firstMatch(in: text,
                               pattern: #"<svg[^>]*\bwidth\s*=\s*["']([0-9.]+)"#)
            .flatMap { Double($0) }
        let height = firstMatch(in: text,
                                pattern: #"<svg[^>]*\bheight\s*=\s*["']([0-9.]+)"#)
            .flatMap { Double($0) }
        if let width, let height, width > 0, height > 0 {
            return CGFloat(width / height)
        }
        return 3
    }

    private nonisolated static func firstMatch(in text: String,
                                               pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern,
                                                   options: [.caseInsensitive]),
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }

    // MARK: - 磁盘缓存

    private nonisolated static func diskCacheURL(key: String) -> URL? {
        guard let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = caches.appendingPathComponent("BadgeSVG", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir,
                                                 withIntermediateDirectories: true)
        // v3：内容裁边统一视觉字号前渲染的远程徽章留白多、
        // 字偏小（如中文字幕）；v2 为 CJK 字体回退注入前
        // 渲染的中文徽章是豆腐块，
        // 旧磁盘缓存按 URL 命中会永久顶替；换哈希命名空间
        // 让旧缓存自然失效重渲染。
        let hash = SHA256.hash(data: Data(("v4:" + key).utf8))
            .map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent("\(hash).png")
    }

    private nonisolated static func readDiskCache(key: String) -> PlatformImage? {
        guard let url = diskCacheURL(key: key),
              let data = try? Data(contentsOf: url),
              !data.isEmpty,
              let image = PlatformImage(data: data)
        else { return nil }
        // 旧版可能把空白快照写进了磁盘缓存：读到空白就删掉
        // 重渲染，不能让它永久顶替真图。
        guard hasVisiblePixels(image) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return image
    }

    private nonisolated static func writeDiskCache(key: String,
                                                   image: PlatformImage) {
        guard let url = diskCacheURL(key: key) else { return }
        #if os(macOS)
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:])
        else { return }
        try? png.write(to: url, options: .atomic)
        #else
        guard let png = image.pngData() else { return }
        try? png.write(to: url, options: .atomic)
        #endif
    }
}

/// WKWebView 加载等待（完成/失败/超时三路，只回一次）。
@MainActor
private final class BadgeSVGNavDelegate: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var timeoutTask: Task<Void, Never>?

    func load(webView: WKWebView, data: Data, mimeType: String,
              baseURL: URL?) async -> Bool {
        finish(false)
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                self?.finish(false)
            }
            webView.load(data, mimeType: mimeType,
                         characterEncodingName: "utf-8",
                         baseURL: baseURL ?? URL(string: "about:blank")!)
        }
    }

    private func finish(_ ok: Bool) {
        timeoutTask?.cancel()
        timeoutTask = nil
        continuation?.resume(returning: ok)
        continuation = nil
    }

    nonisolated func webView(_ webView: WKWebView,
                             didFinish navigation: WKNavigation!) {
        Task { @MainActor in self.finish(true) }
    }

    nonisolated func webView(_ webView: WKWebView,
                             didFail navigation: WKNavigation!,
                             withError error: Error) {
        Task { @MainActor in self.finish(false) }
    }

    nonisolated func webView(_ webView: WKWebView,
                             didFailProvisionalNavigation navigation: WKNavigation!,
                             withError error: Error) {
        Task { @MainActor in self.finish(false) }
    }
}

/// 快照回调/超时二选一恢复 continuation（锁保护，只回一次）。
private final class BadgeResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<PlatformImage?, Never>?

    init(_ continuation: CheckedContinuation<PlatformImage?, Never>) {
        self.continuation = continuation
    }

    func resume(_ image: PlatformImage?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: image)
    }
}
