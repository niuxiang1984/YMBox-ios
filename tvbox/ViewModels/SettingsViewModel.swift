import Foundation
import SwiftUI

/// 设置 ViewModel
@MainActor
class SettingsViewModel: ObservableObject {
    /// 全 App 共用同一实例：首页站点弹层、设置页、ContentView
    /// 此前各建一份，首页切换接口后设置页开关仍显示旧接口，
    /// 重启才同步。共用后任一处切换各处即时刷新。
    static let shared = SettingsViewModel()

    /// 当输入地址是“多仓库入口”时，先弹出候选仓库供用户确认。
    struct PendingMultiRepoSelection: Identifiable {
        /// 当前待选择的是点播仓库还是直播仓库。
        enum Target {
            case vod
            case live
            
            var title: String {
                switch self {
                case .vod: return "点播"
                case .live: return "直播"
                }
            }
        }
        
        let id = UUID()
        /// 目标类型。
        let target: Target
        /// 用户原始输入地址（用于后续“是否联动 live 地址”判断）。
        let sourceUrl: String
        /// 可选仓库列表。
        let options: [ApiConfig.MultiRepoOption]
    }
    
    /// 点播配置地址。
    @Published var vodApiUrl: String = ""
    /// 直播配置地址。
    @Published var liveApiUrl: String = ""
    /// 配置加载中状态。
    @Published var isLoadingConfig = false
    /// 配置错误提示。
    @Published var configError: String?
    /// 配置是否加载成功（供 UI 执行后续跳转/收起流程）。
    @Published var configSuccess = false
    /// 多仓库待选状态，为 nil 表示无需弹窗。
    @Published var pendingMultiRepoSelection: PendingMultiRepoSelection?
    /// 最近输入过的 API 历史。
    @Published var apiHistory: [String] = []
    /// 用户成功加载过的点播配置列表，保存在本机私有设置文件中。
    @Published var savedVodConfigs: [SavedVodConfig] = []
    /// 用户保存的直播订阅列表（名称 + 地址）。
    @Published var savedLiveConfigs: [SavedLiveConfig] = []
    /// 直播跟随点播源开关（默认开；旧数据按直播地址空否迁移）。
    @Published var liveFollowVod: Bool = true {
        didSet {
            UserDefaults.standard.set(liveFollowVod, forKey: HawkConfig.LIVE_FOLLOW_VOD)
        }
    }
    /// 新增/编辑接口表单的名称草稿（点播/直播共用，打开表单时回填）。
    @Published var configNameInput: String = ""
    /// 最近一次配置协议与兼容性检测结果。
    @Published var configInspectionResult: VodConfigInspectionResult?
    /// 快进/快退步长（秒）。
    @Published var playTimeStep: Int = 10
    /// 缓存占用展示文本。
    @Published var cacheSizeString: String = "0 KB"
    
    /// 快进步长候选项。
    let playTimeStepOptions: [Int] = [5, 10, 15, 30, 60]
    /// 随当前构建打包的候选配置；成功加载后也会加入用户的点播配置列表。
    let configPresets: [TVBoxConfigPreset] = TVBoxConfigPreset.all
    /// 多仓库选择前记录是否需要在最终加载后展示检测结果。
    private var presentsInspectionAfterPendingSelection = false

    /// 当前点播地址匹配到的用户配置。
    var selectedSavedVodConfig: SavedVodConfig? {
        Self.matchingSavedConfig(for: vodApiUrl, in: savedVodConfigs)
    }

    /// 设置页展示的当前点播配置名称。
    var currentVodConfigLabel: String {
        selectedSavedVodConfig?.name ?? (vodApiUrl.isEmpty ? "未配置" : "未加入列表")
    }
    
    /// 初始化时完成三件事：
    /// 1) 回填已保存的配置地址
    /// 2) 兼容老版本单一播放器字段到新字段
    /// 3) 回填播放/缓存相关设置
    init() {
        let defaults = UserDefaults.standard
        // 本地导入旧记录绝对路径迁移成相对标识并回写，
        // 容器变化后当前接口不再指向旧 UUID 目录。
        let storedVod = PrivateSettingsStore.value(
            for: .vodURL,
            migratingLegacyKey: HawkConfig.API_URL
        )
        let savedVod = LocalBundleStore.migratedReference(storedVod)
        vodApiUrl = savedVod
        let storedLive = PrivateSettingsStore.value(
            for: .liveURL,
            migratingLegacyKey: HawkConfig.LIVE_API_URL
        )
        liveApiUrl = LocalBundleStore.migratedReference(storedLive)
        if savedVod != storedVod {
            try? PrivateSettingsStore.save(
                savedVod, for: .vodURL, legacyKey: HawkConfig.API_URL)
        }
        if liveApiUrl != storedLive {
            try? PrivateSettingsStore.save(
                liveApiUrl, for: .liveURL,
                legacyKey: HawkConfig.LIVE_API_URL)
        }
        // 跟随开关迁移：无存值时直播地址为空=跟随、有地址=不跟随。
        if defaults.object(forKey: HawkConfig.LIVE_FOLLOW_VOD) == nil {
            liveFollowVod = liveApiUrl.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty
        } else {
            liveFollowVod = defaults.bool(forKey: HawkConfig.LIVE_FOLLOW_VOD)
        }
        defaults.set(liveFollowVod, forKey: HawkConfig.LIVE_FOLLOW_VOD)
        loadSavedVodConfigs(migratingCurrentURL: savedVod)
        loadSavedLiveConfigs(migratingCurrentURL: liveApiUrl)
        loadApiHistory()
        let hasLegacyPlayer = defaults.object(forKey: HawkConfig.PLAY_TYPE) != nil
        let legacyPlayerRaw = defaults.integer(forKey: HawkConfig.PLAY_TYPE)
        // 默认内核 KSPlayer（对齐 Rex）：点播/直播同口径。
        let defaultVodRaw = PlayerEngine.defaultEngine.rawValue
        let defaultLiveRaw = PlayerEngine.defaultEngine.rawValue
        // 一次性迁移：旧版把默认系统等内核写进了存储，与用户手动
        // 选择无法区分；iOS 单内核下统一切 KSPlayer 并落盘，
        // 之后 fromStoredValue 对旧值也恒迁移到 KSPlayer。
        if PlayerEngine.isAetherAvailable,
           !defaults.bool(forKey: HawkConfig.PLAY_KS_DEFAULT_MIGRATED) {
            defaults.set(true, forKey: HawkConfig.PLAY_KS_DEFAULT_MIGRATED)
            defaults.set(PlayerEngine.aether.rawValue, forKey: HawkConfig.PLAY_TYPE_VOD)
            defaults.set(PlayerEngine.aether.rawValue, forKey: HawkConfig.PLAY_TYPE_LIVE)
        }
        // 直播默认系统内核一次性迁移：上面的迁移把直播内核
        // 写死 AetherEngine，LiveView 的无存值判断永远走不到，
        // 且 fromStoredValue 会把 system 存值迁回 AE。AE 直播
        // load 后 3 秒异常退出（DVR/探针收紧均未解，用户
        // 2026-12-16），统一切系统内核落盘；之后用户在直播
        // 设置显式选 AE 不再被覆盖。
        if PlayerEngine.isAetherAvailable,
           !defaults.bool(forKey: HawkConfig.PLAY_LIVE_SYSTEM_MIGRATED) {
            defaults.set(true, forKey: HawkConfig.PLAY_LIVE_SYSTEM_MIGRATED)
            defaults.set(PlayerEngine.system.rawValue, forKey: HawkConfig.PLAY_TYPE_LIVE)
        }
        if defaults.object(forKey: HawkConfig.PLAY_TYPE_VOD) == nil {
            defaults.set(hasLegacyPlayer ? legacyPlayerRaw : defaultVodRaw, forKey: HawkConfig.PLAY_TYPE_VOD)
        }
        if defaults.object(forKey: HawkConfig.PLAY_TYPE_LIVE) == nil {
            defaults.set(hasLegacyPlayer ? legacyPlayerRaw : defaultLiveRaw, forKey: HawkConfig.PLAY_TYPE_LIVE)
        }
        let savedStep = defaults.integer(forKey: HawkConfig.PLAY_TIME_STEP)
        playTimeStep = savedStep > 0 ? savedStep : 10
        refreshCacheSize()
    }

    /// 确认检测结果后，再执行输入窗口的关闭动作。
    func dismissConfigInspection(closeInput: () -> Void = {}) {
        // 结果只消费一次；先清空再离开结果页，重新打开输入窗口时不会带入旧结果。
        configInspectionResult = nil
        closeInput()
    }

    /// 加载配置
    func loadConfig(presentInspection: Bool = false) async {
        guard !isLoadingConfig else { return }
        configInspectionResult = nil
        // 编辑表单/旧记录里粘的绝对本地路径也迁移，保存的
        // 当前接口与订阅列表只留相对标识。
        let trimmedVod = LocalBundleStore.migratedReference(vodApiUrl)
        let trimmedLive = LocalBundleStore.migratedReference(liveApiUrl)
        guard !trimmedVod.isEmpty else {
            configError = "请输入点播接口地址"
            return
        }
        
        isLoadingConfig = true
        CrashLogStore.breadcrumb("接口加载开始")
        configError = nil
        configSuccess = false
        pendingMultiRepoSelection = nil
        
        do {
            // 跟随开关开：直播用点播配置；关且填了直播地址才用单独地址。
            let resolvedLive = (liveFollowVod || trimmedLive.isEmpty)
                ? trimmedVod : trimmedLive
            
            // 若探测到多仓库入口，先中断加载并弹出候选，让用户显式选定目标仓库。
            if let pending = try await detectPendingMultiRepoSelection(
                vodUrl: trimmedVod,
                liveUrl: resolvedLive
            ) {
                presentsInspectionAfterPendingSelection = presentInspection
                pendingMultiRepoSelection = pending
                isLoadingConfig = false
                return
            }
            
            CrashLogStore.breadcrumb("接口配置拉取")
            try await ApiConfig.shared.loadConfigs(vodApiUrl: trimmedVod, liveApiUrl: resolvedLive)
            CrashLogStore.breadcrumb("接口配置拉取完成")
            // URL 可能含 Basic Auth 或签名参数，只写入当前用户私有文件。
            try PrivateSettingsStore.save(
                trimmedVod,
                for: .vodURL,
                legacyKey: HawkConfig.API_URL
            )
            try PrivateSettingsStore.save(
                trimmedLive,
                for: .liveURL,
                legacyKey: HawkConfig.LIVE_API_URL
            )
            vodApiUrl = trimmedVod
            liveApiUrl = trimmedLive
            addToApiHistory(trimmedVod)
            addToApiHistory(resolvedLive)
            let inspection = Self.inspectLoadedConfig(
                entryURL: trimmedVod,
                sources: ApiConfig.shared.sourceBeanList
            )
            do {
                try saveLoadedVodConfig(
                    url: trimmedVod,
                    inspection: inspection,
                    nameOverride: configNameInput
                )
                try saveLoadedLiveConfigIfNeeded(resolvedLive: resolvedLive)
                if presentInspection {
                    configInspectionResult = inspection
                }
            } catch {
                configError = "配置已加载，但无法保存到我的配置：\(error.localizedDescription)"
            }
            configSuccess = true
        } catch {
            CrashLogStore.breadcrumb("接口加载失败 \(error.localizedDescription.prefix(220))")
            configError = error.localizedDescription
        }
        
        isLoadingConfig = false
    }

    /// 选择候选配置并立即加载；成功后自动加入“我的点播配置”。
    /// 若加载失败，则恢复进入候选前的输入，避免未生效地址伪装成当前配置。
    func loadPreset(_ preset: TVBoxConfigPreset) async {
        guard preset.compatibility.isSelectable else { return }
        let previousVodUrl = vodApiUrl
        let previousLiveUrl = liveApiUrl
        vodApiUrl = preset.url
        configNameInput = preset.name
        await loadConfig(presentInspection: true)
        if !configSuccess, pendingMultiRepoSelection == nil {
            vodApiUrl = previousVodUrl
            liveApiUrl = previousLiveUrl
        }
    }

    /// 切换到用户已保存的点播配置。
    func loadSavedVodConfig(_ config: SavedVodConfig) async {
        guard !isLoadingConfig else { return }
        let previousVodUrl = vodApiUrl
        let previousLiveUrl = liveApiUrl
        vodApiUrl = config.url
        configNameInput = config.name
        // 列表已展示检测报告；切换只更新行状态，避免向隐藏的设置页发送 Alert。
        await loadConfig(presentInspection: false)
        if !configSuccess, pendingMultiRepoSelection == nil {
            vodApiUrl = previousVodUrl
            liveApiUrl = previousLiveUrl
        }
    }


    /// 用规范化后的 URL 判断当前地址是否来自某个构建候选。
    static func matchingPreset(
        for url: String,
        in presets: [TVBoxConfigPreset]
    ) -> TVBoxConfigPreset? {
        let normalizedURL = ApiConfig.normalizeConfigUrl(url)
        guard !normalizedURL.isEmpty else { return nil }
        return presets.first {
            ApiConfig.normalizeConfigUrl($0.url) == normalizedURL
        }
    }

    /// 用规范化后的 URL 判断当前地址是否已保存在用户配置列表。
    static func matchingSavedConfig(
        for url: String,
        in configs: [SavedVodConfig]
    ) -> SavedVodConfig? {
        let normalizedURL = ApiConfig.normalizeConfigUrl(url)
        guard !normalizedURL.isEmpty else { return nil }
        return configs.first {
            ApiConfig.normalizeConfigUrl($0.url) == normalizedURL
        }
    }

    /// 根据已解析出的站点类型生成协议和兼容性结论。
    static func inspectLoadedConfig(
        entryURL: String,
        sources: [SourceBean]
    ) -> VodConfigInspectionResult {
        let configurationProtocol = inferredConfigurationProtocol(for: entryURL)
        let pointSources = sources.filter { !$0.isSearchOnly }
        let sourceProtocols = Array(Set(pointSources.map(\.typeDescription))).sorted()
        let supportedCount = pointSources.filter(\.isSupportedInSwift).count
        let compatibility: SavedVodConfig.Compatibility
        if pointSources.isEmpty || supportedCount == 0 {
            compatibility = .incompatible
        } else if supportedCount == pointSources.count {
            compatibility = .compatible
        } else {
            compatibility = .partial
        }
        return VodConfigInspectionResult(
            configurationProtocol: configurationProtocol,
            sourceProtocols: sourceProtocols,
            compatibility: compatibility,
            supportedSourceCount: supportedCount,
            totalSourceCount: pointSources.count
        )
    }

    /// 无需发起网络请求即可识别的配置入口协议。
    static func inferredConfigurationProtocol(for entryURL: String) -> String {
        SpiderGatewayService.isCatVodBundleURL(entryURL)
            ? "CatVod JavaScript"
            : "TVBox JSON"
    }

    /// 设置页出现时，用当前已经加载完成的数据补齐旧配置的协议和适配状态。
    func refreshCurrentVodConfigInspectionIfAvailable() {
        let apiConfig = ApiConfig.shared
        let normalizedCurrent = ApiConfig.normalizeConfigUrl(vodApiUrl)
        let normalizedLoaded = ApiConfig.normalizeConfigUrl(apiConfig.configUrl)
        guard apiConfig.isLoaded,
              !normalizedCurrent.isEmpty,
              normalizedCurrent == normalizedLoaded else {
            return
        }

        let inspection = Self.inspectLoadedConfig(
            entryURL: vodApiUrl,
            sources: apiConfig.sourceBeanList
        )
        do {
            try saveLoadedVodConfig(url: vodApiUrl, inspection: inspection)
            configError = nil
        } catch {
            configError = "无法更新点播配置状态：\(error.localizedDescription)"
        }
    }
    
    /// 处理多仓库弹窗选择结果，并继续走统一加载流程。
    func selectPendingMultiRepoOption(_ option: ApiConfig.MultiRepoOption) async {
        guard let pending = pendingMultiRepoSelection else { return }
        let normalizedSource = ApiConfig.normalizeConfigUrl(pending.sourceUrl)
        
        switch pending.target {
        case .vod:
            let normalizedLive = ApiConfig.normalizeConfigUrl(liveApiUrl)
            // 若 live 输入与原始 vod 相同，说明用户希望两者共用，选择后同步更新。
            let shouldSyncLive = !liveApiUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && normalizedLive == normalizedSource
            vodApiUrl = option.url
            configNameInput = option.name
            if shouldSyncLive {
                liveApiUrl = option.url
            }
        case .live:
            liveApiUrl = option.url
        }
        
        pendingMultiRepoSelection = nil
        let presentInspection = presentsInspectionAfterPendingSelection
        presentsInspectionAfterPendingSelection = false
        await loadConfig(presentInspection: presentInspection)
    }
    
    /// 取消多仓库选择，恢复到普通待输入状态。
    func cancelPendingMultiRepoSelection() {
        pendingMultiRepoSelection = nil
        presentsInspectionAfterPendingSelection = false
        isLoadingConfig = false
    }
    
    /// 尝试识别输入地址是否为多仓库入口。
    /// - Returns: 需要弹窗选择时返回待选对象，否则返回 `nil`。
    private func detectPendingMultiRepoSelection(
        vodUrl: String,
        liveUrl: String
    ) async throws -> PendingMultiRepoSelection? {
        if let vodOptions = try await ApiConfig.shared.fetchMultiRepoOptions(from: vodUrl) {
            guard !vodOptions.isEmpty else {
                throw ConfigError.parseError("点播多仓库配置中没有可用地址")
            }
            return PendingMultiRepoSelection(
                target: .vod,
                sourceUrl: vodUrl,
                options: vodOptions
            )
        }
        
        let normalizedVod = ApiConfig.normalizeConfigUrl(vodUrl)
        let normalizedLive = ApiConfig.normalizeConfigUrl(liveUrl)
        guard normalizedLive != normalizedVod else {
            return nil
        }
        
        if let liveOptions = try await ApiConfig.shared.fetchMultiRepoOptions(from: liveUrl) {
            guard !liveOptions.isEmpty else {
                throw ConfigError.parseError("直播多仓库配置中没有可用地址")
            }
            return PendingMultiRepoSelection(
                target: .live,
                sourceUrl: liveUrl,
                options: liveOptions
            )
        }
        
        return nil
    }
    
    // MARK: - 用户点播配置

    /// 读取用户配置列表，并把升级前已经保存的当前点播地址纳入列表。
    private func loadSavedVodConfigs(migratingCurrentURL currentURL: String) {
        let stored = PrivateSettingsStore.value(for: .savedVodConfigs)
        var decoded = SavedVodConfig.decode(from: stored)
            .sorted { $0.lastUsedAt > $1.lastUsedAt }
        let decodedCount = decoded.count

        var needsPersistence = false
        // 本地导入旧记录绝对路径 → 相对标识；迁移后同名
        // 重复（旧路径一条、新标识一条）按身份去重留最近。
        for index in decoded.indices {
            let migrated = LocalBundleStore.migratedReference(decoded[index].url)
            if migrated != decoded[index].url {
                decoded[index].url = migrated
                needsPersistence = true
            }
        }
        var seenIdentities = Set<String>()
        decoded = decoded.filter {
            seenIdentities.insert(
                ApiConfig.normalizeConfigUrl($0.url)).inserted
        }
        savedVodConfigs = decoded
        if savedVodConfigs.count != decodedCount {
            needsPersistence = true
        }

        for index in savedVodConfigs.indices
        where ["待检测", "待重新加载检测"].contains(
            savedVodConfigs[index].configurationProtocol
        ) {
            savedVodConfigs[index].configurationProtocol = Self.inferredConfigurationProtocol(
                for: savedVodConfigs[index].url
            )
            needsPersistence = true
        }

        let trimmedURL = LocalBundleStore.migratedReference(currentURL)
        if !trimmedURL.isEmpty,
           Self.matchingSavedConfig(for: trimmedURL, in: savedVodConfigs) == nil {
            savedVodConfigs.insert(
                SavedVodConfig(
                    name: SavedVodConfig.displayName(for: trimmedURL),
                    url: trimmedURL,
                    configurationProtocol: Self.inferredConfigurationProtocol(for: trimmedURL),
                    compatibility: .unknown
                ),
                at: 0
            )
            needsPersistence = true
        }

        if needsPersistence {
            try? persistSavedVodConfigs()
        }
    }

    /// 新增或更新配置检测信息，并将最近使用项放到列表首位。
    private func saveLoadedVodConfig(
        url rawURL: String,
        inspection: VodConfigInspectionResult,
        nameOverride: String = ""
    ) throws {
        let url = LocalBundleStore.migratedReference(rawURL)
        let existing = Self.matchingSavedConfig(for: url, in: savedVodConfigs)
        let trimmedName = nameOverride.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let item = SavedVodConfig(
            id: existing?.id ?? UUID(),
            name: trimmedName.isEmpty
                ? (existing?.name ?? SavedVodConfig.displayName(for: url))
                : trimmedName,
            url: url,
            configurationProtocol: inspection.configurationProtocol,
            sourceProtocols: inspection.sourceProtocols,
            compatibility: inspection.compatibility,
            supportedSourceCount: inspection.supportedSourceCount,
            totalSourceCount: inspection.totalSourceCount,
            protocolCheckedAt: inspection.checkedAt,
            lastUsedAt: Date(),
            disabled: existing?.disabled
        )
        savedVodConfigs.removeAll {
            ApiConfig.normalizeConfigUrl($0.url) == ApiConfig.normalizeConfigUrl(url)
        }
        savedVodConfigs.insert(item, at: 0)
        if savedVodConfigs.count > 30 {
            savedVodConfigs = Array(savedVodConfigs.prefix(30))
        }
        try persistSavedVodConfigs()
        SourceVerificationStore.shared.register(configURL: url, sources: ApiConfig.shared.sourceBeanList)
    }

    // MARK: - 直播订阅与订阅编辑

    private func loadSavedLiveConfigs(migratingCurrentURL currentURL: String) {
        let stored = PrivateSettingsStore.value(for: .savedLiveConfigs)
        var decoded = SavedLiveConfig.decode(from: stored)
            .sorted { $0.lastUsedAt > $1.lastUsedAt }
        let decodedCount = decoded.count
        var needsPersistence = false
        for index in decoded.indices {
            let migrated = LocalBundleStore.migratedReference(decoded[index].url)
            if migrated != decoded[index].url {
                decoded[index].url = migrated
                needsPersistence = true
            }
        }
        var seenIdentities = Set<String>()
        decoded = decoded.filter {
            seenIdentities.insert(
                ApiConfig.normalizeConfigUrl($0.url)).inserted
        }
        savedLiveConfigs = decoded
        if savedLiveConfigs.count != decodedCount {
            needsPersistence = true
        }
        let trimmed = LocalBundleStore.migratedReference(currentURL)
        guard !trimmed.isEmpty,
              !savedLiveConfigs.contains(where: {
                  ApiConfig.normalizeConfigUrl($0.url)
                      == ApiConfig.normalizeConfigUrl(trimmed)
              }) else {
            if needsPersistence { try? persistSavedLiveConfigs() }
            return
        }
        savedLiveConfigs.insert(
            SavedLiveConfig(
                name: SavedVodConfig.displayName(for: trimmed),
                url: trimmed
            ),
            at: 0
        )
        try? persistSavedLiveConfigs()
    }

    /// 直播地址单独填写且加载成功时加入直播订阅列表（名称取表单草稿）。
    private func saveLoadedLiveConfigIfNeeded(resolvedLive: String) throws {
        let trimmedLive = LocalBundleStore.migratedReference(liveApiUrl)
        guard !liveFollowVod, !trimmedLive.isEmpty else { return }
        let existing = savedLiveConfigs.first {
            ApiConfig.normalizeConfigUrl($0.url)
                == ApiConfig.normalizeConfigUrl(trimmedLive)
        }
        let trimmedName = configNameInput.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let item = SavedLiveConfig(
            id: existing?.id ?? UUID(),
            name: trimmedName.isEmpty
                ? (existing?.name ?? SavedVodConfig.displayName(for: trimmedLive))
                : trimmedName,
            url: trimmedLive,
            disabled: existing?.disabled,
            lastUsedAt: Date()
        )
        savedLiveConfigs.removeAll {
            ApiConfig.normalizeConfigUrl($0.url)
                == ApiConfig.normalizeConfigUrl(trimmedLive)
        }
        savedLiveConfigs.insert(item, at: 0)
        if savedLiveConfigs.count > 30 {
            savedLiveConfigs = Array(savedLiveConfigs.prefix(30))
        }
        try persistSavedLiveConfigs()
    }

    private func persistSavedLiveConfigs() throws {
        let encoded = try SavedLiveConfig.encode(savedLiveConfigs)
        try PrivateSettingsStore.save(encoded, for: .savedLiveConfigs)
    }

    /// 当前直播订阅（非跟随态且地址命中列表）。
    var selectedSavedLiveConfig: SavedLiveConfig? {
        guard !liveFollowVod else { return nil }
        return savedLiveConfigs.first {
            ApiConfig.normalizeConfigUrl($0.url)
                == ApiConfig.normalizeConfigUrl(liveApiUrl)
        }
    }

    /// 切换直播订阅：关跟随、用该地址重载配置。
    func loadSavedLiveConfig(_ config: SavedLiveConfig) async {
        guard !isLoadingConfig else { return }
        let previousLive = liveApiUrl
        let previousFollow = liveFollowVod
        liveApiUrl = config.url
        liveFollowVod = false
        configNameInput = config.name
        await loadConfig()
        if !configSuccess, pendingMultiRepoSelection == nil {
            liveApiUrl = previousLive
            liveFollowVod = previousFollow
        }
    }

    /// 直播回到跟随点播源并重载。
    func followVodForLive() async {
        guard !liveFollowVod else { return }
        liveFollowVod = true
        await loadConfig()
    }

    /// 编辑点播订阅名称/地址；改了当前源地址自动切到新地址。
    func updateSavedVodConfig(
        _ config: SavedVodConfig, name: String, url: String
    ) async {
        let trimmedURL = LocalBundleStore.migratedReference(url)
        guard !trimmedURL.isEmpty,
              let index = savedVodConfigs.firstIndex(where: { $0.id == config.id })
        else { return }
        let isCurrent = ApiConfig.normalizeConfigUrl(vodApiUrl)
            == ApiConfig.normalizeConfigUrl(config.url)
        var updated = savedVodConfigs[index]
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.name = trimmedName.isEmpty
            ? SavedVodConfig.displayName(for: trimmedURL) : trimmedName
        updated.url = trimmedURL
        savedVodConfigs[index] = updated
        do {
            try persistSavedVodConfigs()
            configError = nil
        } catch {
            configError = error.localizedDescription
            return
        }
        if isCurrent {
            vodApiUrl = trimmedURL
            configNameInput = updated.name
            await loadConfig()
        }
    }

    /// 编辑直播订阅名称/地址；改了当前直播地址自动重载。
    func updateSavedLiveConfig(
        _ config: SavedLiveConfig, name: String, url: String
    ) async {
        let trimmedURL = LocalBundleStore.migratedReference(url)
        guard !trimmedURL.isEmpty,
              let index = savedLiveConfigs.firstIndex(where: { $0.id == config.id })
        else { return }
        let isCurrent = !liveFollowVod
            && ApiConfig.normalizeConfigUrl(liveApiUrl)
                == ApiConfig.normalizeConfigUrl(config.url)
        var updated = savedLiveConfigs[index]
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.name = trimmedName.isEmpty
            ? SavedVodConfig.displayName(for: trimmedURL) : trimmedName
        updated.url = trimmedURL
        savedLiveConfigs[index] = updated
        do {
            try persistSavedLiveConfigs()
            configError = nil
        } catch {
            configError = error.localizedDescription
            return
        }
        if isCurrent {
            liveApiUrl = trimmedURL
            configNameInput = updated.name
            await loadConfig()
        }
    }

    /// 批量删除点播订阅：正在使用的源跳过，返回跳过数量。
    @discardableResult
    func removeSavedVodConfigs(ids: Set<UUID>) -> Int {
        var skipped = 0
        let removable = savedVodConfigs.filter { config in
            guard ids.contains(config.id) else { return false }
            if ApiConfig.normalizeConfigUrl(vodApiUrl)
                == ApiConfig.normalizeConfigUrl(config.url) {
                skipped += 1
                return false
            }
            return true
        }
        let removableIDs = Set(removable.map(\.id))
        savedVodConfigs.removeAll { removableIDs.contains($0.id) }
        do {
            try persistSavedVodConfigs()
            for config in removable {
                SourceVerificationStore.shared.remove(configURL: config.url)
            }
            configError = nil
        } catch {
            configError = error.localizedDescription
        }
        return skipped
    }

    /// 批量删除直播订阅：正在使用的跳过；删空自动转跟随。
    @discardableResult
    func removeSavedLiveConfigs(ids: Set<UUID>) -> Int {
        var skipped = 0
        savedLiveConfigs.removeAll { config in
            guard ids.contains(config.id) else { return false }
            if !liveFollowVod,
               ApiConfig.normalizeConfigUrl(liveApiUrl)
                == ApiConfig.normalizeConfigUrl(config.url) {
                skipped += 1
                return false
            }
            return true
        }
        do {
            try persistSavedLiveConfigs()
            configError = nil
        } catch {
            configError = error.localizedDescription
        }
        if savedLiveConfigs.isEmpty {
            liveFollowVod = true
        }
        return skipped
    }

    /// 解除已禁用标记（确认启用后调用）。
    func enableSavedVodConfig(_ config: SavedVodConfig) {
        guard let index = savedVodConfigs.firstIndex(
            where: { $0.id == config.id }) else { return }
        savedVodConfigs[index].disabled = nil
        try? persistSavedVodConfigs()
    }

    func enableSavedLiveConfig(_ config: SavedLiveConfig) {
        guard let index = savedLiveConfigs.firstIndex(
            where: { $0.id == config.id }) else { return }
        savedLiveConfigs[index].disabled = nil
        try? persistSavedLiveConfigs()
    }

    /// 换仓：拉当前点播订阅的多仓选项，有则弹选择窗。
    func requestWarehouseSelection() async {
        guard !isLoadingConfig else { return }
        let current = vodApiUrl.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !current.isEmpty else {
            configError = "尚未配置点播订阅"
            return
        }
        isLoadingConfig = true
        defer { isLoadingConfig = false }
        do {
            if let options = try await ApiConfig.shared
                .fetchMultiRepoOptions(from: current), !options.isEmpty {
                presentsInspectionAfterPendingSelection = false
                pendingMultiRepoSelection = PendingMultiRepoSelection(
                    target: .vod, sourceUrl: current, options: options
                )
                configError = nil
            } else {
                configError = "当前订阅不是多仓配置"
            }
        } catch {
            configError = error.localizedDescription
        }
    }

    private func persistSavedVodConfigs() throws {
        let encoded = try SavedVodConfig.encode(savedVodConfigs)
        try PrivateSettingsStore.save(encoded, for: .savedVodConfigs)
    }

    // MARK: - API 历史
    
    /// 读取 API 历史。
    private func loadApiHistory() {
        let defaults = UserDefaults.standard
        let stored = defaults.stringArray(forKey: "api_history") ?? []
        var seen = Set<String>()
        apiHistory = stored
            .map { LocalBundleStore.migratedReference($0) }
            .filter { !SensitiveURLRedactor.containsSensitiveData($0) }
            .filter { seen.insert($0).inserted }
        // 升级时主动移除旧版留下的带凭据历史。
        if apiHistory != stored {
            defaults.set(apiHistory, forKey: "api_history")
        }
    }
    
    /// 新增历史并去重，最多保留 10 条。
    private func addToApiHistory(_ url: String) {
        guard !SensitiveURLRedactor.containsSensitiveData(url) else { return }
        apiHistory.removeAll { $0 == url }
        apiHistory.insert(url, at: 0)
        if apiHistory.count > 10 {
            apiHistory = Array(apiHistory.prefix(10))
        }
        UserDefaults.standard.set(apiHistory, forKey: "api_history")
    }
    
    /// 删除单条 API 历史。
    func removeApiHistory(_ url: String) {
        apiHistory.removeAll { $0 == url }
        UserDefaults.standard.set(apiHistory, forKey: "api_history")
    }
    
    /// 清除所有缓存
    func clearCache() {
        URLCache.shared.removeAllCachedResponses()
        ImageLoader.shared.clearCache()
        ImageCache.shared.clear()
        refreshCacheSize()
    }
    
    /// 设置快进步长
    func setPlayTimeStep(_ step: Int) {
        guard step > 0 else { return }
        playTimeStep = step
        UserDefaults.standard.set(step, forKey: HawkConfig.PLAY_TIME_STEP)
    }
    
    
    
    /// 统计并刷新缓存占用展示（网络缓存 + 图片缓存磁盘占用）。
    private func refreshCacheSize() {
        let sharedDisk = URLCache.shared.currentDiskUsage
        let imageDisk = ImageLoader.shared.cacheUsage.disk
        cacheSizeString = Self.formatSize(bytes: sharedDisk + imageDisk)
    }
    
    /// 格式化字节大小。
    private static func formatSize(bytes: Int) -> String {
        let size = max(0, bytes)
        if size < 1024 * 1024 {
            return String(format: "%.1f KB", Double(size) / 1024.0)
        }
        return String(format: "%.1f MB", Double(size) / 1024.0 / 1024.0)
    }
}
