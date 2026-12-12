import Foundation
import Network
import Combine
#if canImport(Darwin)
import Darwin
#endif

/// 本机配置中心网页服务（猫源 /website 的 iOS 等价实现）。
///
/// 背景：安卓 TVBox 靠猫源引擎在本机 9988 端口起 HTTP 服务，
/// /website 是扫码填网盘凭据的配置页；iOS 内置引擎在
/// catvod-runner.mjs 里 patch 掉了 listen（inject 模式），该地址
/// 无服务，接口里「配置|中心」站点的分类名
/// http://127.0.0.1:9988/website 因此打不开。
///
/// 本服务在 App 内监听 9988（占用则顺延并同步显示实际端口），
/// 绑定全部网卡，局域网同 Wi-Fi 设备扫码打开表单填写网盘
/// 凭据，POST 写入 CloudDriveCredentialStore 同一私有存储，
/// 引擎 cloudConfig 每次请求读取最新值、即时生效。
///
/// 生命周期：只在网盘设置页打开期间运行（页面出现启动、
/// 离开/进后台停止），不常驻——降低电量占用，也把局域网
/// 可写窗口限制在用户主动打开配置页的时段。表单不回显已存
/// 凭据明文（只显已配置/未配置），POST 字段白名单 + 长度上限，
/// 其他路径一律 404，不暴露任何文件。
@MainActor
final class ConfigCenterWebService: ObservableObject {
    static let shared = ConfigCenterWebService()

    enum State: Equatable {
        case stopped
        case starting
        case running(port: UInt16)
        case failed(String)
    }

    @Published private(set) var state: State = .stopped
    /// 当前表单展示的网盘（按接口识别，打开设置页时快照）。
    private(set) var providers: [CloudDriveProvider] = CloudDriveProvider.allCases

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.tvbox.config-center")
    private var portCandidates: [UInt16] = []

    private init() {}

    var port: UInt16? {
        if case .running(let port) = state { return port }
        return nil
    }

    /// 局域网访问地址（本机 Wi-Fi IP）；取不到 IP 时 nil。
    var lanURLString: String? {
        guard let port, let ip = Self.lanIPv4Address() else { return nil }
        return "http://\(ip):\(port)/website"
    }

    /// 卡片二维码展示地址：服务运行中用实际端口，未启动时按
    /// 默认 9988 生成（点开配置页时服务随即启动）；无局域网
    /// IP 时 nil，卡片回退站点原图。
    var advertisedURLString: String? {
        guard let ip = Self.lanIPv4Address() else { return nil }
        return "http://\(ip):\(port ?? 9988)/website"
    }

    func start(providers: [CloudDriveProvider]) {
        self.providers = providers
        guard listener == nil else { return }
        state = .starting
        portCandidates = (0..<10).map { UInt16(9988 + $0) }
        tryNextPort()
    }

    func stop() {
        listener?.cancel()
        listener = nil
        portCandidates = []
        state = .stopped
    }

    private func tryNextPort() {
        guard let candidate = portCandidates.first else {
            state = .failed("9988–9997 端口均被占用，配置服务未能启动")
            return
        }
        portCandidates.removeFirst()
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            // 绑定全部网卡（0.0.0.0），局域网设备可达。
            parameters.requiredLocalEndpoint = .hostPort(
                host: NWEndpoint.Host("0.0.0.0"),
                port: NWEndpoint.Port(rawValue: candidate)!)
            let listener = try NWListener(using: parameters)
            self.listener = listener
            listener.stateUpdateHandler = { [weak self] newState in
                Task { @MainActor in
                    guard let self, self.listener === listener else { return }
                    switch newState {
                    case .ready:
                        self.state = .running(
                            port: listener.port?.rawValue ?? candidate)
                    case .failed, .cancelled:
                        // 端口占用等失败：换下一个候选端口重试。
                        self.listener = nil
                        if case .running = self.state {
                            self.state = .failed("配置服务已停止")
                        } else {
                            self.tryNextPort()
                        }
                    default:
                        break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.start(queue: queue)
        } catch {
            listener = nil
            tryNextPort()
        }
    }

    // MARK: - HTTP 处理

    private nonisolated func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private nonisolated func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            // 请求上限 256KB，防异常大包。
            guard buffer.count <= 256 * 1024 else {
                self.respond(connection, status: 413, body: "请求过大")
                return
            }
            if let request = Self.parseRequest(buffer) {
                Task { @MainActor in
                    let (status, html) = self.route(request)
                    self.respond(connection, status: status, body: html)
                }
                return
            }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            self.receive(connection, buffer: buffer)
        }
    }

    private nonisolated func respond(_ connection: NWConnection,
                                     status: Int, body: String) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 303: reason = "See Other"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 413: reason = "Payload Too Large"
        default: reason = "Error"
        }
        let bodyData = Data(body.utf8)
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: text/html; charset=utf-8\r\n"
        head += "Content-Length: \(bodyData.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(bodyData)
        connection.send(content: payload,
                        completion: .contentProcessed { _ in
                            connection.cancel()
                        })
    }

    private struct Request {
        var method: String
        var path: String
        var body: String
    }

    /// 头完整且 body 达到 Content-Length 才算解析成功，否则 nil 继续收。
    private nonisolated static func parseRequest(_ data: Data) -> Request? {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else {
            return nil
        }
        let headerData = data[..<headerEnd.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return Request(method: "", path: "", body: "")
        }
        let lines = headerText.split(separator: "\r\n",
                                     omittingEmptySubsequences: false)
        guard let first = lines.first else {
            return Request(method: "", path: "", body: "")
        }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else {
            return Request(method: "", path: "", body: "")
        }
        var contentLength = 0
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("content-length:") {
                contentLength = Int(line.dropFirst(15)
                    .trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        let bodyData = data[headerEnd.upperBound...]
        guard bodyData.count >= contentLength else { return nil }
        let path = String(parts[1]).split(separator: "?").first.map(String.init) ?? "/"
        return Request(method: String(parts[0]).uppercased(),
                       path: path,
                       body: String(data: bodyData.prefix(contentLength),
                                    encoding: .utf8) ?? "")
    }

    // MARK: - 路由（仅 /website 与 /website/save，其余 404）

    private func route(_ request: Request) -> (Int, String) {
        switch (request.method, request.path) {
        case ("GET", "/website"), ("GET", "/website/"), ("GET", "/"):
            return (200, formHTML(message: nil))
        case ("POST", "/website/save"):
            return saveForm(request.body)
        case (_, "/website"), (_, "/website/save"):
            return (405, simpleHTML(title: "不支持的方法", text: "请用浏览器打开配置页填写。"))
        default:
            return (404, simpleHTML(title: "未找到", text: "本机配置服务只提供 /website 配置页。"))
        }
    }

    private func saveForm(_ body: String) -> (Int, String) {
        let fields = Self.parseFormBody(body)
        // 字段白名单：只认当前表单网盘的 gatewayKey 与其 clear_ 前缀。
        var saved: [String] = []
        for provider in providers {
            guard let credential = provider.credential else { continue }
            let key = provider.gatewayKey
            if fields["clear_\(key)"] != nil {
                try? CloudDriveCredentialStore.save("", for: credential)
                saved.append("\(provider.title)已清除")
                continue
            }
            guard let raw = fields[key] else { continue }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // 留空 = 不修改已存凭据（表单不回显明文）。
            guard !value.isEmpty else { continue }
            guard value.lengthOfBytes(using: .utf8)
                    <= CloudDriveCredentialStore.maximumCredentialBytes else {
                return (413, formHTML(message: "\(provider.title)凭据过长，未保存。"))
            }
            do {
                try CloudDriveCredentialStore.save(value, for: credential)
                saved.append("\(provider.title)已保存")
            } catch {
                return (200, formHTML(message: error.localizedDescription))
            }
        }
        let message = saved.isEmpty
            ? "没有需要保存的修改（留空表示不修改已存凭据）。"
            : saved.joined(separator: "，") + "。回到 App 即可使用。"
        return (200, formHTML(message: message))
    }

    private nonisolated static func parseFormBody(_ body: String) -> [String: String] {
        var fields: [String: String] = [:]
        for pair in body.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
            let value = String(kv[1])
                .replacingOccurrences(of: "+", with: " ")
                .removingPercentEncoding ?? String(kv[1])
            fields[key] = value
        }
        return fields
    }

    // MARK: - 页面

    private func formHTML(message: String?) -> String {
        var rows = ""
        for provider in providers {
            if let credential = provider.credential {
                let configured = !CloudDriveCredentialStore
                    .value(for: credential).isEmpty
                rows += """
                <label>\(Self.escape(provider.credentialTitle))
                <span class="status \(configured ? "ok" : "none")">\(configured ? "已配置" : "未配置")</span></label>
                <input type="password" name="\(provider.gatewayKey)" autocomplete="off"
                       placeholder="\(configured ? "已配置，留空不修改" : Self.escape(provider.placeholder))">
                \(configured ? "<label class=\"clear\"><input type=\"checkbox\" name=\"clear_\(provider.gatewayKey)\" value=\"1\"> 清除已存凭据</label>" : "")
                """
            } else {
                rows += """
                <label>\(Self.escape(provider.title))
                <span class="status ok">无需登录凭据</span></label>
                """
            }
        }
        return """
        <!DOCTYPE html>
        <html lang="zh-CN"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>壹米影视 · 网盘配置</title>
        <style>
        body{font-family:-apple-system,sans-serif;margin:0;padding:20px;background:#f5f5f7;color:#111}
        .card{max-width:560px;margin:0 auto;background:#fff;border-radius:16px;padding:20px}
        h1{font-size:20px;margin:0 0 6px}.sub{color:#666;font-size:13px;margin-bottom:16px}
        label{display:block;font-size:14px;font-weight:600;margin:16px 0 6px}
        label.clear{font-weight:400;font-size:13px;color:#666;margin:6px 0 0}
        .status{float:right;font-size:12px;font-weight:400}
        .status.ok{color:#1a9e54}.status.none{color:#999}
        input[type=password]{width:100%;box-sizing:border-box;padding:12px;font-size:15px;
        border:1px solid #ddd;border-radius:10px}
        button{width:100%;margin-top:22px;padding:14px;font-size:16px;border:0;
        border-radius:12px;background:#d02020;color:#fff}
        .msg{background:#eef7f0;border-radius:10px;padding:12px;font-size:14px;margin-bottom:8px}
        </style></head><body><div class="card">
        <h1>网盘配置</h1>
        <div class="sub">凭据只保存在手机本机私有目录，不上传。已存凭据不回显，留空表示不修改。</div>
        \(message.map { "<div class=\"msg\">\(Self.escape($0))</div>" } ?? "")
        <form method="post" action="/website/save">
        \(rows)
        <button type="submit">保存</button>
        </form></div></body></html>
        """
    }

    private func simpleHTML(title: String, text: String) -> String {
        """
        <!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(Self.escape(title))</title></head>
        <body style="font-family:-apple-system,sans-serif;padding:24px">
        <h1 style="font-size:18px">\(Self.escape(title))</h1>
        <p>\(Self.escape(text))</p></body></html>
        """
    }

    private nonisolated static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: - 本机局域网 IP

    nonisolated static func lanIPv4Address() -> String? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else {
            return nil
        }
        defer { freeifaddrs(interfaces) }
        var fallback: String?
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let address = current.pointee.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET) else {
                continue
            }
            let name = String(cString: current.pointee.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len),
                              &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            guard ip != "127.0.0.1" else { continue }
            // en0/en1 是 Wi-Fi；其余（蜂窝/虚拟网卡）只作兜底。
            if name == "en0" || name == "en1" { return ip }
            if fallback == nil, name.hasPrefix("en") { fallback = ip }
        }
        return fallback
    }
}

/// 接口「配置中心」识别：分类名/条目指向本机 9988 /website
/// 配置页时，App 内拦截打开原生网盘设置，不再显示裸地址。
enum ConfigCenterLink {
    static func isConfigCenterCategory(name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains(":9988/website")
            || lower.contains("127.0.0.1/website")
            || lower.contains("localhost/website")
    }

    static func isConfigCenterItem(name: String, remark: String?) -> Bool {
        if name.contains("扫码配置") { return true }
        if let remark, remark.contains("打开配置") { return true }
        return isConfigCenterCategory(name: name)
    }

    /// 分类展示名：裸配置地址显示为「配置中心」。
    static func displayName(forCategory name: String) -> String {
        isConfigCenterCategory(name: name) ? "配置中心" : name
    }
}
