import Foundation

/// 视频源站点配置 - 对应 Android 版 SourceBean.java
struct SourceBean: Codable, Identifiable, Hashable {
    /// 以源 key 作为稳定标识。
    var id: String { key }
    
    /// 源唯一键。
    let key: String
    /// 源显示名。
    let name: String
    /// 源接口地址。
    let api: String
    /// 搜索开关：0 关闭，1 开启。
    let searchable: Int
    /// 是否允许出现在首页分类：0 不可选，1 可选。
    let filterable: Int
    /// 快速搜索开关：0 关闭，1 开启（主要用于 remote 源 quick 参数）。
    let quickSearch: Int
    /// 源声明的播放器类型（历史字段，Swift 端目前主要走统一播放器策略）。
    let playerType: Int
    /// 源协议类型：0 XML，1 JSON，3 JAR，4 Remote。
    let type: Int
    /// 扩展参数（remote 源常用）。
    let ext: String?
    /// type=3 Spider 使用的 JAR 地址（已应用顶层 spider 默认值）。
    let jar: String?
    /// 配置声明的隐藏标记：1 隐藏。对齐 Android SourceBean.hide，
    /// 站点可见性只认这个字段，不按站点种类（豆瓣/gengxin）推断。
    let hide: Int
    /// 配置声明的弹幕开关：0 关闭该站弹幕（Android SourceBean.danmaku）。
    let danmaku: Int
    /// 配置站点 header（Android SourceBean.header）：播放解析
    /// 未给的请求头由此补齐（mergeSiteHeaders），此前 iOS
    /// 丢弃该字段，防盗链源站无 UA/Referer 直接拒播。
    let header: [String: String]

    init(key: String = "", name: String = "", api: String = "",
         searchable: Int = 1, filterable: Int = 1, quickSearch: Int = 0,
         playerType: Int = 0, type: Int = 1, ext: String? = nil,
         jar: String? = nil, hide: Int = 0, danmaku: Int = 1,
         header: [String: String] = [:]) {
        self.key = key
        self.name = name
        self.api = api
        self.searchable = searchable
        self.filterable = filterable
        self.quickSearch = quickSearch
        self.playerType = playerType
        self.type = type
        self.ext = ext
        self.jar = jar
        self.hide = hide
        self.danmaku = danmaku
        self.header = header
    }

    /// 该站是否允许弹幕（配置 danmaku=0 时关）。
    var isDanmakuEnabled: Bool { danmaku != 0 }
    
    /// The CatVod Douban provider exposes recommendations, not media details.
    var isRecommendationCatalog: Bool {
        type == 3 && ["/spider/douban/3", "/spider/nodejs_douban/3"].contains(api)
    }
    /// CatVod 的日期通知入口（gengxin）不是影片服务，即使配置误标
    /// searchable，搜索与首页都排除。
    var isUpdateNoticeCatalog: Bool {
        type == 3 && api == "/spider/gengxin/3"
    }
    var isSearchable: Bool {
        searchable == 1 && !isRecommendationCatalog && !isUpdateNoticeCatalog
    }
    var isFilterable: Bool { filterable == 1 }
    var isQuickSearchEnabled: Bool { quickSearch == 1 && !isRecommendationCatalog }
    var isSearchOnly: Bool {
        key == Self.cloudPanKey || api == Self.panSearchAPI
    }
    /// CatVod 搜索聚合站（TG搜/盘搜/频道/盘链）：本身就是为全站搜
    /// 存在的网盘分享聚合，结果量大且上游通常几秒返回；配置里
    /// quickSearch 常为 0，若按普通站排队会被快搜站整批插队、
    /// 排到后面的批次才开跑（2026-12-19 TG搜三壳对比：结果靠前
    /// 很快，我们却搜不到）。搜索调度按网盘源优先队处理。
    /// 聚合站种类（调度优先级用）：api 形态各接口不一
    /// （/spider/tgsou/3、/spider/nodejs_tgsou/3、尾斜杠、
    /// 大小写），精确匹配会漏判、TG搜又被排到后面；
    /// 按归一 api 段 + key/name 兜底识别。
    var searchAggregatorKind: String? {
        guard type == 3 else { return nil }
        let normalizedAPI = api.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let segments = normalizedAPI.split(separator: "/")
            .map(String.init)
        let loweredKey = key.lowercased()
        for kind in ["tgsou", "pansou", "tgchannel", "panlian"] {
            if segments.contains(kind)
                || segments.contains("nodejs_\(kind)")
                || loweredKey == kind
                || loweredKey == "nodejs_\(kind)" {
                return kind
            }
        }
        if name.contains("TG搜") { return "tgsou" }
        if name.contains("盘搜") { return "pansou" }
        return nil
    }
    var isSearchAggregator: Bool { searchAggregatorKind != nil }
    /// 已知以网盘分享提供资源的 CatVod 目录；仅用于分配搜索名额，
    /// 不表示其中每条线路都可用，也不改变首页和播放能力。
    var isCloudShareCatalog: Bool {
        type == 3 && [
            "/spider/mypan/3", "/spider/wogg/3", "/spider/duoduo/3", "/spider/huban/3",
            "/spider/muou/3", "/spider/kuaiying/3", "/spider/shandian/3",
            "/spider/labi/3", "/spider/huajuan/3", "/spider/guanying/3",
            "/spider/qwmkv/3", "/spider/libvio/3", "/spider/pianku/3",
            "/spider/woniu4k/3", "/spider/zhinan4k/3", "/spider/jutou/3",
            "/spider/pan123ziyuan/3", "/spider/yidong4k/3"
        ].contains(api)
    }
    /// 配置 hide=1 才隐藏（Android isHidden 口径）。
    var isHidden: Bool { hide == 1 }
    /// 首页默认挑选/回退资格：对齐 Android firstVisibleSite——站点本身
    /// 不因种类隐藏，豆瓣推荐、gengxin 只要配置没标 hide 就能当首页源，
    /// 只隐藏热门推荐（my0）分区。仅排除不支持协议、纯搜索源与 hide 站点。
    var isHomeEligible: Bool {
        isSupportedInSwift && !isSearchOnly && !isHidden
    }
    /// 用户显式选站资格：当前首页源即使 hide 也保留可选（Android
    /// switchSourceBeanList 保留 homeKey），故不看 hide。
    var isSelectableAsHome: Bool {
        isSupportedInSwift && !isSearchOnly
    }

    static let cloudPanKey = "builtin_cloudpan"
    static let kkPanSearchKey = "builtin_kkpans"
    static let cloudPanBundleURL = "https://raw.githubusercontent.com/qist/tvbox/master/cat/dist/index.js"
    static let panSearchAPI = "/spider/pansearch/3"

    static var cloudPan: SourceBean {
        SourceBean(
            key: cloudPanKey,
            name: "☁️ 网盘聚合",
            api: "/spider/cloudpan/3",
            searchable: 1,
            filterable: 0,
            quickSearch: 1,
            type: 3,
            jar: cloudPanBundleURL
        )
    }

    static var kkPanSearch: SourceBean {
        SourceBean(
            key: kkPanSearchKey,
            name: "🔎 KK网盘｜夸克",
            api: panSearchAPI,
            searchable: 1,
            filterable: 0,
            quickSearch: 1,
            type: 3,
            ext: #"{"engine":"kkpans"}"#,
            jar: cloudPanBundleURL
        )
    }

    /// Gateway 支持 Android Worker 的 csp_* JAR，以及原生 Node 的 CatVod `/spider/` 接口。
    var isSpiderGatewayCompatible: Bool {
        type == 3
            && (api.hasPrefix("csp_") || api.hasPrefix("/spider/"))
            && !(jar?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// 将已验证的 Guard、盘搜 JAR 与 DRPY 脚本协议替换为纯 Node 实现。
    func applyingNodeCompatibility(baseConfigURL: String? = nil) -> SourceBean {
        guard type == 3 else { return self }
        if api == "csp_YpanSoGuard" || api == "csp_MIPanSoGuard" {
            return nodeCompatiblePanSearch(engine: "kuafu")
        }
        if api == "csp_S_zpsGuard"
            || api == "csp_PanSearchGuard"
            || api == "csp_QuarkPanso" {
            return nodeCompatiblePanSearch(engine: "pansou")
        }
        if api == "csp_Funletu" || isDRPYScript(named: "funletu.js") {
            return nodeCompatiblePanSearch(engine: "funletu")
        }
        if isDRPYScript(named: "yyets.js") {
            return nodeCompatiblePanSearch(engine: "yyets")
        }
        if isDRPYScript(named: "kkpans.js") {
            return nodeCompatiblePanSearch(engine: "kkpans")
        }
        if api == "csp_QuarkShare",
           let listURL = resolvedQuarkShareListURL(baseConfigURL: baseConfigURL) {
            return nodeCompatiblePanSearch(
                engine: "quarkshare",
                additionalValues: ["listURL": listURL]
            )
        }
        guard api == "csp_SixVGuard" else { return self }
        return SourceBean(
            key: key,
            name: name,
            api: "/spider/xb6v/3",
            searchable: searchable,
            filterable: filterable,
            quickSearch: quickSearch,
            playerType: playerType,
            type: type,
            ext: ext ?? "https://www.xb6v.com/",
            jar: "https://raw.githubusercontent.com/qist/tvbox/master/cat/dist/index.js",
            hide: hide,
            danmaku: danmaku,
            header: header
        )
    }

    private func isDRPYScript(named scriptName: String) -> Bool {
        guard api.lowercased().contains("drpy"),
              let path = ext?.split(separator: "$", maxSplits: 1).first else {
            return false
        }
        let normalizedPath = String(path).lowercased()
        let normalizedName = scriptName.lowercased()
        return normalizedPath.hasSuffix("/\(normalizedName)")
            || normalizedPath == normalizedName
    }

    private func resolvedQuarkShareListURL(baseConfigURL: String?) -> String? {
        guard let ext else { return nil }
        let candidates = ext
            .components(separatedBy: "$$$")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let rawPath = candidates.last else { return nil }
        if rawPath.hasPrefix("http://") || rawPath.hasPrefix("https://") {
            return rawPath
        }
        guard let baseConfigURL,
              let baseURL = URL(string: baseConfigURL),
              let resolved = URL(string: rawPath, relativeTo: baseURL)?.absoluteURL,
              ["http", "https"].contains(resolved.scheme?.lowercased() ?? "") else {
            return nil
        }
        return resolved.absoluteString
    }

    private func nodeCompatiblePanSearch(
        engine: String,
        additionalValues: [String: Any] = [:]
    ) -> SourceBean {
        var values: [String: Any] = ["engine": engine]
        values.merge(additionalValues) { _, new in new }
        if let ext,
           let data = ext.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            values.merge(object) { current, _ in current }
        }
        let resolvedExt = (try? JSONSerialization.data(withJSONObject: values))
            .flatMap { String(data: $0, encoding: .utf8) }
        return SourceBean(
            key: key,
            name: name,
            api: Self.panSearchAPI,
            searchable: searchable,
            filterable: 0,
            quickSearch: quickSearch,
            playerType: playerType,
            type: type,
            ext: resolvedExt,
            jar: Self.cloudPanBundleURL,
            hide: hide,
            danmaku: danmaku,
            header: header
        )
    }
    
    /// Node type=3 在 macOS、iPhone 和 iPad 均由内置运行组件提供。
    var isSupportedInSwift: Bool {
        if type == 0 || type == 1 || type == 4 { return true }
        guard isSpiderGatewayCompatible else { return false }
#if os(macOS) || os(iOS)
        // Node 源走内置引擎；Android JAR（csp_）无运行环境。
        return api.hasPrefix("/spider/")
#else
        return SpiderGatewaySettings.isConfigured
#endif
    }
    
    /// 类型描述
    var typeDescription: String {
        switch type {
        case 0: return "XML"
        case 1: return "JSON"
        case 3: return api.hasPrefix("/spider/") ? "Node" : "JAR"
        case 4: return "Remote"
        default: return "未知"
        }
    }
    
    /// api 字段是否为有效 HTTP URL
    var isHttpApi: Bool {
        return api.hasPrefix("http://") || api.hasPrefix("https://")
    }
}
