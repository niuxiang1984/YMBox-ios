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

    static func install() {
        guard !installed else { return }
        installed = true
        guard let directory, let crashFileURL, let markerURL else { return }
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        // 上次 marker 还在 = 前台异常退出（崩溃/强退/被系统杀
        // 无法区分）；进后台清 marker 降误报。
        lastSessionAbnormal = FileManager.default.fileExists(atPath: markerURL.path)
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
            signalLines[sig] = Array(
                "\(stamp) v\(version) signal=\(name)(\(sig))\n".utf8)
            signal(sig, crashSignalHandler)
        }
        previousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(crashExceptionHandler)
    }

    /// 进后台/正常终止清 marker 与面包屑（干净退出不误报）。
    static func markCleanExit() {
        if let markerURL { try? FileManager.default.removeItem(at: markerURL) }
        if let breadcrumbURL { try? FileManager.default.removeItem(at: breadcrumbURL) }
    }

    /// 面包屑：关键阶段落盘，只写阶段名不含地址凭据。
    static func breadcrumb(_ stage: String) {
        guard let breadcrumbURL else { return }
        let text = "\(ISO8601DateFormatter().string(from: Date())) \(stage)"
        try? Data(text.utf8).write(to: breadcrumbURL, options: .atomic)
    }

    static func diagnosticSection() -> String {
        var parts: [String] = []
        parts.append(lastSessionAbnormal
            ? "上次前台异常退出（崩溃/强退/被系统杀无法区分）"
            : "上次会话正常或首次启动")
        if let breadcrumbURL,
           let text = try? String(contentsOf: breadcrumbURL, encoding: .utf8),
           !text.isEmpty {
            parts.append("最后阶段 \(text)")
        }
        if let crashFileURL,
           let handle = try? FileHandle(forReadingFrom: crashFileURL) {
            defer { try? handle.close() }
            let size = (try? handle.seekToEnd()) ?? 0
            try? handle.seek(toOffset: size > 4096 ? size - 4096 : 0)
            if let data = try? handle.readToEnd(), !data.isEmpty,
               let text = String(data: data, encoding: .utf8) {
                parts.append(text)
            }
        }
        return parts.joined(separator: "\n")
    }
}
