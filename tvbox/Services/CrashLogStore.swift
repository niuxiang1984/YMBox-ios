import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// 崩溃捕获：未捕获异常 + 致命信号 + 上次前台异常退出标记，
/// 落 Application Support/TVBox/，诊断导出带上。信号处理只
/// write 预生成字节缓冲到预开 fd，随后恢复默认重新抛出。
/// C 信号处理（顶层函数不捕获上下文）：写预生成行后恢复默认重抛。
private func crashSignalHandler(_ received: Int32) {
    let fd = CrashLogStore.crashFDForHandler
    if fd >= 0, var line = CrashLogStore.signalLine(for: received) {
        line.withUnsafeMutableBufferPointer { buffer in
            _ = write(fd, buffer.baseAddress, buffer.count)
        }
        // 信号栈：此前崩溃文件只有信号行，SIGABRT
        // 根因全靠面包屑猜（2026-12-22 预载首段
        // 完成延后期崩五次）。backtrace_symbols_fd
        // 直接写预开 fd 不分配内存，handler 内可用；
        // 帧地址+符号进诊断尾部定性崩点线程/库。
        var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 64)
        let count = backtrace(&frames, 64)
        if count > 0 {
            backtrace_symbols_fd(&frames, count, fd)
        }
        fsync(fd)
    }
    signal(received, SIG_DFL)
    raise(received)
}

/// 未捕获异常处理（顶层函数不捕获上下文，链式旧 handler）。
private func crashExceptionHandler(_ exception: NSException) {
    let reason = String((exception.reason ?? "").prefix(300))
    let text = "\(ISO8601DateFormatter().string(from: Date())) "
        + "异常 \(exception.name.rawValue): \(reason)\n"
        + exception.callStackSymbols.prefix(30)
            .joined(separator: "\n") + "\n"
    let fd = CrashLogStore.crashFDForHandler
    if fd >= 0 {
        Array(text.utf8).withUnsafeBufferPointer { buffer in
            _ = write(fd, buffer.baseAddress, buffer.count)
        }
        fsync(fd)
    }
    signal(SIGABRT, SIG_DFL)
    CrashLogStore.previousExceptionHandler?(exception)
}

enum CrashLogStore {
    private static var directory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory,
                                 in: .userDomainMask).first?
            .appendingPathComponent("TVBox", isDirectory: true)
    }
    private static var crashFileURL: URL? {
        directory?.appendingPathComponent("crash-last.txt")
    }
    private static var breadcrumbURL: URL? {
        directory?.appendingPathComponent("crash-breadcrumb.txt")
    }
    private static var markerURL: URL? {
        directory?.appendingPathComponent("session-marker.txt")
    }

    nonisolated(unsafe) private static var crashFD: Int32 = -1
    nonisolated(unsafe) static var crashFDForHandler: Int32 { crashFD }
    nonisolated(unsafe) static func signalLine(for sig: Int32) -> [UInt8]? {
        signalLines[sig]
    }
    nonisolated(unsafe) static var previousExceptionHandler:
        NSUncaughtExceptionHandler?
    nonisolated(unsafe) private static var installed = false
    /// 每信号预生成记录行（handler 内不碰 Swift String）。
    nonisolated(unsafe) private static var signalLines: [Int32: [UInt8]] = [:]
    /// 上次前台是否异常退出（install 时快照）。
    nonisolated(unsafe) private(set) static var lastSessionAbnormal = false
    /// 上次会话面包屑快照（install 时读入后轮转新文件）。
    nonisolated(unsafe) private static var previousBreadcrumbs = ""
    private static let breadcrumbLock = NSLock()
    /// App.init 阶段（CrashLogStore.install 之前）的面包屑
    /// 先排队，install 轮转完上次会话后补写，避免写进
    /// 上次会话文件被误读成崩溃前阶段。
    nonisolated(unsafe) private static var pendingBreadcrumbs: [String] = []

    static func install() {
        guard !installed else { return }
        installed = true
        guard let directory, let crashFileURL, let markerURL else { return }
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        // 上次 marker 还在 = 前台异常退出（崩溃/强退/被系统杀
        // 无法区分）；进后台清 marker 降误报。
        lastSessionAbnormal = FileManager.default.fileExists(atPath: markerURL.path)
        // 面包屑环形保留：快照上次会话后截断重开，进后台
        // 不清（旧版进后台清面包屑+marker，崩溃后诊断只剩
        // 信号行且误报正常，2026-12-14 换线闪退无定位）。
        if let breadcrumbURL,
           let text = try? String(contentsOf: breadcrumbURL, encoding: .utf8) {
            previousBreadcrumbs = text
            try? Data().write(to: breadcrumbURL, options: .atomic)
        }
        let stamp = ISO8601DateFormatter().string(from: Date())
        try? Data(stamp.utf8).write(to: markerURL, options: .atomic)
        // 崩溃文件超 64KB 截尾轮转，防无限增长。
        if let size = (try? FileManager.default.attributesOfItem(
            atPath: crashFileURL.path))?[.size] as? Int, size > 65_536,
           let data = try? Data(contentsOf: crashFileURL) {
            try? data.suffix(32_768).write(to: crashFileURL, options: .atomic)
        }
        crashFD = open(crashFileURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        let version = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let names: [Int32: String] = [
            SIGABRT: "SIGABRT", SIGSEGV: "SIGSEGV", SIGBUS: "SIGBUS",
            SIGILL: "SIGILL", SIGFPE: "SIGFPE", SIGTRAP: "SIGTRAP",
        ]
        for (sig, name) in names {
            // 时间戳是会话启动时刻（handler 内不取时），
            // 崩溃时刻看面包屑末条时间，勿误读。
            signalLines[sig] = Array(
                "sessionStart=\(stamp) v\(version) signal=\(name)(\(sig))\n".utf8)
            signal(sig, crashSignalHandler)
        }
        previousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(crashExceptionHandler)
        breadcrumb("启动")
        breadcrumbLock.lock()
        let pending = pendingBreadcrumbs
        pendingBreadcrumbs = []
        breadcrumbLock.unlock()
        pending.forEach { breadcrumb($0) }
    }

    /// 进后台清 marker（干净退出不误报）；面包屑保留，
    /// 下次启动快照轮转，崩溃后仍可定位最后阶段。
    static func markCleanExit() {
        if let markerURL { try? FileManager.default.removeItem(at: markerURL) }
        breadcrumb("进后台")
    }

    /// 面包屑：关键阶段环形落盘（最近 96 条；Hero 轮播已
    /// 不写面包屑，高频阶段不再冲掉启动/回前台链），只写
    /// 阶段名与计数，不含地址凭据。
    static func breadcrumb(_ stage: String) {
        breadcrumbLock.lock()
        if !installed {
            pendingBreadcrumbs.append(stage)
            breadcrumbLock.unlock()
            return
        }
        defer { breadcrumbLock.unlock() }
        guard let breadcrumbURL else { return }
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(stage)"
        var lines = ((try? String(contentsOf: breadcrumbURL,
                                   encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
        lines.append(line)
        let text = lines.suffix(96).joined(separator: "\n") + "\n"
        try? Data(text.utf8).write(to: breadcrumbURL, options: .atomic)
    }

    static func diagnosticSection() -> String {
        var parts: [String] = []
        parts.append(lastSessionAbnormal
            ? "上次前台异常退出（崩溃/强退/被系统杀无法区分）"
            : "上次会话正常或首次启动")
        if !previousBreadcrumbs.isEmpty {
            parts.append("上次会话阶段:\n\(previousBreadcrumbs)")
        }
        if let breadcrumbURL,
           let text = try? String(contentsOf: breadcrumbURL, encoding: .utf8),
           !text.isEmpty {
            parts.append("本会话阶段:\n\(text)")
        }
        // JS 网关启动阶段（mobile-entry 落盘）：目录请求后
        // 崩溃时 Swift 面包屑停在「请求引擎」，靠这份看
        // bundle 求值/start/inject /config 走到哪一步。
        if let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first {
            for name in ["startup-stage.prev.log", "startup-stage.log"] {
                let stageURL = caches.appendingPathComponent(
                    "TVBox/MobileSpider/\(name)")
                if let text = try? String(contentsOf: stageURL, encoding: .utf8),
                   !text.isEmpty {
                    let tail = text.split(separator: "\n").suffix(32)
                        .joined(separator: "\n")
                    parts.append("网关阶段(\(name)):\n\(tail)")
                }
            }
        }
        if let crashFileURL,
           let handle = try? FileHandle(forReadingFrom: crashFileURL) {
            defer { try? handle.close() }
            let size = (try? handle.seekToEnd()) ?? 0
            // 尾部须盖住最近一次信号栈（64 帧约
            // 6-10KB），旧版 4KB 只剩信号行。
            try? handle.seek(toOffset: size > 16384 ? size - 16384 : 0)
            if let data = try? handle.readToEnd(), !data.isEmpty,
               let text = String(data: data, encoding: .utf8) {
                parts.append(text)
            }
        }
        return parts.joined(separator: "\n")
    }
}
