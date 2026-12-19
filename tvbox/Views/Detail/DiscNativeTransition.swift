#if os(iOS)
import SwiftUI
import UIKit

// MARK: - 光碟进出场原生层（Rex 路线，2026-12-17）
//
// 旧版 SwiftUI TimelineView 每帧在主线程重算场景几何并
// 重建 ZStack，主线程一忙（播放器挂载/解析/弹幕）就掉帧，
// 且逐帧 clipShape 蒙版逼 GPU 重栅格。现照 Rex：机身/
// 托盘/光泽预渲染成纹理，封面钉死一张 CGImage，整场
// 动画采样成 CAKeyframeAnimation 交合成器逐帧，主线程
// 只在起播时组装一次。时序/尺寸/封面口径与旧版逐项一致
// （几何公式照 DetailAnimations.scene 采样），缓动由
// 采样值本身承载、位置/缩放走 cubic 插值速度连续，
// 不再有分段线性交界的速度突变。入口缝裁剪是静态
// masksToBounds 容器，不逐帧换蒙版。

struct DiscNativeTransitionView: UIViewRepresentable {
    let posterURL: URL?
    let mode: DiscTransitionMode
    var detailSnapshot: UIImage?
    var posterHeight: CGFloat?
    var startDate: Date
    var suspended: Bool
    var duration: Double

    func makeUIView(context: Context) -> DiscNativeSceneView {
        DiscNativeSceneView()
    }

    func updateUIView(_ view: DiscNativeSceneView, context: Context) {
        view.configure(
            posterURL: posterURL, mode: mode,
            detailSnapshot: detailSnapshot,
            posterHeight: posterHeight, startDate: startDate,
            suspended: suspended, duration: duration)
    }

    /// 封面提前备好：详情页空闲时预解码进缓存，进出场
    /// 首帧同步命中、动画中途不换档不重栅格。
    static func prewarm(posterURL: URL?) {
        guard let posterURL,
              CachedAsyncImage<EmptyView, EmptyView>
                  .cachedImage(url: posterURL, maxPixelSize: 800) == nil
        else { return }
        Task { @MainActor in
            if let image = try? await ImageLoader.shared.load(
                url: posterURL, maxPixelSize: 800) {
                ImageCache.shared.set(
                    image, forKey: posterURL.absoluteString + "|800")
            }
        }
    }
}

/// 一帧采样：全部几何/透明度在起播时算完，合成器插值。
private struct DiscFrame {
    var blackAlpha: CGFloat = 1
    var machineAlpha: CGFloat = 0
    var trayCenterY: CGFloat = 0
    var discCenterY: CGFloat = 0
    var discScaleX: CGFloat = 1
    var discScaleY: CGFloat = 1
    var discAlpha: CGFloat = 0
    var discCorner: CGFloat = 0
    var glossAlpha: CGFloat = 1
    var clipTop: CGFloat = 0
    var bodyAlpha: CGFloat = 0
    var revealAlpha: CGFloat = 0
    var revealScale: CGFloat = 1
    var revealX: CGFloat = 0
    var revealY: CGFloat = 0
    var revealHeight: CGFloat = 0
    var revealCorner: CGFloat = 0
}

private struct DiscGeometry {
    var w: CGFloat
    var h: CGFloat
    var bodyW: CGFloat
    var bodyH: CGFloat
    var bodyTop: CGFloat
    var slotCenterY: CGFloat
    var trayW: CGFloat
    var trayH: CGFloat
    var slotW: CGFloat
    var discBase: CGFloat
}

final class DiscNativeSceneView: UIView {
    private var configKey = ""
    private var pending: (posterURL: URL?, mode: DiscTransitionMode,
                          detailSnapshot: UIImage?,
                          posterHeight: CGFloat?, startDate: Date,
                          suspended: Bool, duration: Double)?
    private var posterTask: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        // 黑底由 black 图层 alpha 编舞（进场前段透出
        // 详情页），视图本身不刷黑。
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    func configure(posterURL: URL?, mode: DiscTransitionMode,
                   detailSnapshot: UIImage?, posterHeight: CGFloat?,
                   startDate: Date, suspended: Bool, duration: Double) {
        // 出场整层恒黑不透：旧版视图 clear 只靠 hosting
        // 黑底，任一层重建/换 phase 透一帧即露下层白底
        // （用户 2026-12-19）；入场前段需透详情页保 clear。
        backgroundColor = mode == .exit ? .black : .clear
        isOpaque = mode == .exit
        let key = "\(mode)-\(posterURL?.absoluteString ?? "")"
            + "-\(startDate.timeIntervalSince1970)-\(suspended)"
            + "-\(duration)-\(detailSnapshot != nil)"
            + "-\(bounds.width)x\(bounds.height)"
        pending = (posterURL, mode, detailSnapshot, posterHeight,
                   startDate, suspended, duration)
        guard key != configKey, bounds.width > 0, bounds.height > 0
        else { return }
        configKey = key
        build()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 尺寸落定后才组装（iPad 转屏尺寸变化时按共享
        // 时钟重组，elapsed 扣除不重启动画）。
        if let pending {
            configure(posterURL: pending.posterURL, mode: pending.mode,
                      detailSnapshot: pending.detailSnapshot,
                      posterHeight: pending.posterHeight,
                      startDate: pending.startDate,
                      suspended: pending.suspended,
                      duration: pending.duration)
        }
    }

    // MARK: 组装

    private func build() {
        guard let cfg = pending else { return }
        posterTask?.cancel()
        layer.sublayers?.forEach { $0.removeFromSuperlayer() }
        let size = bounds.size
        let isExit = cfg.mode == .exit
        let phoneLandscape = size.width > size.height
            && UIDevice.current.userInterfaceIdiom == .phone
        let w = phoneLandscape ? size.height : size.width
        let h = phoneLandscape ? size.width : size.height
        let unit = min(w, h)
        let bodyW = unit * 0.58
        let bodyH = unit * 0.05
        let bodyTop = h * 0.022
        let slotCenterY = bodyTop + bodyH * 0.5
        let trayW = unit * 0.40
        let trayH = unit * 0.34
        let discInCard = unit * 0.56
        let introStart = min(unit * 1.06, (h * 0.40 - slotCenterY) * 2)
        let discBase = isExit ? max(discInCard, w) : introStart
        let geo = DiscGeometry(
            w: w, h: h, bodyW: bodyW, bodyH: bodyH, bodyTop: bodyTop,
            slotCenterY: slotCenterY, trayW: trayW, trayH: trayH,
            slotW: trayW * 1.02, discBase: discBase)

        // 采样：120Hz 关键帧，合成器插值；端点与编舞
        // 拐点都落在采样网格附近，时序与旧版一致。
        let duration = max(cfg.duration, 0.01)
        let steps = max(Int((duration * 120).rounded()), 2)
        var frames: [DiscFrame] = []
        frames.reserveCapacity(steps + 1)
        for i in 0...steps {
            let t = duration * Double(i) / Double(steps)
            frames.append(sample(
                t: t, isExit: isExit, geo: geo,
                posterHeight: cfg.posterHeight,
                hasSnapshot: cfg.detailSnapshot != nil))
        }

        let elapsed = cfg.suspended
            ? 0
            : min(max(Date().timeIntervalSince(cfg.startDate), 0), duration)
        let begin = CACurrentMediaTime() - elapsed

        func keyframes(_ keyPath: String, _ values: [Any],
                       cubic: Bool = false) -> CAKeyframeAnimation {
            let anim = CAKeyframeAnimation(keyPath: keyPath)
            anim.values = values
            anim.keyTimes = (0...steps).map {
                NSNumber(value: Double($0) / Double(steps))
            }
            anim.duration = duration
            anim.beginTime = begin
            anim.calculationMode = cubic ? .cubic : .linear
            anim.fillMode = .both
            anim.isRemovedOnCompletion = false
            return anim
        }
        func alphas(_ pick: (DiscFrame) -> CGFloat) -> [Any] {
            frames.map { NSNumber(value: Double(min(max(pick($0), 0), 1))) }
        }

        // 黑底：铺满实际屏幕，alpha 随编舞。
        let black = CALayer()
        black.frame = bounds
        black.backgroundColor = UIColor.black.cgColor
        black.opacity = Float(frames[0].blackAlpha)
        black.add(keyframes("opacity", alphas(\.blackAlpha)),
                  forKey: "black")
        layer.addSublayer(black)

        // 竖屏参考几何场景，居中于实际屏（横屏 cover 内
        // 与竖屏详情同几何，关 cover 前后不跳位）。
        let scene = CALayer()
        scene.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        scene.position = CGPoint(x: size.width * 0.5,
                                 y: size.height * 0.5)
        layer.addSublayer(scene)

        // 详情页本体快照：整屏钉死，reveal 末段只淡入。
        if let snapshot = cfg.detailSnapshot {
            let body = CALayer()
            body.frame = CGRect(x: 0, y: 0, width: w, height: h)
            body.contents = snapshot.cgImage
            body.contentsGravity = .resize
            body.opacity = Float(frames[0].bodyAlpha)
            body.add(keyframes("opacity", alphas(\.bodyAlpha)),
                     forKey: "body")
            scene.addSublayer(body)
        }

        // 机身：预渲染纹理，只动 opacity（位置恒定）。
        let machine = CALayer()
        machine.bounds = CGRect(x: 0, y: 0, width: bodyW, height: bodyH)
        machine.position = CGPoint(x: w * 0.5,
                                   y: bodyTop + bodyH * 0.5)
        machine.contents = DiscTextures.machine(
            size: CGSize(width: bodyW, height: bodyH),
            slotWidth: geo.slotW)?.cgImage
        machine.contentsScale = 2
        machine.opacity = Float(frames[0].machineAlpha)
        machine.add(keyframes("opacity", alphas(\.machineAlpha)),
                    forKey: "machine")
        scene.addSublayer(machine)

        // 入口缝裁剪容器：静态 masksToBounds，托盘/光碟
        // 只在缝中线以下可见（钻进机身）；reveal 段容器
        // 顶边动画到 0 整屏不裁。无逐帧蒙版。
        let clip = CALayer()
        clip.masksToBounds = true
        clip.anchorPoint = CGPoint(x: 0, y: 0)
        clip.bounds = CGRect(x: 0, y: 0, width: w,
                             height: h - frames[0].clipTop)
        clip.position = CGPoint(x: 0, y: frames[0].clipTop)
        clip.add(keyframes("position", frames.map {
            NSValue(cgPoint: CGPoint(x: 0, y: $0.clipTop))
        }), forKey: "clipPos")
        clip.add(keyframes("bounds", frames.map {
            NSValue(cgRect: CGRect(x: 0, y: 0, width: w,
                                   height: h - $0.clipTop))
        }), forKey: "clipBounds")
        scene.addSublayer(clip)

        // 托盘：预渲染纹理，position+opacity。
        let tray = CALayer()
        tray.bounds = CGRect(x: 0, y: 0, width: trayW, height: trayH)
        tray.position = CGPoint(
            x: w * 0.5, y: frames[0].trayCenterY - frames[0].clipTop)
        tray.contents = DiscTextures.tray(
            size: CGSize(width: trayW, height: trayH))?.cgImage
        tray.contentsScale = 2
        tray.opacity = Float(frames[0].machineAlpha)
        tray.add(keyframes("position", frames.map {
            NSValue(cgPoint: CGPoint(
                x: w * 0.5, y: $0.trayCenterY - $0.clipTop))
        }, cubic: true), forKey: "trayPos")
        tray.add(keyframes("opacity", alphas(\.machineAlpha)),
                 forKey: "trayAlpha")
        clip.addSublayer(tray)

        // 光碟：基准径固定栅格，逐帧只 transform/position/
        // opacity/cornerRadius。封面钉死一张图不换档。
        let disc = CALayer()
        disc.bounds = CGRect(x: 0, y: 0, width: discBase,
                             height: discBase)
        disc.position = CGPoint(
            x: w * 0.5, y: frames[0].discCenterY - frames[0].clipTop)
        disc.backgroundColor = UIColor.black.withAlphaComponent(0.65)
            .cgColor
        disc.contentsGravity = .resizeAspectFill
        disc.masksToBounds = true
        disc.cornerCurve = .continuous
        disc.cornerRadius = frames[0].discCorner
        disc.opacity = Float(frames[0].discAlpha)
        if let poster = CachedAsyncImage<EmptyView, EmptyView>
            .cachedImage(url: cfg.posterURL, maxPixelSize: 800) {
            disc.contents = poster.cgImage
            disc.contentsScale = poster.scale
        } else if let url = cfg.posterURL {
            posterTask = Task { @MainActor [weak disc] in
                guard let image = try? await ImageLoader.shared.load(
                    url: url, maxPixelSize: 800),
                      !Task.isCancelled else { return }
                ImageCache.shared.set(
                    image, forKey: url.absoluteString + "|800")
                disc?.contents = image.cgImage
                disc?.contentsScale = image.scale
            }
        }
        // 光泽烘焙纹理叠在封面上，opacity 单独动画，
        // 淡入淡出不触发重栅格。
        let gloss = CALayer()
        gloss.frame = disc.bounds
        gloss.contents = DiscTextures.gloss(
            size: CGSize(width: discBase, height: discBase))?.cgImage
        gloss.contentsScale = 2
        gloss.opacity = Float(frames[0].glossAlpha)
        gloss.add(keyframes("opacity", alphas(\.glossAlpha)),
                  forKey: "gloss")
        disc.addSublayer(gloss)

        disc.add(keyframes("position", frames.map {
            NSValue(cgPoint: CGPoint(
                x: w * 0.5, y: $0.discCenterY - $0.clipTop))
        }, cubic: true), forKey: "discPos")
        disc.add(keyframes("transform", frames.map {
            NSValue(caTransform3D: CATransform3DMakeScale(
                $0.discScaleX, $0.discScaleY, 1))
        }, cubic: true), forKey: "discScale")
        disc.add(keyframes("opacity", alphas(\.discAlpha)),
                 forKey: "discAlpha")
        disc.add(keyframes("cornerRadius", frames.map {
            NSNumber(value: Double(max($0.discCorner, 0)))
        }), forKey: "discCorner")
        clip.addSublayer(disc)

        // reveal 窗口快照：与光碟同窗口交叉（旧版同式），
        // 只动 transform/opacity/cornerRadius/bounds。
        if let snapshot = cfg.detailSnapshot, isExit {
            let reveal = CALayer()
            reveal.anchorPoint = CGPoint(x: 0, y: 0)
            reveal.bounds = CGRect(
                x: 0, y: 0, width: w,
                height: max(frames[0].revealHeight, 1))
            reveal.position = CGPoint(x: frames[0].revealX,
                                      y: frames[0].revealY)
            reveal.contents = snapshot.cgImage
            reveal.contentsGravity = .resize
            reveal.masksToBounds = true
            reveal.cornerCurve = .continuous
            reveal.cornerRadius = frames[0].revealCorner
            reveal.opacity = Float(frames[0].revealAlpha)
            reveal.add(keyframes("position", frames.map {
                NSValue(cgPoint: CGPoint(x: $0.revealX, y: $0.revealY))
            }, cubic: true), forKey: "revealPos")
            reveal.add(keyframes("transform", frames.map {
                NSValue(caTransform3D: CATransform3DMakeScale(
                    $0.revealScale, $0.revealScale, 1))
            }, cubic: true), forKey: "revealScale")
            reveal.add(keyframes("bounds", frames.map {
                NSValue(cgRect: CGRect(
                    x: 0, y: 0, width: w,
                    height: max($0.revealHeight, 1)))
            }), forKey: "revealBounds")
            reveal.add(keyframes("cornerRadius", frames.map {
                NSNumber(value: Double(max($0.revealCorner, 0)))
            }), forKey: "revealCorner")
            reveal.add(keyframes("opacity", alphas(\.revealAlpha)),
                       forKey: "revealAlpha")
            clip.addSublayer(reveal)
        }

        // suspended：整棵图层树暂停在首帧（出场黑屏等待
        // 期间预组装，方向落定换 phase 即起播无首帧卡）。
        if cfg.suspended {
            layer.speed = 0
            layer.timeOffset = CACurrentMediaTime()
        } else {
            layer.speed = 1
            layer.timeOffset = 0
            layer.beginTime = 0
        }
    }

    // MARK: 几何采样（照旧版 scene 公式逐项）

    private func sample(t: Double, isExit: Bool, geo: DiscGeometry,
                        posterHeight: CGFloat?,
                        hasSnapshot: Bool) -> DiscFrame {
        let w = geo.w
        let h = geo.h
        let unit = min(w, h)
        func clamp01(_ x: CGFloat) -> CGFloat { min(max(x, 0), 1) }
        func lerp(_ a: CGFloat, _ b: CGFloat, _ f: CGFloat) -> CGFloat {
            a + (b - a) * clamp01(f)
        }

        let p: CGFloat
        if isExit {
            let exitDuration = DetailDiscTransitionOverlay.exitDuration
            let seg1 = exitDuration * 0.43 / 0.64
            let seg2 = exitDuration - seg1
            p = t < seg1
                ? 1 - 0.45 * CGFloat(t / seg1)
                : max(0.55 - 0.55 * CGFloat((t - seg1) / seg2), 0)
        } else {
            p = CGFloat(min(t / DetailDiscTransitionOverlay.enterDuration, 1))
        }
        // 出碟编舞写死时刻按 0.47 秒原轴标定，et 把真实
        // t 映回原轴，出碟段缩到 0.27 秒时各段等比压缩、
        // 交棒帧几何与原版逐项一致（用户 2026-12-19）。
        let et = isExit
            ? t * (0.47 / DetailDiscTransitionOverlay.exitDuration)
            : t
        let introFrac: CGFloat = 480.0 / 980.0
        let introT = isExit ? 1 : clamp01(p / introFrac)
        let flyP = isExit ? p : clamp01((p - introFrac) / (1 - introFrac))
        let introEase = introT * introT * (3 - 2 * introT)
        let q = isExit ? 0.20 + p * 0.80 : flyP

        let morph = clamp01(q / 0.15)
        let machineAlpha = isExit
            ? clamp01(CGFloat(et / 0.06))
                * (1 - clamp01(CGFloat((et - 0.31) / 0.16)))
            : clamp01(q / 0.08) * (1 - clamp01((q - 0.88) / 0.12))
        let trayOut = isExit
            ? clamp01(CGFloat((et - 0.04) / 0.16))
                * (1 - clamp01(CGFloat((et - 0.20) / 0.27)))
            : clamp01(q / 0.25) * (1 - clamp01((q - 0.50) / 0.35))
        let trayInsideY = geo.bodyTop + geo.bodyH - geo.trayH * 0.5
        let trayOutY = geo.slotCenterY + geo.trayH * 0.5
        let trayCenterY = lerp(trayInsideY, trayOutY, trayOut)

        let discInCard = unit * 0.56
        let discInTray = unit * 0.36
        let fly = isExit
            ? 1 - clamp01(CGFloat((et - 0.20) / 0.27))
            : clamp01((q - 0.25) / 0.25)
        let flyEase = isExit ? fly : fly * fly
        let handOverY = trayOutY + unit * 0.45
        let introStart = min(unit * 1.06, (h * 0.40 - geo.slotCenterY) * 2)
        let baseSize = isExit ? discInCard
            : lerp(introStart, discInCard, introEase)
        let baseCenterY = isExit ? handOverY
            : lerp(h * 0.40, h * 0.50, introEase)

        var discW = lerp(baseSize, discInTray, fly)
        var discH = discW
        let exitAnchorY = lerp(
            trayOutY, trayCenterY, clamp01(CGFloat((0.20 - et) / 0.04)))
        var discCenterY = isExit
            ? lerp(baseCenterY, exitAnchorY, flyEase)
            : lerp(baseCenterY, trayCenterY, flyEase)
        var discAlpha = isExit
            ? clamp01(CGFloat(et / 0.12))
            : clamp01((introT - 0.28) / 0.30)
                * (1 - clamp01((q - 0.88) / 0.12))
        var baseAlpha: CGFloat = isExit
            ? 1 : clamp01((introT - 0.34) / 0.50)
        var dimAlpha = 0.94 * morph
        let cornerPercent: CGFloat = isExit
            ? 50 : 50 * clamp01((introT - 0.28) / 0.30)
        var cornerRadius = min(discW, discH) * cornerPercent / 100
        var gloss: CGFloat = 1
        var frame = DiscFrame()
        frame.clipTop = geo.slotCenterY

        let handOver = DetailDiscTransitionOverlay.handOverTime
        let revealing = isExit && t > handOver
        if revealing {
            let total = DetailDiscTransitionOverlay.exitTotalDuration
            let raw = min(max((t - handOver) / (total - handOver), 0), 1)
            let r = Self.cubicBezierY(raw, 0.18, 0.92, 0.22, 1)
            let targetPosterH = min(
                max(posterHeight ?? min(700, max(460, h * 0.71)), 1), h)
            discW = discInCard + (w - discInCard) * r
            discH = discInCard + (targetPosterH - discInCard) * r
            let windowTop = (handOverY - discInCard * 0.5) * (1 - r)
            discCenterY = windowTop + discH * 0.5
            let k1 = clamp01(r / 0.35)
            let k2 = clamp01((r - 0.35) / 0.65)
            let corner = (50 - 30 * k1) * (1 - k2)
            cornerRadius = corner / 100 * min(discW, discH)
            gloss = 1 - clamp01(CGFloat((t - handOver) / 0.04))
            discAlpha = hasSnapshot
                ? 1 - clamp01((r - 0.70) / 0.30) : 1
            frame.bodyAlpha = hasSnapshot
                ? clamp01((r - 0.55) / 0.30) : 0
            baseAlpha = 1 - frame.bodyAlpha
            dimAlpha = 0
            frame.clipTop = 0
            let s = max(discW / w, 0.01)
            frame.revealScale = s
            frame.revealX = (w - discW) * 0.5
            frame.revealY = windowTop
            frame.revealHeight = discH / s
            frame.revealCorner = cornerRadius / s
            frame.revealAlpha = hasSnapshot ? 1 - discAlpha : 0
        }

        frame.blackAlpha = isExit
            ? baseAlpha
            : 1 - (1 - baseAlpha) * (1 - dimAlpha)
        frame.machineAlpha = machineAlpha
        frame.trayCenterY = trayCenterY
        frame.discCenterY = discCenterY
        frame.discScaleX = discW / geo.discBase
        frame.discScaleY = discH / geo.discBase
        frame.discAlpha = discAlpha
        // 圆角在图层坐标里，随 scale 缩放后与旧版视觉一致。
        frame.discCorner = cornerRadius * geo.discBase
            / max(min(discW, discH), 1)
        frame.glossAlpha = gloss
        return frame
    }

    private static func cubicBezierY(
        _ x: Double, _ x1: Double, _ y1: Double,
        _ x2: Double, _ y2: Double
    ) -> CGFloat {
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        var lo = 0.0
        var hi = 1.0
        var u = x
        for _ in 0..<24 {
            let v = 1 - u
            let bx = 3 * v * v * u * x1 + 3 * v * u * u * x2 + u * u * u
            if abs(bx - x) < 0.0001 { break }
            if bx < x { lo = u } else { hi = u }
            u = (lo + hi) * 0.5
        }
        let v = 1 - u
        return CGFloat(3 * v * v * u * y1 + 3 * v * u * u * y2 + u * u * u)
    }
}

// MARK: - 预渲染纹理（机身/托盘/光泽，规格照旧版 Canvas）

private enum DiscTextures {
    private static let cache = NSCache<NSString, UIImage>()

    private static func cached(_ key: String,
                               _ make: () -> UIImage?) -> UIImage? {
        if let hit = cache.object(forKey: key as NSString) { return hit }
        let image = make()
        if let image { cache.setObject(image, forKey: key as NSString) }
        return image
    }

    private static func renderer(_ size: CGSize) -> UIGraphicsImageRenderer {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format)
    }

    private static func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> UIColor {
        UIColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    private static func gradient(
        _ ctx: CGContext, _ stops: [(UInt32, CGFloat)],
        from: CGPoint, to: CGPoint
    ) {
        let colors = stops.map { color($0.0).cgColor } as CFArray
        let locations = stops.map { $0.1 }
        guard let grad = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors, locations: locations) else { return }
        ctx.drawLinearGradient(grad, start: from, end: to, options: [])
    }

    static func machine(size: CGSize, slotWidth: CGFloat) -> UIImage? {
        cached("machine-\(Int(size.width))x\(Int(size.height))"
               + "-\(Int(slotWidth))") {
            renderer(size).image { context in
                let ctx = context.cgContext
                let rect = CGRect(origin: .zero, size: size)
                let body = UIBezierPath(
                    roundedRect: rect, cornerRadius: size.height * 0.28)
                ctx.saveGState()
                body.addClip()
                gradient(ctx, [(0x43434A, 0), (0x232327, 0.45),
                               (0x131315, 1)],
                         from: .zero,
                         to: CGPoint(x: 0, y: size.height))
                ctx.restoreGState()
                UIColor.white.withAlphaComponent(0.16).setStroke()
                body.lineWidth = 1
                body.stroke()
                let slotH = size.height * 0.38
                let slot = UIBezierPath(
                    roundedRect: CGRect(
                        x: (size.width - slotWidth) * 0.5,
                        y: (size.height - slotH) * 0.5,
                        width: slotWidth, height: slotH),
                    cornerRadius: slotH * 0.5)
                UIColor.black.setFill()
                slot.fill()
                UIColor.white.withAlphaComponent(0.30).setStroke()
                slot.lineWidth = 1
                slot.stroke()
            }
        }
    }

    static func tray(size: CGSize) -> UIImage? {
        cached("tray-\(Int(size.width))x\(Int(size.height))") {
            renderer(size).image { context in
                let ctx = context.cgContext
                let rect = CGRect(origin: .zero, size: size)
                let panel = UIBezierPath(
                    roundedRect: rect, cornerRadius: size.height * 0.10)
                ctx.saveGState()
                panel.addClip()
                gradient(ctx, [(0x3A3A40, 0), (0x141416, 1)],
                         from: .zero,
                         to: CGPoint(x: 0, y: size.height))
                ctx.restoreGState()
                UIColor.white.withAlphaComponent(0.22).setStroke()
                panel.lineWidth = 1
                panel.stroke()
                let cy = size.height * 0.5
                func circle(_ r: CGFloat, fill: UIColor?,
                            stroke: UIColor?) {
                    let path = UIBezierPath(ovalIn: CGRect(
                        x: size.width * 0.5 - r, y: cy - r,
                        width: r * 2, height: r * 2))
                    if let fill { fill.setFill(); path.fill() }
                    if let stroke {
                        stroke.setStroke(); path.lineWidth = 1
                        path.stroke()
                    }
                }
                let platterR = size.width * 0.40
                circle(platterR, fill: color(0x0B0B0D),
                       stroke: UIColor.white.withAlphaComponent(0.12))
                circle(platterR * 0.60, fill: nil,
                       stroke: UIColor.white.withAlphaComponent(0.06))
                circle(platterR * 0.16, fill: color(0x26262B),
                       stroke: UIColor.white.withAlphaComponent(0.16))
            }
        }
    }

    static func gloss(size: CGSize) -> UIImage? {
        cached("gloss-\(Int(size.width))") {
            renderer(size).image { context in
                let ctx = context.cgContext
                let r = min(size.width, size.height) / 2
                let center = CGPoint(x: size.width / 2,
                                     y: size.height / 2)
                // 径向压暗（旧版 DiscGloss 同式）。
                let colors = [UIColor.clear.cgColor,
                              UIColor.black.withAlphaComponent(0.18)
                                  .cgColor] as CFArray
                if let grad = CGGradient(
                    colorsSpace: CGColorSpaceCreateDeviceRGB(),
                    colors: colors, locations: [0, 1]) {
                    ctx.saveGState()
                    UIBezierPath(ovalIn: CGRect(
                        x: center.x - r, y: center.y - r,
                        width: r * 2, height: r * 2)).addClip()
                    ctx.drawRadialGradient(
                        grad, startCenter: center, startRadius: 0,
                        endCenter: center, endRadius: r * 1.05,
                        options: [])
                    ctx.restoreGState()
                }
                for i in 1...4 {
                    let ringR = r * CGFloat(i) / 5
                    let ring = UIBezierPath(ovalIn: CGRect(
                        x: center.x - ringR, y: center.y - ringR,
                        width: ringR * 2, height: ringR * 2))
                    UIColor.white.withAlphaComponent(0.03).setStroke()
                    ring.lineWidth = 1.2
                    ring.stroke()
                }
                // 高光弧（旧版 conic 渐变弧的烘焙近似）。
                let arc = UIBezierPath(
                    arcCenter: center, radius: r * 0.96,
                    startAngle: -70 * .pi / 180,
                    endAngle: 20 * .pi / 180, clockwise: true)
                UIColor.white.withAlphaComponent(0.06).setStroke()
                arc.lineWidth = r * 0.16
                arc.stroke()
                let holeR = r * 0.11
                let hole = UIBezierPath(ovalIn: CGRect(
                    x: center.x - holeR, y: center.y - holeR,
                    width: holeR * 2, height: holeR * 2))
                UIColor.black.withAlphaComponent(0.88).setFill()
                hole.fill()
                UIColor.white.withAlphaComponent(0.30).setStroke()
                hole.lineWidth = 1.5
                hole.stroke()
            }
        }
    }
}
#endif
