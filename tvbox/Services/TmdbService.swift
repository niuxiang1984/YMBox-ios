import Foundation

/// TMDB 元数据服务（对齐 Android TmdbApi/TmdbPoster/TmdbImages）。
///
/// 设置键与 Android KV 同名：tmdb_enable / tmdb_poster_style / tmdb_api_key /
/// tmdb_api_base / tmdb_image_base。Key 留空时用内置公共 Key（界面只显占位
/// 文案，不展示真实值）；默认线路 api.tmdb.org + images.tmdb.org/t/p，
/// 代理地址可改。匹配口径同 Android：清洗片名后 search/multi，
/// 标题/原名归一化完全相等候选内按年份距离决胜；结果内存+落盘缓存，
/// 并发限 4 路，失败静默回退站点数据。
enum TmdbSettings {
static let enableKey = "tmdb_enable"
static let posterStyleKey = "tmdb_poster_style"
static let apiKeyKey = "tmdb_api_key"
static let apiBaseKey = "tmdb_api_base"
static let imageBaseKey = "tmdb_image_base"
static let homeCoverStyleKey = "tmdb_home_cover_style"
static let detailCoverStyleKey = "tmdb_detail_cover_style"

static let defaultApiBase = "https://api.tmdb.org"
static let defaultImageBase = "https://images.tmdb.org/t/p"

/// 内置公共 Key（与 Android 壳子同值）：设置留空时使用，界面不展示。
static var builtinApiKey: String {
ObfuscatedString.decode([62, 108, 104, 109, 110, 110, 105, 104, 102, 102, 100, 52, 97, 49, 48, 51, 127, 127, 127, 42, 122, 43, 116, 117, 123, 38, 34, 35, 37, 36, 37, 114], key: 0x5A)
}

static var isEnabled: Bool {
UserDefaults.standard.object(forKey: enableKey) as? Bool ?? true
}

/// 海报展示样式：0 固定 / 1 随机 / 2 轮播（对齐 Android TmdbPosterStyle）。
static var posterStyle: Int {
min(max(UserDefaults.standard.integer(forKey: posterStyleKey), 0), 2)
}

/// 封面样式：0 海报 / 1 横向背景图（Rex 首页/详情封面样式各一份）。
static var homeCoverStyle: Int {
min(max(UserDefaults.standard.integer(forKey: homeCoverStyleKey), 0), 1)
}
static var detailCoverStyle: Int {
min(max(UserDefaults.standard.integer(forKey: detailCoverStyleKey), 0), 1)
}
/// 优先高清无字海报：选项已删除，固定默认开（忽略旧存值），
/// 海报本身无字，片名靠 Logo 叠加。
static var preferTextlessPoster: Bool { true }
/// Logo/海报语言选项已删除，固定默认：Logo 中文优先，
/// 海报跟随默认（无字优先），忽略旧版本存值。
/// 选图签名含选图/匹配逻辑版本位（尾部 v2）：logo 四项修
/// （vod_en 别名候选、alternative_titles、SVG logo 不再丢弃、
/// nil logo 负缓存 TTL）上线后，新匹配写新签名键。旧签名
/// 条目不 prune 删除：重匹配不保证成功（TMDB 改名/搜索索引
/// 变化时站源名可能搜不到，如「以他人之名」TMDB 中文别名
/// 已是「以他之名」、搜索零结果），删掉旧条目就把已缓存的
/// 高清海报/logo 路径一并丢了，图片文件还在也无从引用。
/// 旧条目作 fallback 种子先出图，命中时迁移到新键并后台
/// 刷新选图/logo；刷新失败保留旧图，不负缓存遮蔽。
static var selectionSignature: String { "sel|1|0|v2" }

static var customApiKey: String {
(UserDefaults.standard.string(forKey: apiKeyKey) ?? "")
.trimmingCharacters(in: .whitespacesAndNewlines)
}

static var effectiveApiKey: String {
customApiKey.isEmpty ? builtinApiKey : customApiKey
}

static var isActive: Bool { isEnabled && !effectiveApiKey.isEmpty}

static func normalizeBase(_ raw: String) -> String {
var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
while value.hasSuffix("/") { value.removeLast()}
return value
}

static func isValidBase(_ value: String) -> Bool {
let normalized = normalizeBase(value)
guard normalized.hasPrefix("http://") || normalized.hasPrefix("https://") else { return false}
return URL(string: normalized)?.host != nil
}

static var apiBase: String {
let configured = normalizeBase(UserDefaults.standard.string(forKey: apiBaseKey) ?? "")
// 非法代理地址（旧版本落盘的存量值）请求时回退官方线路。
return configured.isEmpty || !isValidBase(configured) ? defaultApiBase : configured
}

/// 图片地址必须带 /t/p，用户只填域名时自动补（同 Android）。
static var imageBase: String {
var base = normalizeBase(UserDefaults.standard.string(forKey: imageBaseKey) ?? "")
if base.isEmpty || !isValidBase(base) { return defaultImageBase}
if !base.hasSuffix("/t/p") { base += "/t/p"}
return base
}

static func imageURL(path: String?, size: String) -> URL? {
guard let path, !path.isEmpty else { return nil}
return URL(string: imageBase + "/" + size + path)
}
}

/// TMDB 匹配结果（落盘缓存同构）。
struct TmdbMatch: Codable, Equatable {
var id: Int
var mediaType: String // movie / tv
var title: String
var rating: Double
var posterPaths: [String]
var backdropPath: String?
var logoPath: String?
/// logo 确认无可用（/images 成功但选不出）的时间戳：
/// 负缓存 TTL（7 天，同 Android）内不再补拉，过期后
/// revalidate 重试；旧缓存无此字段可选解码，nil logo
/// 且无时间戳视为可立即补拉。logo 补到后清零。
var logoCheckedAt: Date?
var cast: [TmdbCastMember]
var overview: String
// 详情元数据增项（Rex 对齐批）：旧缓存无此字段，全部可选解码。
var releaseDate: String?
var region: String?
var episodeCountTotal: Int?
var seasons: [TmdbSeasonInfo]?
var networks: [TmdbNetworkInfo]?
var genres: [String]?
var runtimeMinutes: Int?
var trailerKey: String?
var backdropPaths: [String]?
var originalLanguage: String?
/// 无字海报组（iso_639_1 为空，vote/宽度降序）；nil=旧缓存未重选，
/// 空数组=确认无无字海报。详情轮播/随机只在此组内取（对齐安卓）。
var textlessPosterPaths: [String]?
/// 快速路径（search+images）结果标记：已落盘供冷启动同步出图，
/// 但缺 detail 元数据，match() 命中时只补 detail 不直接当全量返回。
/// nil=旧缓存/全量结果。
var isPosterOnly: Bool?

struct TmdbSeasonInfo: Codable, Equatable, Identifiable {
var seasonNumber: Int
var episodeCount: Int
var name: String
var id: Int { seasonNumber }
}

struct TmdbNetworkInfo: Codable, Equatable, Identifiable {
var name: String
var logoPath: String?
var id: String { name }
var logoURL: URL? {
 // SVG logo 只在 original 档有真文件，w185 会 404；
 // 位图仍走 w185。渲染由图片加载层接 SVG 渲染器。
 let size = (logoPath ?? "").lowercased().hasSuffix(".svg")
 ? "original" : "w185"
 return TmdbSettings.imageURL(path: logoPath, size: size)
}
}

struct TmdbCastMember: Codable, Equatable, Identifiable {
var name: String
var character: String
var profilePath: String?
var personId: Int?
var id: String { name + "|" + character}
}

/// 首页/详情同图保证：固定/轮播取选图首张，随机按片名 hash 稳定取，
/// 首页 Hero 与详情头图共用此口径（详情轮播档从此张起轮换）。
/// 选图池：固定无字优先，有无字海报就只在无字组内选
/// （固定/随机/轮播同口径，对齐安卓详情轮播只用无字海报）；
/// 无无字才退回全部海报组。
var preferredPosterPaths: [String] {
if TmdbSettings.preferTextlessPoster,
let textless = textlessPosterPaths, !textless.isEmpty {
return textless
}
return posterPaths
}
func selectedPosterPath(name: String) -> String? {
let pool = preferredPosterPaths
guard !pool.isEmpty else { return nil }
if TmdbSettings.posterStyle == 1 {
var hash: UInt64 = 5381
for scalar in name.unicodeScalars {
hash = hash &* 33 &+ UInt64(scalar.value)
}
return pool[Int(hash % UInt64(pool.count))]
}
return pool.first
}
func selectedPosterURL(name: String, size: String) -> URL? {
TmdbSettings.imageURL(path: selectedPosterPath(name: name), size: size)
}
var posterURL: URL? { TmdbSettings.imageURL(path: posterPaths.first, size: "w500")}
/// LARGE 档（Android PosterSize.LARGE）：详情海报。
var largePosterURL: URL? { TmdbSettings.imageURL(path: posterPaths.first, size: "w780")}
/// FULL 档（Android PosterSize.FULL）：竖屏 Hero（屏宽像素 >800 时 Android 即取 original）。
var fullPosterURL: URL? { TmdbSettings.imageURL(path: posterPaths.first, size: "original")}
var backdropURL: URL? { backdropURL(size: "w1280")}
func backdropURL(size: String) -> URL? {
TmdbSettings.imageURL(path: backdropPath, size: size)
}
var logoURL: URL? {
 // SVG logo 只在 original 档有真文件，w780 会 404；
 // 位图仍走 w780。渲染由图片加载层接 SVG 渲染器。
 let size = (logoPath ?? "").lowercased().hasSuffix(".svg")
 ? "original" : "w780"
 return TmdbSettings.imageURL(path: logoPath, size: size)
}
var ratingText: String? { rating > 0 ? String(format: "%.1f", rating) : nil}
}

/// TMDB API 请求优先级（借鉴 261124 焦点优先）：限流排队时
/// Hero 当前页 > 邻页 > 卡片 > 后台补全，后到高优先级插队到
/// 低优先级等待者之前（已在飞的不抢占）。
enum TmdbPriority: Int, Comparable, Sendable {
case background = 0
case card = 1
case neighbor = 2
case hero = 3
static func < (lhs: TmdbPriority, rhs: TmdbPriority) -> Bool {
lhs.rawValue < rhs.rawValue
}
}

/// 落盘匹配表同步快照：冷启动 Hero 首帧同步命中落盘匹配
/// （借鉴 261124 匹配缓存落盘同步命中），不先闪站点图再等
/// actor 异步返回。整表只解码一次，actor 写入时同步更新，
/// 清缓存时置空防复活。图片本体走自有文件缓存本地读。
final class TmdbDiskSnapshot: @unchecked Sendable {
static let shared = TmdbDiskSnapshot()
static let key = "tmdb_match_cache_v1"
private let lock = NSLock()
private var table: [String: TmdbMatch]?
private init() {}
func loadedTable() -> [String: TmdbMatch] {
lock.lock()
defer { lock.unlock() }
if let table { return table }
var decoded: [String: TmdbMatch] = [:]
if let data = UserDefaults.standard.data(forKey: Self.key),
let value = try? JSONDecoder().decode(
[String: TmdbMatch].self, from: data) {
decoded = value
}
table = decoded
return decoded
}
func match(forKey key: String) -> TmdbMatch? {
loadedTable()[key]
}
func set(_ match: TmdbMatch, forKey key: String) {
lock.lock()
defer { lock.unlock() }
if table == nil { table = [:] }
table?[key] = match
}
func invalidate() {
lock.lock()
defer { lock.unlock() }
table = [:]
}
/// 整表替换（旧签名条目 prune 后与 actor 落盘表对齐，
/// 防同步快照仍命中已被 prune 的旧条目）。
func replaceAll(_ newTable: [String: TmdbMatch]) {
lock.lock()
defer { lock.unlock() }
table = newTable
}
}

extension Notification.Name {
/// 后台刷新选图（logo/海报组/无字组/背景变化）时
/// 广播：userInfo["cacheKey"] 为匹配缓存键、
/// userInfo["match"] 为更新后的 TmdbMatch。详情/Hero
/// 已上屏的旧状态据此回刷，不必退出重进。
static let tmdbLogoUpdated = Notification.Name("tmdbLogoUpdated")
}

actor TmdbService {
static let shared = TmdbService()

/// 冷启动同步命中落盘匹配（全量或快速结果均可先出图，
/// 快速结果的 detail 补全仍由 matchPoster 后台触发）。
nonisolated static func synchronousDiskMatch(name: String,
year: String, altName: String = "") -> TmdbMatch? {
guard TmdbSettings.isActive,
let prepared = prepareQuery(name: name, year: year, altName: altName)
else { return nil }
if let exact = TmdbDiskSnapshot.shared.match(
forKey: prepared.cacheKey) {
return exact
}
// 旧签名条目 fallback：首帧先出已缓存高清图/logo，
// 迁移与后台刷新由 matchPoster/match 命中时触发。
return legacyMatch(
in: TmdbDiskSnapshot.shared.loadedTable(),
baseKey: prepared.baseKey, tvOnly: prepared.tvOnly,
excluding: prepared.cacheKey)
}

/// 匹配缓存键（详情/Hero 收到 logo 回刷通知时比对自己
/// 当前片是否命中）；片名清洗后为空返回 nil。
nonisolated static func cacheKey(name: String, year: String,
altName: String = "") -> String? {
prepareQuery(name: name, year: year, altName: altName)?.cacheKey
}

/// 一次匹配的清洗后入参：主查询名、vod_en 别名候选、
/// 季号 tvOnly 约束与缓存键。缓存键含别名与 tv 标记：
/// 同名同年但别名不同/季号有无的条目不互相毒化
/// （先无别名匹配错/无结果，后带别名应能重新匹配）。
struct PreparedQuery {
var query: String
var altQuery: String
var year: Int
var tvOnly: Bool
var cacheKey: String
/// 归一化片名|年份：旧签名/异别名条目 fallback 查找前缀。
var baseKey: String
}
nonisolated static func prepareQuery(name: String, year: String,
altName: String) -> PreparedQuery? {
let query = cleanTitle(name)
guard !query.isEmpty else { return nil }
let altQuery = cleanTitle(altName)
let yearInt = Int(year.prefix(4)) ?? 0
let tvOnly = hasSeasonMarker(name) || hasSeasonMarker(altName)
let baseKey = normalize(query) + "|" + String(yearInt)
var key = baseKey
if tvOnly { key += "|tv" }
let altNormalized = normalize(altQuery)
if !altQuery.isEmpty, altNormalized != normalize(query) {
key += "|alt:" + altNormalized
}
key += "|" + TmdbSettings.selectionSignature
return PreparedQuery(query: query, altQuery: altQuery,
year: yearInt, tvOnly: tvOnly, cacheKey: key,
baseKey: baseKey)
}

/// 旧签名/异别名落盘条目 fallback 挑选：同归一化片名+年份
/// 前缀、非当前键的条目里，优先有 logo、有无字海报组、
/// 全量结果、海报多的。季号条目只认带 tv 标记的旧键，
/// 防同名电影旧条目顶替剧集；非季号优先非 tv 键。
nonisolated static func legacyMatch(
in table: [String: TmdbMatch], baseKey: String,
tvOnly: Bool, excluding currentKey: String) -> TmdbMatch? {
let prefix = baseKey + "|"
let candidates = table.filter {
$0.key != currentKey && $0.key.hasPrefix(prefix)
}
guard !candidates.isEmpty else { return nil }
func isTVKey(_ key: String) -> Bool {
key.split(separator: "|").contains("tv")
}
let pool: [String: TmdbMatch]
if tvOnly {
pool = candidates.filter { isTVKey($0.key) }
guard !pool.isEmpty else { return nil }
} else {
let nonTV = candidates.filter { !isTVKey($0.key) }
pool = nonTV.isEmpty ? candidates : nonTV
}
func rank(_ match: TmdbMatch) -> [Int] {
[
match.logoPath != nil ? 0 : 1,
match.textlessPosterPaths != nil ? 0 : 1,
match.isPosterOnly == true ? 1 : 0,
-match.posterPaths.count,
-(match.backdropPaths?.count ?? 0),
]
}
return pool.sorted { a, b in
let ra = rank(a.value), rb = rank(b.value)
if ra != rb { return ra.lexicographicallyPrecedes(rb) }
return a.key < b.key
}.first?.value
}

/// 季号标记（第X季 / Season X / SxxEyy）：带季号的
/// 条目只匹配 tv，避免同名电影抢匹配（对齐 Android）。
nonisolated static func hasSeasonMarker(_ raw: String) -> Bool {
raw.range(of: #"第[一二三四五六七八九十百零两0-9]+季|Season\s*\d+|\bS\d{1,2}E\d{1,3}\b"#,
options: [.regularExpression, .caseInsensitive]) != nil
}

/// logo 负缓存 TTL：确认无 logo 后 7 天内不补拉
/// （同 Android），过期由 revalidate 重试，不再永久 nil。
nonisolated static let logoNegativeTTL: TimeInterval = 7 * 24 * 3600
nonisolated static func logoNegativeExpired(_ match: TmdbMatch,
now: Date = Date()) -> Bool {
guard match.logoPath == nil else { return false }
guard let checkedAt = match.logoCheckedAt else { return true }
return now.timeIntervalSince(checkedAt) >= logoNegativeTTL
}

/// 进后台立即落盘待写表，杀进程重进不丢快速结果。
func flushDiskPersist() {
diskPersistGeneration += 1
persistDisk(generation: diskPersistGeneration)
}

private var memoryCache: [String: TmdbMatch?] = [:]
private var inFlight: [String: Task<TmdbMatch?, Never>] = [:]
/// 海报快速路径缓存（search+images，不含详情元数据）：Hero/卡片先出图，
/// 完整匹配后台补齐落盘，详情页仍走 match() 全量。
private var posterCache: [String: TmdbMatch] = [:]
private var posterInFlight: [String: Task<TmdbMatch?, Never>] = [:]
/// 快速路径 images 是否已成功应用选图：后台补全据此决定
/// detail 是否还要 append images / 重拉 /images。
private var posterImagesApplied: Set<String> = []
/// 负缓存（确认无匹配）时间戳，TTL 30 分钟后可重试；
/// 请求失败不进负缓存。旧版 nil 钉死整个会话。
private var negativeCache: [String: Date] = [:]
/// 后台补 detail 失败时间：5 分钟内不因卡片反复出现重试
/// （前台 match() 不受此限，详情页打开仍立即补）。
private var fullMatchFailedAt: [String: Date] = [:]
private static let negativeTTL: TimeInterval = 30 * 60
/// 本会话已补拉过 Logo 的缓存键（成功/确认无 Logo 才记，失败不记待重试）。
private var logoRevalidated: Set<String> = []
/// 本会话已后台重选过图片的缓存键（旧缓存无字组自愈，失败不记待重试）。
private var imageRevalidated: Set<String> = []
private var episodesCache: [String: [TmdbEpisodeInfo]] = [:]
private var personCache: [Int: TmdbPersonInfo?] = [:]
private var similarCache: [String: [TmdbSimilarItem]] = [:]
/// 并发限流：同时最多 4 路 TMDB 请求，避免塞满网络。
private var running = 0
private struct Waiter {
var priority: TmdbPriority
var seq: Int
var continuation: CheckedContinuation<Void, Never>
}
private var waiters: [Waiter] = []
private var waiterSeq = 0
private let session: URLSession = {
let config = URLSessionConfiguration.default
// API 主链 6s（借鉴 261124）：旧版 12s 时慢线路把限流
// 名额占满，Hero 当前页排在卡片/后台后面干等。
config.timeoutIntervalForRequest = 6
config.timeoutIntervalForResource = 12
return URLSession(configuration: config)
}()

private init() {}

// MARK: 对外

/// 按片名+年份匹配（altName 为 vod_en 第二候选名）；
/// 未启用/无结果/失败返回 nil（调用方回退站点数据）。
func match(name: String, year: String, altName: String = "",
priority: TmdbPriority = .card) async -> TmdbMatch? {
guard TmdbSettings.isActive,
let prepared = Self.prepareQuery(name: name, year: year, altName: altName)
else { return nil }
let query = prepared.query
let yearInt = prepared.year
let cacheKey = prepared.cacheKey
if let cached = memoryCache[cacheKey], let cached {
revalidateInBackground(cached, cacheKey: cacheKey,
forceLogo: true)
return cached
}
// 快速路径已有好结果时作 seed：只补 detail，不再重复
// search/images；后台补全失败也不遮蔽这份好结果。
var seed = posterCache[cacheKey]
var seedImagesApplied = imagesApplied(cacheKey: cacheKey, seed: seed)
if seed == nil, let disk = diskOrLegacyEntry(prepared) {
if disk.isPosterOnly == true {
seed = disk
posterCache[cacheKey] = disk
if disk.textlessPosterPaths != nil {
posterImagesApplied.insert(cacheKey)
}
seedImagesApplied = imagesApplied(cacheKey: cacheKey, seed: seed)
} else {
memoryCache[cacheKey] = disk
// 进详情是明确观看意图：logo 为 nil 时本会话强刷一次，
// 不被 7 天负缓存挡住（TMDB 后补 logo 能自动出来）。
revalidateInBackground(disk, cacheKey: cacheKey,
forceLogo: true)
return disk
}
}
if seed == nil, isNegativeFresh(cacheKey) { return nil }
if let task = inFlight[cacheKey] {
let result = await task.value
return result ?? posterCache[cacheKey]
}
let task = Task<TmdbMatch?, Never> { [weak self] in
guard let self else { return nil }
return await self.fetchMatch(query: query, altQuery: prepared.altQuery,
year: yearInt, tvOnly: prepared.tvOnly, cacheKey: cacheKey,
priority: priority, seed: seed,
seedImagesApplied: seedImagesApplied)
}
inFlight[cacheKey] = task
let result = await task.value
inFlight[cacheKey] = nil
return result ?? posterCache[cacheKey]
}

/// 快速路径选图是否可视为已完成：images 成功但 logo
/// 为 nil 时，只有刚查过（1 小时内，含本轮快速路径
/// 刚落的负缓存时间戳）才算完成，避免补全立刻重复
/// 拉 /images；超过 1 小时/旧缓存无时间戳不算完成，
/// 后台补全重拉 images 补 logo，不被 7 天负缓存钉死
/// （TMDB 后补 logo 时下次进首页/详情自动刷出）。
private func imagesApplied(cacheKey: String, seed: TmdbMatch?) -> Bool {
guard let seed, posterImagesApplied.contains(cacheKey) else { return false }
if seed.logoPath != nil { return true }
guard let checkedAt = seed.logoCheckedAt else { return false }
return Date().timeIntervalSince(checkedAt) < 3600
}

/// 海报快速匹配（Hero/卡片）：只走 search+images 两请求，
/// 不等 detail(append credits/videos 大包)。Android Hero 同样
/// 只 resolveTextlessPoster(search+images)，详情元数据另拉；
/// iOS 旧版 Hero 等全量 match 三请求齐了才出图，是大海报
/// 慢的主因。完整匹配后台补齐供详情页用。
func matchPoster(name: String, year: String, altName: String = "",
priority: TmdbPriority = .card) async -> TmdbMatch? {
guard TmdbSettings.isActive,
let prepared = Self.prepareQuery(name: name, year: year, altName: altName)
else { return nil }
let query = prepared.query
let yearInt = prepared.year
let cacheKey = prepared.cacheKey
if let cached = memoryCache[cacheKey], let cached {
// Hero 当前/邻页 logo 为 nil 时本会话强刷一次，
// 不等 7 天负缓存过期；卡片不强刷防请求风暴。
revalidateInBackground(cached, cacheKey: cacheKey,
forceLogo: priority >= .neighbor)
return cached
}
// 已有快速好结果先返回，后台补全失败/负缓存都不遮蔽它。
if let cached = posterCache[cacheKey] {
startFullMatchInBackground(prepared: prepared, cacheKey: cacheKey)
return cached
}
if let disk = diskOrLegacyEntry(prepared) {
if disk.isPosterOnly == true {
// 冷启动同步命中快速结果出图，后台只补 detail。
posterCache[cacheKey] = disk
if disk.textlessPosterPaths != nil {
posterImagesApplied.insert(cacheKey)
}
startFullMatchInBackground(prepared: prepared, cacheKey: cacheKey)
return disk
}
memoryCache[cacheKey] = disk
revalidateInBackground(disk, cacheKey: cacheKey,
forceLogo: priority >= .neighbor)
return disk
}
if isNegativeFresh(cacheKey) { return nil }
if let task = posterInFlight[cacheKey] { return await task.value }
let task = Task<TmdbMatch?, Never> { [weak self] in
guard let self else { return nil }
return await self.fetchPosterMatch(prepared: prepared,
cacheKey: cacheKey, priority: priority)
}
posterInFlight[cacheKey] = task
let result = await task.value
posterInFlight[cacheKey] = nil
if result != nil { startFullMatchInBackground(prepared: prepared, cacheKey: cacheKey) }
return result
}

private func fetchPosterMatch(prepared: PreparedQuery, cacheKey: String,
priority: TmdbPriority) async -> TmdbMatch? {
guard let found = await searchHit(prepared: prepared,
priority: priority) else {
// 请求失败不负缓存，下次可重试。
return nil
}
guard let hit = found else {
negativeCache[cacheKey] = Date()
return nil
}
// 借鉴 261124：search 结果的 backdrop/poster 立刻预热下载，
// 与 /images 请求并行；images 选图若选中同一张直接命中
// 图片缓存，不等选图回来才开始下大图。Hero 保持 w1280。
prewarmSearchImages(hit, priority: priority)
var match = hit
match.isPosterOnly = true
if let images = await fetchImages(mediaType: hit.mediaType, id: hit.id,
priority: priority) {
match = Self.applyImageSelection(match, images)
match.isPosterOnly = true
// images 成功但选不出 logo：记负缓存时间戳（7 天
// TTL），后台补全据此决定是否重拉，不再永久 nil。
if match.logoPath == nil { match.logoCheckedAt = Date() }
posterImagesApplied.insert(cacheKey)
}
posterCache[cacheKey] = match
negativeCache[cacheKey] = nil
// 快速结果落盘：下次冷启动同步命中出图（不覆盖已有全量）。
storeDisk(cacheKey, match)
return match
}

/// search 图预热：Hero/邻页预热 w1280 大图（backdrop+poster，
/// 封面样式二选一时另一张作预览垫底），卡片只预热 w500
/// 海报，避免几十张卡各下两张大图抢连接。
private func prewarmSearchImages(_ hit: TmdbMatch, priority: TmdbPriority) {
var urls: [URL] = []
let maxPixelSize: CGFloat
if priority >= .neighbor {
if let backdrop = TmdbSettings.imageURL(path: hit.backdropPath, size: "w1280") {
urls.append(backdrop)
}
if let poster = TmdbSettings.imageURL(path: hit.posterPaths.first, size: "w1280") {
urls.append(poster)
}
maxPixelSize = 1600
} else {
if let poster = TmdbSettings.imageURL(path: hit.posterPaths.first, size: "w500") {
urls.append(poster)
}
maxPixelSize = 540
}
guard !urls.isEmpty else { return }
let prefetchPriority = priority.rawValue
Task { await ImageLoader.shared.prefetch(urls: urls, maxPixelSize: maxPixelSize,
priority: prefetchPriority)
}
}

/// 后台补齐完整匹配（详情元数据/演职员）：复用快速路径的
/// search 结果与 images 选图，只补 detail 一请求。
private func startFullMatchInBackground(prepared: PreparedQuery,
cacheKey: String) {
guard memoryCache[cacheKey] == nil, inFlight[cacheKey] == nil else { return }
if let failedAt = fullMatchFailedAt[cacheKey],
Date().timeIntervalSince(failedAt) < 5 * 60 { return }
let seed = posterCache[cacheKey]
let seedImagesApplied = imagesApplied(cacheKey: cacheKey, seed: seed)
let task = Task<TmdbMatch?, Never> { [weak self] in
guard let self else { return nil }
return await self.fetchMatch(query: prepared.query,
altQuery: prepared.altQuery, year: prepared.year,
tvOnly: prepared.tvOnly, cacheKey: cacheKey,
priority: .background, seed: seed,
seedImagesApplied: seedImagesApplied)
}
inFlight[cacheKey] = task
Task { [weak self] in
_ = await task.value
await self?.clearInFlight(cacheKey)
}
}

private func clearInFlight(_ cacheKey: String) { inFlight[cacheKey] = nil }

/// 图片缓存独立清理（Rex 同名项）：清内存图、自有图片文件缓存（旧 URLCache 一并）与
/// TMDB 匹配/选图落盘缓存，下次按当前选图设置重新选图。
@MainActor
static func clearImageCache() {
ImageCache.shared.clear()
ImageLoader.shared.clearCache()
// SVG logo/徽章渲染图同属图片缓存，手动清一并清，
// 否则清完缓存旧渲染图仍顶替（本地徽章会重渲染）。
BadgeSVGRenderer.shared.clearRenderedCache()
// 先清 actor 内内存持有与待落盘，再删落盘键，避免合并
// 落盘的延后任务把刚清掉的整表写回。
Task {
await shared.clearMemoryCaches()
UserDefaults.standard.removeObject(forKey: diskKey)
}
}

private func clearMemoryCaches() {
memoryCache.removeAll()
posterCache.removeAll()
posterImagesApplied.removeAll()
negativeCache.removeAll()
fullMatchFailedAt.removeAll()
diskCacheMemory = [:]
TmdbDiskSnapshot.shared.invalidate()
diskPersistGeneration += 1
logoRevalidated.removeAll()
imageRevalidated.removeAll()
episodesCache.removeAll()
personCache.removeAll()
similarCache.removeAll()
}

/// 测试接口（对齐 Android 测试按钮）：configuration 请求 2xx 为通过。
func testApi() async -> Bool {
guard let url = URL(string: TmdbSettings.apiBase + "/3/configuration") else { return false}
return await request(url, priority: .hero) != nil
}

/// 测试图片：固定测试海报 w92 且 content-type 为图片。
func testImage() async -> Bool {
guard let url = TmdbSettings.imageURL(path: "/1E5baAaEse26fej7uHcjOgEE2t2.jpg", size: "w92") else {
return false
}
var req = URLRequest(url: url)
req.timeoutInterval = 12
guard let (_, response) = try? await session.data(for: req),
let http = response as? HTTPURLResponse,
(200...299).contains(http.statusCode) else { return false}
return (http.value(forHTTPHeaderField: "Content-Type") ?? "").hasPrefix("image/")
}


// MARK: 元数据增项（季单集/人物/相似/预告，真接通无占位）

/// 某季全部单集（剧照/日期/时长/集名/简介），失败返回空（调用方回退集名卡）。
func seasonEpisodes(match: TmdbMatch, season: Int) async -> [TmdbEpisodeInfo] {
guard TmdbSettings.isActive, match.mediaType == "tv" else { return [] }
let key = "\(match.id)|\(season)"
if let cached = episodesCache[key] { return cached }
var components = URLComponents(
string: TmdbSettings.apiBase + "/3/tv/\(match.id)/season/\(season)")
components?.queryItems = [URLQueryItem(name: "language", value: "zh-CN")]
guard let url = components?.url, let data = await request(url),
let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
let episodes = json["episodes"] as? [[String: Any]] else { return [] }
let parsed: [TmdbEpisodeInfo] = episodes.compactMap { item in
guard let number = item["episode_number"] as? Int else { return nil }
return TmdbEpisodeInfo(
seasonNumber: season,
episodeNumber: number,
name: item["name"] as? String ?? "",
overview: item["overview"] as? String ?? "",
airDate: item["air_date"] as? String ?? "",
runtimeMinutes: item["runtime"] as? Int,
stillPath: item["still_path"] as? String
)
}.sorted { $0.episodeNumber < $1.episodeNumber }
episodesCache[key] = parsed
return parsed
}

/// 人物简介（演职员弹窗）：中文传记为空时回退英文。
func person(id: Int) async -> TmdbPersonInfo? {
guard TmdbSettings.isActive, id > 0 else { return nil }
if let cached = personCache[id] { return cached }
var result = await fetchPerson(id: id, language: "zh-CN")
if result?.biography.isEmpty != false {
if let english = await fetchPerson(id: id, language: "en-US") {
if var merged = result {
merged.biography = english.biography
result = merged
} else {
result = english
}
}
}
personCache[id] = result
return result
}

/// 站源演职员无 personId 时按姓名搜人物再取简介。
func personByName(_ name: String) async -> TmdbPersonInfo? {
guard TmdbSettings.isActive else { return nil }
var components = URLComponents(string: TmdbSettings.apiBase + "/3/search/person")
components?.queryItems = [
URLQueryItem(name: "query", value: name),
URLQueryItem(name: "language", value: "zh-CN"),
]
let data: Data?
if let url = components?.url { data = await request(url) } else { data = nil }
guard let data,
let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
let results = json["results"] as? [[String: Any]],
let id = results.first?["id"] as? Int else { return nil }
return await person(id: id)
}

private func fetchPerson(id: Int, language: String) async -> TmdbPersonInfo? {
var components = URLComponents(string: TmdbSettings.apiBase + "/3/person/\(id)")
components?.queryItems = [URLQueryItem(name: "language", value: language)]
guard let url = components?.url, let data = await request(url),
let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
else { return nil }
return TmdbPersonInfo(
id: id,
name: json["name"] as? String ?? "",
biography: json["biography"] as? String ?? "",
birthday: json["birthday"] as? String ?? "",
placeOfBirth: json["place_of_birth"] as? String ?? "",
profilePath: json["profile_path"] as? String,
knownForDepartment: json["known_for_department"] as? String ?? ""
)
}

/// 相似作品（recommendations 优先，空则 similar）。
func similar(match: TmdbMatch) async -> [TmdbSimilarItem] {
guard TmdbSettings.isActive else { return [] }
let key = match.mediaType + "|\(match.id)"
if let cached = similarCache[key] { return cached }
for endpoint in ["recommendations", "similar"] {
var components = URLComponents(
string: TmdbSettings.apiBase + "/3/\(match.mediaType)/\(match.id)/\(endpoint)")
components?.queryItems = [URLQueryItem(name: "language", value: "zh-CN")]
guard let url = components?.url, let data = await request(url),
let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
let results = json["results"] as? [[String: Any]] else { continue }
let items: [TmdbSimilarItem] = results.compactMap { item in
guard let id = item["id"] as? Int,
let poster = item["poster_path"] as? String, !poster.isEmpty
else { return nil }
let title = (item["title"] as? String) ?? (item["name"] as? String) ?? ""
guard !title.isEmpty else { return nil }
let date = (item["release_date"] as? String)
?? (item["first_air_date"] as? String) ?? ""
return TmdbSimilarItem(
id: id, title: title, posterPath: poster,
year: String(date.prefix(4)),
rating: (item["vote_average"] as? NSNumber)?.doubleValue ?? 0
)
}
if !items.isEmpty {
let trimmed = Array(items.prefix(18))
similarCache[key] = trimmed
return trimmed
}
}
return []
}

/// 旧缓存匹配无 trailerKey 时单独补拉 videos。
func trailerKey(match: TmdbMatch) async -> String? {
if let key = match.trailerKey { return key }
guard TmdbSettings.isActive else { return nil }
for language in ["zh-CN", "en-US"] {
var components = URLComponents(
string: TmdbSettings.apiBase + "/3/\(match.mediaType)/\(match.id)/videos")
components?.queryItems = [URLQueryItem(name: "language", value: language)]
guard let url = components?.url, let data = await request(url),
let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
let results = json["results"] as? [[String: Any]] else { continue }
if let key = Self.pickTrailerKey(results) { return key }
}
return nil
}

// MARK: 请求

private func fetchMatch(query: String, altQuery: String, year: Int,
tvOnly: Bool, cacheKey: String,
priority: TmdbPriority, seed: TmdbMatch?,
seedImagesApplied: Bool) async -> TmdbMatch? {
let hit: TmdbMatch
if let seed {
// 复用快速路径 search 结果，不再重复 search。
hit = seed
} else {
let prepared = PreparedQuery(query: query, altQuery: altQuery,
year: year, tvOnly: tvOnly, cacheKey: cacheKey,
baseKey: Self.normalize(query) + "|" + String(year))
guard let found = await searchHit(prepared: prepared,
priority: priority) else {
return nil
}
guard let foundHit = found else {
negativeCache[cacheKey] = Date()
return nil
}
hit = foundHit
prewarmSearchImages(hit, priority: priority)
}
// detail 一次带 credits/videos；images 已由快速路径选好时
// 不再 append images、也不重拉 /images，只补元数据一请求。
// 快速路径 images 失败时才并行重试 /images（非重复请求）。
// append images 不带 include_image_language 过滤（与 TV
// 对齐）：zh/en/null 过滤会把其它语言 logo 挡在门外，
// 且已并行打无过滤 /images 端点，过滤只剩毒化作用。
var detailComponents = URLComponents(
string: TmdbSettings.apiBase + "/3/\(hit.mediaType)/\(hit.id)"
)
detailComponents?.queryItems = [
URLQueryItem(name: "language", value: "zh-CN"),
URLQueryItem(name: "append_to_response",
value: seedImagesApplied ? "credits,videos" : "images,credits,videos"),
]
var match = hit
var complete = false
async let detailDataTask: Data? = {
if let detailURL = detailComponents?.url {
return await self.request(detailURL, priority: priority)
}
return nil
}()
async let imagesTask = fetchImagesIfNeeded(
mediaType: hit.mediaType, id: hit.id,
priority: priority, skip: seedImagesApplied)
if let detailData = await detailDataTask {
match = Self.mergeDetail(hit, detailData)
complete = true
if seedImagesApplied {
// mergeDetail 会用 detail 的 backdrop_path 覆盖选图结果，
// 恢复快速路径已选好的无字海报/背景/Logo，不退化选图；
// 但快速路径 logo 为 nil 时不得覆盖 mergeDetail 新
// 选到的 logo（旧版无条件覆写，补到的 logo 被抹掉）。
if !hit.posterPaths.isEmpty { match.posterPaths = hit.posterPaths }
match.textlessPosterPaths = hit.textlessPosterPaths
match.backdropPath = hit.backdropPath ?? match.backdropPath
match.backdropPaths = hit.backdropPaths ?? match.backdropPaths
match.logoPath = hit.logoPath ?? match.logoPath
if match.logoPath != nil { match.logoCheckedAt = nil }
}
}
var imagesChecked = seedImagesApplied
if let images = await imagesTask {
match = Self.applyImageSelection(match, images)
posterImagesApplied.insert(cacheKey)
imagesChecked = true
} else if !seedImagesApplied, match.logoPath == nil {
complete = false
}
// 本轮真查过 images（快速路径已查/detail append/
// /images 任一成功）仍无 logo：记负缓存时间戳，
// 7 天后 revalidate 再补，不落盘为永久终局。
if match.logoPath != nil {
match.logoCheckedAt = nil
} else if imagesChecked || complete,
Self.logoNegativeExpired(match) {
match.logoCheckedAt = Date()
}
match.isPosterOnly = complete ? nil : match.isPosterOnly
if complete {
memoryCache[cacheKey] = match
posterCache[cacheKey] = match
negativeCache[cacheKey] = nil
fullMatchFailedAt[cacheKey] = nil
storeDisk(cacheKey, match)
} else if seed != nil {
fullMatchFailedAt[cacheKey] = Date()
}
// 失败不写 memory/负缓存：已有 posterCache 好结果继续
// 供 Hero/卡片出图，下次调用再重试补 detail。
return match
}

private var revalidating: Set<String> = []
private func revalidateInBackground(_ match: TmdbMatch, cacheKey: String,
forceLogo: Bool = false) {
let needsDetail = match.isPosterOnly == true
|| (match.releaseDate == nil && match.seasons == nil
&& match.networks == nil && match.originalLanguage == nil)
// logo 负缓存 TTL 内默认不补拉；Hero 当前/邻页与详情
// 强刷时本会话补拉一次（logoRevalidated 防重复）。
let needsLogo = match.logoPath == nil
&& (forceLogo || Self.logoNegativeExpired(match))
&& !logoRevalidated.contains(cacheKey)
// 旧缓存图片排序自愈：无无字海报组字段说明是无字优先口径之前落盘的，
// backdrop 可能带字排前，后台补拉 /images 重选回写。
let needsImages = match.textlessPosterPaths == nil
&& !imageRevalidated.contains(cacheKey)
guard needsDetail || needsLogo || needsImages,
!revalidating.contains(cacheKey) else { return }
revalidating.insert(cacheKey)
Task { [weak self] in
guard let self else { return }
_ = await self.revalidate(match, cacheKey: cacheKey,
forceLogo: forceLogo)
await self.finishRevalidate(cacheKey)
}
}
private func finishRevalidate(_ cacheKey: String) { revalidating.remove(cacheKey) }

/// 旧缓存自愈：无 Logo 补拉 Logo；无元数据增项（日期/季/平台等，
/// 增项批之前落盘的缓存）重拉详情合并回写，装新包不用清缓存。
private func revalidate(_ match: TmdbMatch, cacheKey: String,
forceLogo: Bool = false) async -> TmdbMatch {
var current = match
if current.isPosterOnly == true
|| (current.releaseDate == nil && current.seasons == nil
&& current.networks == nil && current.originalLanguage == nil) {
var components = URLComponents(
string: TmdbSettings.apiBase + "/3/\(current.mediaType)/\(current.id)")
components?.queryItems = [
URLQueryItem(name: "language", value: "zh-CN"),
URLQueryItem(name: "append_to_response", value: "images,credits,videos"),
]
let data: Data?
if let url = components?.url {
data = await request(url, priority: .background)
} else { data = nil }
if let data {
let selected = current
current = Self.mergeDetail(current, data)
if selected.textlessPosterPaths != nil {
if !selected.posterPaths.isEmpty {
current.posterPaths = selected.posterPaths
}
current.textlessPosterPaths = selected.textlessPosterPaths
current.backdropPath = selected.backdropPath ?? current.backdropPath
current.backdropPaths = selected.backdropPaths ?? current.backdropPaths
// 旧 nil logo 不得覆盖 mergeDetail 新选到的 logo
// （旧版无条件覆写，后台补到的 logo 被抹掉）。
current.logoPath = selected.logoPath ?? current.logoPath
}
if current.logoPath != nil {
current.logoCheckedAt = nil
} else {
// append images 已无过滤查过仍无 logo：刷新负缓存
// 时间戳，后面 revalidateLogo 本轮不再重复拉。
current.logoCheckedAt = Date()
}
current.isPosterOnly = nil
memoryCache[cacheKey] = current
posterCache[cacheKey] = current
storeDisk(cacheKey, current)
}
}
if current.textlessPosterPaths == nil,
!imageRevalidated.contains(cacheKey) {
let images = await fetchImages(mediaType: current.mediaType, id: current.id)
if let images {
imageRevalidated.insert(cacheKey)
let oldLogo = current.logoPath
current = Self.applyImageSelection(current, images)
if current.logoPath == nil { current.logoPath = oldLogo }
if current.logoPath != nil {
current.logoCheckedAt = nil
} else {
current.logoCheckedAt = Date()
}
memoryCache[cacheKey] = current
posterCache[cacheKey] = current
storeDisk(cacheKey, current)
}
}
return await revalidateLogo(current, cacheKey: cacheKey,
forceLogo: forceLogo)
}

private func revalidateLogo(_ match: TmdbMatch, cacheKey: String,
forceLogo: Bool = false) async -> TmdbMatch {
guard match.logoPath == nil,
forceLogo || Self.logoNegativeExpired(match),
!logoRevalidated.contains(cacheKey) else { return match }
let fetched = await fetchLogoPath(mediaType: match.mediaType, id: match.id)
switch fetched {
case .some(.some(let path)):
logoRevalidated.insert(cacheKey)
var updated = match
updated.logoPath = path
updated.logoCheckedAt = nil
memoryCache[cacheKey] = updated
posterCache[cacheKey] = updated
// storeDisk 检测到 logo 由 nil 变非 nil 后广播
// tmdbLogoUpdated，详情/Hero 已上屏状态回刷。
storeDisk(cacheKey, updated)
return updated
case .some(nil):
// 请求成功但确实无可用 Logo：记负缓存时间戳落盘，
// 7 天 TTL 内不再补拉，过期自动重试（不永久 nil）。
logoRevalidated.insert(cacheKey)
var updated = match
updated.logoCheckedAt = Date()
memoryCache[cacheKey] = updated
posterCache[cacheKey] = updated
storeDisk(cacheKey, updated)
return updated
case nil:
// 请求失败不标记，下次调用重试。
return match
}
}

/// 单独请求 /images 取 Logo，不带语言过滤（同 Android TmdbApi.logos）。
/// 外层 nil = 请求失败；内层 nil = 请求成功但无可用 Logo。
private func fetchLogoPath(mediaType: String, id: Int) async -> String?? {
guard let images = await fetchImages(mediaType: mediaType, id: id),
let logos = images["logos"] as? [[String: Any]] else { return nil}
return .some(Self.pickLogoPath(logos))
}

private func fetchImagesIfNeeded(mediaType: String, id: Int,
priority: TmdbPriority,
skip: Bool) async -> [String: Any]? {
if skip { return nil }
return await fetchImages(mediaType: mediaType, id: id, priority: priority)
}

/// 单独请求 /images 全语言候选（海报/背景/Logo 重选数据源）。
private func fetchImages(mediaType: String, id: Int,
priority: TmdbPriority = .background) async -> [String: Any]? {
guard let url = URL(string: TmdbSettings.apiBase + "/3/\(mediaType)/\(id)/images"),
let data = await request(url, priority: priority),
let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
else { return nil }
return json
}

/// 按固定默认重选：海报无字优先 + Logo 中文优先。
nonisolated static func applyImageSelection(_ base: TmdbMatch, _ images: [String: Any]) -> TmdbMatch {
var match = base
if let posters = images["posters"] as? [[String: Any]], !posters.isEmpty {
let paths = sortPosters(posters).compactMap { $0["file_path"] as? String }
if !paths.isEmpty { match.posterPaths = Array(paths.prefix(10)) }
match.textlessPosterPaths = Array(
textlessPaths(posters).prefix(10))
}
if let logos = images["logos"] as? [[String: Any]],
let picked = pickLogoPath(logos) {
// 选不出（logos 空/全无 file_path）时保留已有 logo，
// 旧版无条件覆写为 nil，已有 logo 被抹掉。
match.logoPath = picked
match.logoCheckedAt = nil
}
if let backdrops = images["backdrops"] as? [[String: Any]], !backdrops.isEmpty {
let paths = sortBackdrops(backdrops)
.compactMap { $0["file_path"] as? String }
if !paths.isEmpty {
match.backdropPaths = Array(paths.prefix(12))
match.backdropPath = paths.first
}
}
return match
}

/// 海报组排序：固定默认无字（iso 为空）海报排前；
/// 同档 vote 降序、宽度降序（高清优先）。
nonisolated static func sortPosters(_ posters: [[String: Any]]) -> [[String: Any]] {
func rank(_ item: [String: Any]) -> Int {
(item["iso_639_1"] as? String) == nil ? 0 : 1
}
return posters.sorted { a, b in
let ra = rank(a), rb = rank(b)
if ra != rb { return ra < rb }
let va = (a["vote_average"] as? NSNumber)?.doubleValue ?? 0
let vb = (b["vote_average"] as? NSNumber)?.doubleValue ?? 0
if va != vb { return va > vb }
return ((a["width"] as? NSNumber)?.intValue ?? 0)
> ((b["width"] as? NSNumber)?.intValue ?? 0)
}
}

/// 无字图组路径：iso_639_1 为空，同档 vote 降序、宽度降序。
nonisolated static func textlessPaths(_ items: [[String: Any]]) -> [String] {
items
.filter { ($0["iso_639_1"] as? String) == nil }
.sorted { a, b in
let va = (a["vote_average"] as? NSNumber)?.doubleValue ?? 0
let vb = (b["vote_average"] as? NSNumber)?.doubleValue ?? 0
if va != vb { return va > vb }
return ((a["width"] as? NSNumber)?.intValue ?? 0)
> ((b["width"] as? NSNumber)?.intValue ?? 0)
}
.compactMap { $0["file_path"] as? String }
}

/// 背景图/剧照排序：优先无字开关开（默认）时无字（iso 为空）排前，
/// 带字排后（对齐安卓横版剧照无字优先，投票最高常带片名文字）；
/// 开关关则纯 vote。同档 vote 降序、宽度降序。
nonisolated static func sortBackdrops(_ backdrops: [[String: Any]]) -> [[String: Any]] {
let preferTextless = TmdbSettings.preferTextlessPoster
return backdrops.sorted { a, b in
if preferTextless {
let ta = (a["iso_639_1"] as? String) == nil ? 0 : 1
let tb = (b["iso_639_1"] as? String) == nil ? 0 : 1
if ta != tb { return ta < tb }
}
let va = (a["vote_average"] as? NSNumber)?.doubleValue ?? 0
let vb = (b["vote_average"] as? NSNumber)?.doubleValue ?? 0
if va != vb { return va > vb }
return ((a["width"] as? NSNumber)?.intValue ?? 0)
> ((b["width"] as? NSNumber)?.intValue ?? 0)
}
}

private func request(_ url: URL,
priority: TmdbPriority = .card) async -> Data? {
// 限流按单请求计（同 Android semaphore.withPermit），
// 排队按优先级：Hero 当前页 > 邻页 > 卡片 > 后台补全。
await acquire(priority)
defer { release() }
var req = URLRequest(url: url)
req.timeoutInterval = 6
let key = TmdbSettings.effectiveApiKey
if key.hasPrefix("eyJ") {
req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
} else if var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
var items = components.queryItems ?? []
items.append(URLQueryItem(name: "api_key", value: key))
components.queryItems = items
if let withKey = components.url { req.url = withKey}
}
guard let (data, response) = try? await session.data(for: req),
let http = response as? HTTPURLResponse,
(200...299).contains(http.statusCode) else { return nil }
return data
}

private func acquire(_ priority: TmdbPriority) async {
if running < 4, waiters.isEmpty {
running += 1
return
}
waiterSeq += 1
let seq = waiterSeq
await withCheckedContinuation { continuation in
waiters.append(Waiter(priority: priority, seq: seq,
continuation: continuation))
}
// 名额由 release 直接转交，running 不变。
}

private func release() {
// 唤醒优先级最高、同级最早排队的等待者，名额直接转交；
// 无等待者才真正释放名额。
guard !waiters.isEmpty else {
running -= 1
return
}
var best = 0
for index in waiters.indices.dropFirst() {
let candidate = waiters[index]
let current = waiters[best]
if candidate.priority > current.priority
|| (candidate.priority == current.priority
&& candidate.seq < current.seq) {
best = index
}
}
waiters.remove(at: best).continuation.resume()
}

private func isNegativeFresh(_ cacheKey: String) -> Bool {
guard let at = negativeCache[cacheKey] else { return false }
if Date().timeIntervalSince(at) < Self.negativeTTL { return true }
negativeCache[cacheKey] = nil
return false
}

/// 搜索匹配全链（对齐 Android）：主名 search → pickBest
/// （标题/原名与主名或 vod_en 别名归一化相等）→ 失败查
/// 前 2 候选 alternative_titles 别名 → 别名名再 search
/// 一轮 → 画质标签变体名兜底 search。季号条目 tvOnly
/// 只认 tv。外层 nil = 请求失败（不负缓存）；内层 nil =
/// 确认无匹配（负缓存 30 分钟）。
private func searchHit(prepared: PreparedQuery,
priority: TmdbPriority) async -> TmdbMatch?? {
let names = [prepared.query, prepared.altQuery]
.filter { !$0.isEmpty }
var queries = [prepared.query]
if !prepared.altQuery.isEmpty,
Self.normalize(prepared.altQuery) != Self.normalize(prepared.query) {
queries.append(prepared.altQuery)
}
var anyFailure = false
var triedAlternativeIDs: Set<String> = []
for query in queries {
guard let data = await searchMulti(query: query,
priority: priority) else {
anyFailure = true
continue
}
if let hit = Self.pickBest(data, names: names,
year: prepared.year, tvOnly: prepared.tvOnly) {
return .some(hit)
}
// pickBest 失败：前 5 候选查 alternative_titles，
// 别名与主名/ vod_en 任一归一化相等即认。旧版只查前 2
// （Android 口径）：vod_en=Proxies 时同名片排第 3、
// 真身 alternative_titles 含 Proxies 却查不到，整片无匹配。
// 只在 pickBest 失败时多发至多 3 请求，仍受 4 路限流。
for candidate in Self.topCandidates(data, tvOnly: prepared.tvOnly,
limit: 5) {
let candidateKey = candidate.mediaType + "|\(candidate.id)"
guard triedAlternativeIDs.insert(candidateKey).inserted
else { continue }
var components = URLComponents(
string: TmdbSettings.apiBase
+ "/3/\(candidate.mediaType)/\(candidate.id)/alternative_titles")
components?.queryItems = []
guard let url = components?.url,
let altData = await request(url, priority: priority) else {
anyFailure = true
continue
}
if Self.alternativeTitlesMatch(altData, names: names) {
return .some(candidate)
}
}
}
// 画质标签变体兜底：清洗后仍残留画质词（多在片名中段）
// 时剥掉再 search 一轮，只认 pickBest 不再查别名。
if let variant = Self.qualityTagVariant(prepared.query),
!queries.contains(variant) {
if let data = await searchMulti(query: variant, priority: priority) {
if let hit = Self.pickBest(data, names: names + [variant],
year: prepared.year, tvOnly: prepared.tvOnly) {
return .some(hit)
}
} else {
anyFailure = true
}
}
return anyFailure ? nil : .some(nil)
}

private func searchMulti(query: String,
priority: TmdbPriority) async -> Data? {
var components = URLComponents(string: TmdbSettings.apiBase + "/3/search/multi")
components?.queryItems = [
URLQueryItem(name: "query", value: query),
URLQueryItem(name: "language", value: "zh-CN"),
URLQueryItem(name: "include_adult", value: "false"),
]
guard let url = components?.url else { return nil }
return await request(url, priority: priority)
}

// MARK: 解析与匹配（口径同 Android TmdbApi.pickBest）

struct SearchHit {
var match: TmdbMatch
var normalizedTitle: String
var normalizedOriginal: String
var year: Int
var language: String
}

/// search/multi 结果解析：只收 movie/tv 且有海报者；
/// tvOnly 时只收 tv（季号条目防同名电影抢匹配）。
nonisolated static func parseSearchHits(_ data: Data,
tvOnly: Bool) -> [SearchHit] {
guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
let results = json["results"] as? [[String: Any]] else { return [] }
var hits: [SearchHit] = []
for item in results {
let mediaType = item["media_type"] as? String ?? ""
guard mediaType == "movie" || mediaType == "tv",
!tvOnly || mediaType == "tv",
let id = item["id"] as? Int else { continue }
let title = (item["title"] as? String) ?? (item["name"] as? String) ?? ""
let original = (item["original_title"] as? String) ?? (item["original_name"] as? String) ?? ""
let poster = item["poster_path"] as? String
guard let poster, !poster.isEmpty else { continue }
let date = (item["release_date"] as? String) ?? (item["first_air_date"] as? String) ?? ""
hits.append(SearchHit(
match: TmdbMatch(
id: id,
mediaType: mediaType,
title: title,
rating: (item["vote_average"] as? NSNumber)?.doubleValue ?? 0,
posterPaths: [poster],
backdropPath: item["backdrop_path"] as? String,
logoPath: nil,
cast: [],
overview: item["overview"] as? String ?? "",
releaseDate: date.isEmpty ? nil : date,
originalLanguage: (item["original_language"] as? String).flatMap { $0.isEmpty ? nil : $0 }
),
normalizedTitle: normalize(title),
normalizedOriginal: normalize(original),
year: Int(date.prefix(4)) ?? 0,
language: item["original_language"] as? String ?? ""
))
}
return hits
}

/// 标题/原名与任一候选名（主名/vod_en）归一化完全相等
/// 者内按年份距离决胜（无年份取最早，zh 原语优先）。
nonisolated static func pickBest(_ data: Data, names: [String],
year: Int, tvOnly: Bool) -> TmdbMatch? {
let targets = Set(names.map { normalize($0) }.filter { !$0.isEmpty })
guard !targets.isEmpty else { return nil }
let hits = parseSearchHits(data, tvOnly: tvOnly).filter {
targets.contains($0.normalizedTitle)
|| targets.contains($0.normalizedOriginal)
}
guard !hits.isEmpty else { return nil }
let sorted = hits.sorted { a, b in
let da = year > 0 ? abs(a.year - year) : 0
let db = year > 0 ? abs(b.year - year) : 0
if da != db { return da < db}
if year == 0 {
let ya = a.year > 0 ? a.year : Int.max
let yb = b.year > 0 ? b.year : Int.max
if ya != yb { return ya < yb}
}
let za = a.language == "zh" ? 0 : 1
let zb = b.language == "zh" ? 0 : 1
if za != zb { return za < zb}
return a.match.id < b.match.id
}
return sorted.first?.match
}

/// alternative_titles 兜底候选：search 返回序前 N 个
/// （去重），供逐个查别名表。
nonisolated static func topCandidates(_ data: Data, tvOnly: Bool,
limit: Int) -> [TmdbMatch] {
var seen: Set<String> = []
var candidates: [TmdbMatch] = []
for hit in parseSearchHits(data, tvOnly: tvOnly) {
let key = hit.match.mediaType + "|\(hit.match.id)"
guard seen.insert(key).inserted else { continue }
candidates.append(hit.match)
if candidates.count >= limit { break }
}
return candidates
}

/// alternative_titles 响应里任一别名与候选名归一化
/// 相等即命中。movie 形态 titles[].title，tv 形态
/// results[].name，两形态都认。
nonisolated static func alternativeTitlesMatch(_ data: Data,
names: [String]) -> Bool {
guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
else { return false }
let targets = Set(names.map { normalize($0) }.filter { !$0.isEmpty })
guard !targets.isEmpty else { return false }
let items = (json["titles"] as? [[String: Any]])
?? (json["results"] as? [[String: Any]]) ?? []
for item in items {
let title = (item["title"] as? String) ?? (item["name"] as? String) ?? ""
if targets.contains(normalize(title)) { return true }
}
return false
}

/// 画质标签变体名：清洗后仍残留的画质/版本词（多在
/// 片名中段，尾部剥离够不到）整词剥掉作兜底查询名；
/// 剥完为空或与原名相同返回 nil（不发无谓请求）。
nonisolated static func qualityTagVariant(_ query: String) -> String? {
var variant = query.replacingOccurrences(
of: #"(?:臻彩|真彩|原彩|帧享|巨幕|杜比视界|杜比全景声|全景声|HDR|2160P|1080P|720P|4K|8K|蓝光|超清|高清|修复版|未删减|导演剪辑版)"#,
with: "", options: [.regularExpression, .caseInsensitive])
variant = variant.replacingOccurrences(
of: #"\s+"#, with: " ", options: .regularExpression)
.trimmingCharacters(in: .whitespaces)
return variant.isEmpty || variant == query ? nil : variant
}

private static func mergeDetail(_ base: TmdbMatch, _ data: Data) -> TmdbMatch {
guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
return base
}
var match = base
if let rating = (json["vote_average"] as? NSNumber)?.doubleValue, rating > 0 {
match.rating = rating
}
if let overview = json["overview"] as? String, !overview.isEmpty {
match.overview = overview
}
if let backdrop = json["backdrop_path"] as? String, !backdrop.isEmpty {
match.backdropPath = backdrop
}
if let images = json["images"] as? [String: Any] {
if let posters = images["posters"] as? [[String: Any]] {
let paths = sortPosters(posters).compactMap { $0["file_path"] as? String}
if !paths.isEmpty { match.posterPaths = Array(paths.prefix(10))}
match.textlessPosterPaths = Array(textlessPaths(posters).prefix(10))
}
if let logos = images["logos"] as? [[String: Any]],
let picked = pickLogoPath(logos) {
match.logoPath = picked
match.logoCheckedAt = nil
}
}
if let credits = json["credits"] as? [String: Any],
let cast = credits["cast"] as? [[String: Any]] {
match.cast = cast.prefix(20).compactMap { item in
guard let name = item["name"] as? String, !name.isEmpty else { return nil}
return TmdbMatch.TmdbCastMember(
name: name,
character: item["character"] as? String ?? "",
profilePath: item["profile_path"] as? String,
personId: item["id"] as? Int
)
}
}
// 元数据增项：日期/地区/集数/季/平台/分类/时长/预告/剧照。
match.originalLanguage = json["original_language"] as? String
match.releaseDate = (json["release_date"] as? String)
?? (json["first_air_date"] as? String)
match.region = Self.regionText(json)
match.episodeCountTotal = json["number_of_episodes"] as? Int
if let seasons = json["seasons"] as? [[String: Any]] {
match.seasons = seasons.compactMap { item in
guard let number = item["season_number"] as? Int else { return nil }
return TmdbMatch.TmdbSeasonInfo(
seasonNumber: number,
episodeCount: item["episode_count"] as? Int ?? 0,
name: item["name"] as? String ?? ""
)
}
}
if let networks = json["networks"] as? [[String: Any]] {
match.networks = networks.compactMap { item in
guard let name = item["name"] as? String, !name.isEmpty else { return nil }
return TmdbMatch.TmdbNetworkInfo(name: name, logoPath: item["logo_path"] as? String)
}
}
if let genres = json["genres"] as? [[String: Any]] {
match.genres = genres.compactMap { $0["name"] as? String }
}
if let runtime = json["runtime"] as? Int, runtime > 0 {
match.runtimeMinutes = runtime
} else if let runs = json["episode_run_time"] as? [Int], let first = runs.first, first > 0 {
match.runtimeMinutes = first
}
if let videos = json["videos"] as? [String: Any],
let results = videos["results"] as? [[String: Any]] {
match.trailerKey = Self.pickTrailerKey(results)
}
if let images = json["images"] as? [String: Any],
let backdrops = images["backdrops"] as? [[String: Any]] {
let paths = sortBackdrops(backdrops)
.compactMap { $0["file_path"] as? String }
if !paths.isEmpty {
match.backdropPaths = Array(paths.prefix(12))
// 覆盖搜索/详情 backdrop_path（常带字）：头图横档取无字优先首张。
match.backdropPath = paths.first
}
}
return match
}

/// 地区文案：origin_country 代码优先映射中文名，无则 production_countries。
private static func regionText(_ json: [String: Any]) -> String? {
let names: [String: String] = [
"CN": "中国大陆", "HK": "中国香港", "TW": "中国台湾",
"US": "美国", "GB": "英国", "JP": "日本", "KR": "韩国",
"FR": "法国", "DE": "德国", "IN": "印度", "TH": "泰国",
"ES": "西班牙", "IT": "意大利", "CA": "加拿大", "AU": "澳大利亚",
]
if let codes = json["origin_country"] as? [String], let first = codes.first {
return names[first] ?? first
}
if let countries = json["production_countries"] as? [[String: Any]],
let first = countries.first {
if let code = first["iso_3166_1"] as? String, let mapped = names[code] {
return mapped
}
return first["name"] as? String
}
return nil
}

/// 预告片选片：YouTube Trailer 优先，Teaser 次之，官方优先。
private static func pickTrailerKey(_ results: [[String: Any]]) -> String? {
let youtube = results.filter {
($0["site"] as? String) == "YouTube"
&& !(($0["key"] as? String) ?? "").isEmpty
}
func rank(_ item: [String: Any]) -> Int {
let type = item["type"] as? String ?? ""
let base = type == "Trailer" ? 0 : (type == "Teaser" ? 1 : 2)
return base * 2 + ((item["official"] as? Bool) == true ? 0 : 1)
}
return youtube.sorted { rank($0) < rank($1) }.first?["key"] as? String
}

/// Logo 选图（同 Android TmdbApi.parseLogoPaths）：zh 优先，无语言与 en
/// 次之，其它语言兜底，同档 vote_average 降序。SVG logo 不再
/// 过滤丢弃：图片加载层统一接 BadgeSVGRenderer 渲染，
/// 详情/Hero/播放器所有 logo 渲染点自动可显。
nonisolated static func pickLogoPath(_ logos: [[String: Any]]) -> String? {
func rank(_ iso: String?) -> Int {
let lower = iso?.lowercased()
guard let lower else { return 1 }
if lower.hasPrefix("zh") { return 0 }
if lower.hasPrefix("en") { return 1 }
return 2
}
return logos
.filter { !(($0["file_path"] as? String) ?? "").isEmpty }
.sorted { a, b in
let ra = rank(a["iso_639_1"] as? String)
let rb = rank(b["iso_639_1"] as? String)
if ra != rb { return ra < rb}
return ((a["vote_average"] as? NSNumber)?.doubleValue ?? 0)
> ((b["vote_average"] as? NSNumber)?.doubleValue ?? 0)
}
.first?["file_path"] as? String
}

// MARK: 片名清洗/归一化（简化版 Android cleanTitle/normalizeForMatch）

/// 全角转半角（对齐 Android cleanTitle）：全角 ASCII
/// （！-～）与全角空格转半角，片名带全角字母/数字/
/// 括号时查询与归一化口径一致。
nonisolated static func halfWidth(_ raw: String) -> String {
var result = ""
result.reserveCapacity(raw.count)
for scalar in raw.unicodeScalars {
switch scalar.value {
case 0x3000:
result.append(" ")
case 0xFF01...0xFF5E:
if let converted = Unicode.Scalar(scalar.value - 0xFEE0) {
result.unicodeScalars.append(converted)
}
default:
result.unicodeScalars.append(scalar)
}
}
return result
}

nonisolated static func cleanTitle(_ raw: String) -> String {
var text = halfWidth(raw).trimmingCharacters(in: .whitespacesAndNewlines)
if let slash = text.firstIndex(of: "/") {
text = String(text[..<slash]).trimmingCharacters(in: .whitespaces)
}
// 仅供 TMDB 查询/匹配清洗，显示名不走这里（片名后（臻彩）等保留展示）。
// 词表对齐 YMBox Android TmdbApi.cleanTitle。
text = text.replacingOccurrences(
of: #"[\u200B-\u200F\u2060\uFEFF\u00AD]"#,
with: "", options:.regularExpression
)
// 去方括号组与季号。
text = text.replacingOccurrences(
of: #"[\[【][^\]】]*[\]】]"#,
with: "", options:.regularExpression
)
// 去括号画质/版本标签组：单标签（臻彩）（真彩）（2026）（国语版）
// 及复合标签（臻彩4K）（4K·杜比视界）（臻彩版）（臻彩视听）。
let label = #"(?:\d{4}|深度解读|剧情解析|影视解说|电影解说|解说版|解说|国语版|粤语版|台版|港版|日版|美版|韩版|泰版|未删减|无删减|删减版|修复版|导演剪辑版|加长版|杜比视界|杜比全景声|杜比|全景声|真彩|臻彩|原彩|帧享|巨幕|高帧|高码|无水印|国语|粤语|英语|中字|双语|原声|高清|超清|蓝光|原画|全集|完结|抢先版|HDR|2160P|1080I|1080P|720P|4K|8K|HD|BD|TS|TC|DVD|WEB-?DL|BluRay|REMUX|H\.?265|H264|X265|X264|HEVC|60帧|120帧|60FPS|120FPS)"#
text = text.replacingOccurrences(
of: #"[（(]\s*"# + label + #"(?:[\s·/、,，-]*(?:"# + label + #"|版|视听))*\s*[)）]"#,
with: "", options: [.regularExpression,.caseInsensitive]
)
text = text.replacingOccurrences(
of: #"第[一二三四五六七八九十百零两0-9]+[季部]"#,
with: "", options:.regularExpression
)
// 英文季号同样剥离（tvOnly 约束已在 prepareQuery
// 按原始名判定，剥离不影响约束）。
text = text.replacingOccurrences(
of: #"\bSeason\s*\d+\b|\bS\d{1,2}E\d{1,3}\b"#,
with: "", options: [.regularExpression, .caseInsensitive]
).trimmingCharacters(in: .whitespaces)
// 尾部裸标签（无括号的臻彩/真彩等）与尾部含画质词的括号组反复剥离，
// 覆盖「片名 臻彩」「片名（臻彩修复）」等词表外组合。
let trailing = #"\s*(更新至\d+集|连载至\d+集|杜比视界|杜比全景声|全景声|中英双字|国语版|粤语版|台版|港版|日版|美版|英版|韩版|泰版|未删减|无删减|删减版|修复版|加长版|导演剪辑版|完结|国语|粤语|英语|中字|双语|原声|高清|超清|蓝光|真彩|臻彩|原彩|帧享|巨幕|高帧|高码|无水印|HDR|2160P|1080I|1080P|720P|4K|8K|HD|H\.265|H265|HEVC|X265|X264|60帧|120帧|60FPS|120FPS|深度解读|剧情解析|影视解说|电影解说|电视剧解说|动漫解说|一口气看完|带你看完|解说版|解说|杜比)$"#
let trailingQualityParen = #"\s*[（(][^（()）]{0,24}(?:臻彩|真彩|原彩|帧享|巨幕|高码|高帧|画质|杜比|HDR|4K|8K|蓝光|超清|高清|无水印|全景声|原画|修复|60帧|120帧)[^（()）]{0,24}[）)]$"#
// 尾部中文括号标签收紧：只剥版本/进度类标签
// （完整版/收藏版/更新至X集/上集等，剧场版除外），
// 不再无差别剥 2-8 字中文括号组——（命运之战）类
// 副标题被误删会让查询名与 TMDB 标题对不上；
// 单字（上）（下）保留口径不变。
let trailingChineseParen = #"\s*[（(](?!剧场版[）)])(?:[^（()）]{0,6}版|更新至\d+集|连载至\d+集|全\d+集|完结|上集|中集|下集)[）)]$"#
var previous = ""
while previous != text {
previous = text
text = text.replacingOccurrences(
of: trailingQualityParen, with: "",
options: [.regularExpression,.caseInsensitive]
).trimmingCharacters(in: .whitespaces)
text = text.replacingOccurrences(
of: trailingChineseParen, with: "",
options: [.regularExpression,.caseInsensitive]
).trimmingCharacters(in: .whitespaces)
text = text.replacingOccurrences(
of: trailing, with: "",
options: [.regularExpression,.caseInsensitive]
).trimmingCharacters(in: .whitespaces)
}
return text.isEmpty ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : text
}

nonisolated static func normalize(_ raw: String) -> String {
let cleaned = cleanTitle(raw).replacingOccurrences(of: "剧场版", with: "剧场")
let punctuation = CharacterSet(charactersIn: " \t！？!?，,。、；;：:·～~…—－“”‘’\"'（）()[]《》〈〉")
return cleaned.lowercased()
.components(separatedBy: punctuation)
.joined()
}

// MARK: 落盘缓存（UserDefaults JSON，不设条数上限）

private static let diskKey = TmdbDiskSnapshot.key
/// 落盘整表只解码一次并内存持有：旧版每次命中/写入都
/// 整表重复解码，首页几十张卡片反复解整表 JSON。
/// 条数不限（与图片磁盘缓存不限同口径）：旧匹配不被新
/// 条目顶掉，手动清图片缓存时整表一并清除。
private var diskCacheMemory: [String: TmdbMatch]?
private var diskPersistGeneration = 0

private func diskEntry(_ key: String) -> TmdbMatch? {
if diskCacheMemory == nil {
// 与同步快照共用一次解码结果，整表全程只解码一次。
// 旧签名条目不 prune：作 fallback 种子保留（见
// selectionSignature 注释），重匹配失败不丢已缓存图。
diskCacheMemory = TmdbDiskSnapshot.shared.loadedTable()
}
return diskCacheMemory?[key]
}

/// 精确键命中优先；未命中时旧签名/异别名条目 fallback，
/// 并把该条目迁移写到当前键（后续命中走新键、后台
/// revalidate 刷新选图/logo）。迁移只复制不删旧条目，
/// 刷新失败时旧图仍在，不必删缓存重来。
private func diskOrLegacyEntry(
_ prepared: PreparedQuery) -> TmdbMatch? {
if let exact = diskEntry(prepared.cacheKey) { return exact }
guard let table = diskCacheMemory,
let legacy = Self.legacyMatch(
in: table, baseKey: prepared.baseKey,
tvOnly: prepared.tvOnly,
excluding: prepared.cacheKey) else { return nil }
storeDisk(prepared.cacheKey, legacy)
return legacy
}

private func storeDisk(_ key: String, _ match: TmdbMatch) {
_ = diskEntry(key)
guard var cache = diskCacheMemory else { return }
// 快速结果不覆盖已有全量结果，避免详情元数据被降级。
if match.isPosterOnly == true,
let existing = cache[key], existing.isPosterOnly != true {
return
}
let previous = cache[key]
cache[key] = match
diskCacheMemory = cache
TmdbDiskSnapshot.shared.set(match, forKey: key)
scheduleDiskPersist()
// 后台刷新选图（logo 补到/海报组/无字组/背景变化）广播
// 回刷：详情/Hero 已上屏的旧状态不必退出重进才换高清图
// 与 logo。首次落盘不广播（等待中的调用方直接拿结果）。
let imageSelectionChanged = previous.map {
$0.logoPath != match.logoPath
|| $0.posterPaths != match.posterPaths
|| $0.textlessPosterPaths != match.textlessPosterPaths
|| $0.backdropPath != match.backdropPath
|| $0.backdropPaths != match.backdropPaths
} ?? false
if previous != nil, imageSelectionChanged {
NotificationCenter.default.post(
name: .tmdbLogoUpdated, object: nil,
userInfo: ["cacheKey": key, "match": match])
}
}

/// 合并落盘：快速路径批量出图时不逐条整表编码，1.5s 内
/// 多次写入只编码一次；代次作废清缓存前的待写任务。
private func scheduleDiskPersist() {
diskPersistGeneration += 1
let generation = diskPersistGeneration
Task { [weak self] in
try? await Task.sleep(nanoseconds: 1_500_000_000)
await self?.persistDisk(generation: generation)
}
}

private func persistDisk(generation: Int) {
guard generation == diskPersistGeneration,
let cache = diskCacheMemory else { return }
if let data = try? JSONEncoder().encode(cache) {
UserDefaults.standard.set(data, forKey: Self.diskKey)
}
}
}

// MARK: - TMDB 增项模型

struct TmdbEpisodeInfo: Equatable, Identifiable {
var seasonNumber: Int
var episodeNumber: Int
var name: String
var overview: String
var airDate: String
var runtimeMinutes: Int?
var stillPath: String?
var id: String { "\(seasonNumber)-\(episodeNumber)" }
var stillURL: URL? { TmdbSettings.imageURL(path: stillPath, size: "w500") }
}

struct TmdbPersonInfo: Equatable, Identifiable {
var id: Int
var name: String
var biography: String
var birthday: String
var placeOfBirth: String
var profilePath: String?
var knownForDepartment: String
var profileURL: URL? { TmdbSettings.imageURL(path: profilePath, size: "w185") }
}

struct TmdbSimilarItem: Equatable, Identifiable {
var id: Int
var title: String
var posterPath: String
var year: String
var rating: Double
var posterURL: URL? { TmdbSettings.imageURL(path: posterPath, size: "w342") }
}
