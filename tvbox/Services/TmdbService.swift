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
static let preferTextlessPosterKey = "tmdb_prefer_textless_poster"
static let logoLanguageKey = "tmdb_logo_language"
static let posterLanguageKey = "tmdb_poster_language"

static let defaultApiBase = "https://api.tmdb.org"
static let defaultImageBase = "https://images.tmdb.org/t/p"

/// 内置公共 Key（与 Android 壳子同值）：设置留空时使用，界面不展示。
static let builtinApiKey = "d7040155454e7fdf547c4d889ebbcca7"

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
/// 优先高清无字海报（Rex 同名开关），默认开：海报本身无字，片名靠 Logo 叠加。
static var preferTextlessPoster: Bool {
UserDefaults.standard.object(forKey: preferTextlessPosterKey) as? Bool ?? true
}
/// Logo 语言：0 跟随元数据语言（中文优先）/ 1 影片原语言。
static var logoLanguage: Int {
min(max(UserDefaults.standard.integer(forKey: logoLanguageKey), 0), 1)
}
/// 海报语言：空=跟随默认；zh/en/ja/ko 指定语言；null=无字海报。
static var posterLanguage: String {
UserDefaults.standard.string(forKey: posterLanguageKey) ?? ""
}
/// 选图设置签名：进匹配缓存键，改设置即重选并落盘缓存重选结果
/// （Rex：海报语言非默认时额外请求重新选图并本地缓存）。
static var selectionSignature: String {
"sel|\(preferTextlessPoster ? 1 : 0)|\(logoLanguage)|\(posterLanguage)"
}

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
var logoURL: URL? { TmdbSettings.imageURL(path: logoPath, size: "w185") }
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
/// 选图池：优先无字开关开（默认）且未指定带字海报语言时，
/// 有无字海报就只在无字组内选（固定/随机/轮播同口径，对齐安卓
/// 详情轮播只用无字海报）；无无字或开关关才退回全部海报组。
var preferredPosterPaths: [String] {
let language = TmdbSettings.posterLanguage
if TmdbSettings.preferTextlessPoster,
language.isEmpty || language == "null",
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
var backdropURL: URL? { TmdbSettings.imageURL(path: backdropPath, size: "w1280")}
var logoURL: URL? { TmdbSettings.imageURL(path: logoPath, size: "w780")}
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
/// 清缓存时置空防复活。图片本体仍走 URLCache 磁盘本地读。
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
}

actor TmdbService {
static let shared = TmdbService()

/// 冷启动同步命中落盘匹配（全量或快速结果均可先出图，
/// 快速结果的 detail 补全仍由 matchPoster 后台触发）。
nonisolated static func synchronousDiskMatch(name: String,
year: String) -> TmdbMatch? {
guard TmdbSettings.isActive else { return nil }
let query = cleanTitle(name)
guard !query.isEmpty else { return nil }
let yearInt = Int(year.prefix(4)) ?? 0
let cacheKey = normalize(query) + "|" + String(yearInt)
+ "|" + TmdbSettings.selectionSignature
return TmdbDiskSnapshot.shared.match(forKey: cacheKey)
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

/// 按片名+年份匹配；未启用/无结果/失败返回 nil（调用方回退站点数据）。
func match(name: String, year: String,
priority: TmdbPriority = .card) async -> TmdbMatch? {
guard TmdbSettings.isActive else { return nil}
let query = Self.cleanTitle(name)
guard !query.isEmpty else { return nil}
let yearInt = Int(year.prefix(4)) ?? 0
let cacheKey = Self.normalize(query) + "|" + String(yearInt) + "|" + TmdbSettings.selectionSignature
if let cached = memoryCache[cacheKey], let cached {
revalidateInBackground(cached, cacheKey: cacheKey)
return cached
}
// 快速路径已有好结果时作 seed：只补 detail，不再重复
// search/images；后台补全失败也不遮蔽这份好结果。
var seed = posterCache[cacheKey]
var seedImagesApplied = posterImagesApplied.contains(cacheKey)
if seed == nil, let disk = diskEntry(cacheKey) {
if disk.isPosterOnly == true {
seed = disk
seedImagesApplied = disk.textlessPosterPaths != nil
posterCache[cacheKey] = disk
if seedImagesApplied { posterImagesApplied.insert(cacheKey) }
} else {
memoryCache[cacheKey] = disk
revalidateInBackground(disk, cacheKey: cacheKey)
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
return await self.fetchMatch(query: query, year: yearInt, cacheKey: cacheKey,
priority: priority, seed: seed,
seedImagesApplied: seedImagesApplied)
}
inFlight[cacheKey] = task
let result = await task.value
inFlight[cacheKey] = nil
return result ?? posterCache[cacheKey]
}

/// 海报快速匹配（Hero/卡片）：只走 search+images 两请求，
/// 不等 detail(append credits/videos 大包)。Android Hero 同样
/// 只 resolveTextlessPoster(search+images)，详情元数据另拉；
/// iOS 旧版 Hero 等全量 match 三请求齐了才出图，是大海报
/// 慢的主因。完整匹配后台补齐供详情页用。
func matchPoster(name: String, year: String,
priority: TmdbPriority = .card) async -> TmdbMatch? {
guard TmdbSettings.isActive else { return nil}
let query = Self.cleanTitle(name)
guard !query.isEmpty else { return nil}
let yearInt = Int(year.prefix(4)) ?? 0
let cacheKey = Self.normalize(query) + "|" + String(yearInt) + "|" + TmdbSettings.selectionSignature
if let cached = memoryCache[cacheKey], let cached {
revalidateInBackground(cached, cacheKey: cacheKey)
return cached
}
// 已有快速好结果先返回，后台补全失败/负缓存都不遮蔽它。
if let cached = posterCache[cacheKey] {
startFullMatchInBackground(query: query, year: yearInt, cacheKey: cacheKey)
return cached
}
if let disk = diskEntry(cacheKey) {
if disk.isPosterOnly == true {
// 冷启动同步命中快速结果出图，后台只补 detail。
posterCache[cacheKey] = disk
if disk.textlessPosterPaths != nil {
posterImagesApplied.insert(cacheKey)
}
startFullMatchInBackground(query: query, year: yearInt, cacheKey: cacheKey)
return disk
}
memoryCache[cacheKey] = disk
revalidateInBackground(disk, cacheKey: cacheKey)
return disk
}
if isNegativeFresh(cacheKey) { return nil }
if let task = posterInFlight[cacheKey] { return await task.value }
let task = Task<TmdbMatch?, Never> { [weak self] in
guard let self else { return nil }
return await self.fetchPosterMatch(query: query, year: yearInt,
cacheKey: cacheKey, priority: priority)
}
posterInFlight[cacheKey] = task
let result = await task.value
posterInFlight[cacheKey] = nil
if result != nil { startFullMatchInBackground(query: query, year: yearInt, cacheKey: cacheKey) }
return result
}

private func fetchPosterMatch(query: String, year: Int, cacheKey: String,
priority: TmdbPriority) async -> TmdbMatch? {
var components = URLComponents(string: TmdbSettings.apiBase + "/3/search/multi")
components?.queryItems = [
URLQueryItem(name: "query", value: query),
URLQueryItem(name: "language", value: "zh-CN"),
URLQueryItem(name: "include_adult", value: "false"),
]
guard let searchURL = components?.url,
let searchData = await request(searchURL, priority: priority) else {
// 请求失败不负缓存，下次可重试。
return nil
}
guard let hit = Self.pickBest(searchData, name: query, year: year) else {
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
private func startFullMatchInBackground(query: String, year: Int, cacheKey: String) {
guard memoryCache[cacheKey] == nil, inFlight[cacheKey] == nil else { return }
if let failedAt = fullMatchFailedAt[cacheKey],
Date().timeIntervalSince(failedAt) < 5 * 60 { return }
let seed = posterCache[cacheKey]
let seedImagesApplied = posterImagesApplied.contains(cacheKey)
let task = Task<TmdbMatch?, Never> { [weak self] in
guard let self else { return nil }
return await self.fetchMatch(query: query, year: year, cacheKey: cacheKey,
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

/// 图片缓存独立清理（Rex 同名项）：清内存图、磁盘 URLCache 与
/// TMDB 匹配/选图落盘缓存，下次按当前选图设置重新选图。
@MainActor
static func clearImageCache() {
ImageCache.shared.clear()
ImageLoader.shared.clearCache()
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

private func fetchMatch(query: String, year: Int, cacheKey: String,
priority: TmdbPriority, seed: TmdbMatch?,
seedImagesApplied: Bool) async -> TmdbMatch? {
let hit: TmdbMatch
if let seed {
// 复用快速路径 search 结果，不再重复 search。
hit = seed
} else {
var components = URLComponents(string: TmdbSettings.apiBase + "/3/search/multi")
components?.queryItems = [
URLQueryItem(name: "query", value: query),
URLQueryItem(name: "language", value: "zh-CN"),
URLQueryItem(name: "include_adult", value: "false"),
]
guard let searchURL = components?.url,
let searchData = await request(searchURL, priority: priority) else {
return nil
}
guard let found = Self.pickBest(searchData, name: query, year: year) else {
negativeCache[cacheKey] = Date()
return nil
}
hit = found
prewarmSearchImages(hit, priority: priority)
}
// detail 一次带 credits/videos；images 已由快速路径选好时
// 不再 append images、也不重拉 /images，只补元数据一请求。
// 快速路径 images 失败时才并行重试 /images（非重复请求）。
var detailComponents = URLComponents(
string: TmdbSettings.apiBase + "/3/\(hit.mediaType)/\(hit.id)"
)
detailComponents?.queryItems = [
URLQueryItem(name: "language", value: "zh-CN"),
URLQueryItem(name: "append_to_response",
value: seedImagesApplied ? "credits,videos" : "images,credits,videos"),
URLQueryItem(name: "include_image_language", value: "zh,en,null"),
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
// 恢复快速路径已选好的无字海报/背景/Logo，不退化选图。
match.posterPaths = hit.posterPaths
match.textlessPosterPaths = hit.textlessPosterPaths
match.backdropPath = hit.backdropPath
match.backdropPaths = hit.backdropPaths
match.logoPath = hit.logoPath
}
}
if let images = await imagesTask {
match = Self.applyImageSelection(match, images)
posterImagesApplied.insert(cacheKey)
} else if !seedImagesApplied, match.logoPath == nil {
complete = false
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
private func revalidateInBackground(_ match: TmdbMatch, cacheKey: String) {
let needsDetail = match.isPosterOnly == true
|| (match.releaseDate == nil && match.seasons == nil
&& match.networks == nil && match.originalLanguage == nil)
let needsLogo = match.logoPath == nil && !logoRevalidated.contains(cacheKey)
// 旧缓存图片排序自愈：无无字海报组字段说明是无字优先口径之前落盘的，
// backdrop 可能带字排前，后台补拉 /images 重选回写。
let needsImages = match.textlessPosterPaths == nil
&& !imageRevalidated.contains(cacheKey)
guard needsDetail || needsLogo || needsImages,
!revalidating.contains(cacheKey) else { return }
revalidating.insert(cacheKey)
Task { [weak self] in
guard let self else { return }
_ = await self.revalidate(match, cacheKey: cacheKey)
await self.finishRevalidate(cacheKey)
}
}
private func finishRevalidate(_ cacheKey: String) { revalidating.remove(cacheKey) }

/// 旧缓存自愈：无 Logo 补拉 Logo；无元数据增项（日期/季/平台等，
/// 增项批之前落盘的缓存）重拉详情合并回写，装新包不用清缓存。
private func revalidate(_ match: TmdbMatch, cacheKey: String) async -> TmdbMatch {
var current = match
if current.isPosterOnly == true
|| (current.releaseDate == nil && current.seasons == nil
&& current.networks == nil && current.originalLanguage == nil) {
var components = URLComponents(
string: TmdbSettings.apiBase + "/3/\(current.mediaType)/\(current.id)")
components?.queryItems = [
URLQueryItem(name: "language", value: "zh-CN"),
URLQueryItem(name: "append_to_response", value: "images,credits,videos"),
URLQueryItem(name: "include_image_language", value: "zh,en,null"),
]
let data: Data?
if let url = components?.url {
data = await request(url, priority: .background)
} else { data = nil }
if let data {
let selected = current
current = Self.mergeDetail(current, data)
if selected.textlessPosterPaths != nil {
current.posterPaths = selected.posterPaths
current.textlessPosterPaths = selected.textlessPosterPaths
current.backdropPath = selected.backdropPath
current.backdropPaths = selected.backdropPaths
current.logoPath = selected.logoPath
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
memoryCache[cacheKey] = current
storeDisk(cacheKey, current)
}
}
return await revalidateLogo(current, cacheKey: cacheKey)
}

private func revalidateLogo(_ match: TmdbMatch, cacheKey: String) async -> TmdbMatch {
guard match.logoPath == nil, !logoRevalidated.contains(cacheKey) else { return match}
let fetched = await fetchLogoPath(mediaType: match.mediaType, id: match.id)
switch fetched {
case .some(.some(let path)):
logoRevalidated.insert(cacheKey)
var updated = match
updated.logoPath = path
memoryCache[cacheKey] = updated
storeDisk(cacheKey, updated)
return updated
case .some(nil):
// 请求成功但确实无可用 Logo：本会话不再重复拉。
logoRevalidated.insert(cacheKey)
return match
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
return .some(Self.pickLogoPath(logos, originalLanguage: nil))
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

/// 按选图设置重选：海报组排序（指定海报语言/无字优先）+ Logo 语言。
static func applyImageSelection(_ base: TmdbMatch, _ images: [String: Any]) -> TmdbMatch {
var match = base
if let posters = images["posters"] as? [[String: Any]], !posters.isEmpty {
let paths = sortPosters(posters).compactMap { $0["file_path"] as? String }
if !paths.isEmpty { match.posterPaths = Array(paths.prefix(10)) }
match.textlessPosterPaths = Array(
textlessPaths(posters).prefix(10))
}
if let logos = images["logos"] as? [[String: Any]] {
match.logoPath = pickLogoPath(logos, originalLanguage: match.originalLanguage)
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

/// 海报组排序：海报语言指定档优先；优先无字开关开时无字（iso 为空）
/// 海报排前（指定语言时该语言内无字不存在，退化为语言优先）；
/// 同档 vote 降序、宽度降序（高清优先）。
static func sortPosters(_ posters: [[String: Any]]) -> [[String: Any]] {
let language = TmdbSettings.posterLanguage
let preferTextless = TmdbSettings.preferTextlessPoster || language == "null"
func rank(_ item: [String: Any]) -> Int {
let iso = (item["iso_639_1"] as? String)?.lowercased()
if !language.isEmpty, language != "null" {
if iso == language { return 0 }
if iso == nil { return preferTextless ? 1 : 2 }
return 3
}
if preferTextless { return iso == nil ? 0 : 1 }
return 0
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
static func textlessPaths(_ items: [[String: Any]]) -> [String] {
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
static func sortBackdrops(_ backdrops: [[String: Any]]) -> [[String: Any]] {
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

// MARK: 解析与匹配（口径同 Android TmdbApi.pickBest）

private static func pickBest(_ data: Data, name: String, year: Int) -> TmdbMatch? {
guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
let results = json["results"] as? [[String: Any]] else { return nil}
let target = normalize(name)
struct Hit {
var match: TmdbMatch
var year: Int
var language: String
}
var hits: [Hit] = []
for item in results {
let mediaType = item["media_type"] as? String ?? ""
guard mediaType == "movie" || mediaType == "tv",
let id = item["id"] as? Int else { continue}
let title = (item["title"] as? String) ?? (item["name"] as? String) ?? ""
let original = (item["original_title"] as? String) ?? (item["original_name"] as? String) ?? ""
guard normalize(title) == target || normalize(original) == target else { continue}
let poster = item["poster_path"] as? String
guard let poster, !poster.isEmpty else { continue}
let date = (item["release_date"] as? String) ?? (item["first_air_date"] as? String) ?? ""
hits.append(Hit(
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
year: Int(date.prefix(4)) ?? 0,
language: item["original_language"] as? String ?? ""
))
}
guard !hits.isEmpty else { return nil}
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
if let logos = images["logos"] as? [[String: Any]] {
match.logoPath = pickLogoPath(logos, originalLanguage: json["original_language"] as? String)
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
/// 次之，其它语言兜底，同档 vote_average 降序。iOS 解码不支持 svg，跳过。
private static func pickLogoPath(_ logos: [[String: Any]], originalLanguage: String?) -> String? {
// Logo 语言=影片原语言时原语言优先，无图按元数据语言（中文优先）兜底（Rex 口径）。
let original = TmdbSettings.logoLanguage == 1
? originalLanguage?.lowercased() : nil
func rank(_ iso: String?) -> Int {
let lower = iso?.lowercased()
if let original, !original.isEmpty, lower == original { return 0 }
guard let lower else { return 2 }
if lower.hasPrefix("zh") { return 1 }
if lower.hasPrefix("en") { return 2 }
return 3
}
return logos
.filter { !(($0["file_path"] as? String) ?? "").hasSuffix(".svg")}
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

nonisolated static func cleanTitle(_ raw: String) -> String {
var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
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
let label = #"(?:\d{4}|国语版|粤语版|台版|港版|日版|美版|韩版|泰版|未删减|无删减|删减版|修复版|导演剪辑版|加长版|杜比视界|杜比全景声|杜比|全景声|真彩|臻彩|原彩|帧享|巨幕|高帧|高码|无水印|国语|粤语|英语|中字|双语|原声|高清|超清|蓝光|原画|全集|完结|抢先版|HDR|2160P|1080I|1080P|720P|4K|8K|HD|BD|TS|TC|DVD|WEB-?DL|BluRay|REMUX|H\.?265|H264|X265|X264|HEVC|60帧|120帧|60FPS|120FPS)"#
text = text.replacingOccurrences(
of: #"[（(]\s*"# + label + #"(?:[\s·/、,，-]*(?:"# + label + #"|版|视听))*\s*[)）]"#,
with: "", options: [.regularExpression,.caseInsensitive]
)
text = text.replacingOccurrences(
of: #"第[一二三四五六七八九十百零两0-9]+[季部]"#,
with: "", options:.regularExpression
)
// 尾部裸标签（无括号的臻彩/真彩等）与尾部含画质词的括号组反复剥离，
// 覆盖「片名 臻彩」「片名（臻彩修复）」等词表外组合。
let trailing = #"\s*(更新至\d+集|连载至\d+集|杜比视界|杜比全景声|全景声|中英双字|国语版|粤语版|台版|港版|日版|美版|英版|韩版|泰版|未删减|无删减|删减版|修复版|加长版|导演剪辑版|完结|国语|粤语|英语|中字|双语|原声|高清|超清|蓝光|真彩|臻彩|原彩|帧享|巨幕|高帧|高码|无水印|HDR|2160P|1080I|1080P|720P|4K|8K|HD|H\.265|H265|HEVC|X265|X264|60帧|120帧|60FPS|120FPS|杜比)$"#
let trailingQualityParen = #"\s*[（(][^（()）]{0,24}(?:臻彩|真彩|原彩|帧享|巨幕|高码|高帧|画质|杜比|HDR|4K|8K|蓝光|超清|高清|无水印|全景声|原画|修复|60帧|120帧)[^（()）]{0,24}[）)]$"#
// 通用尾部中文括号标签：（原彩）（臻彩版）等词表外短标签也剥离；
// 单字（上）（下）保留，避免误删分部信息。
let trailingChineseParen = #"\s*[（(][\u4e00-\u9fff]{2,8}[）)]$"#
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

// MARK: 落盘缓存（UserDefaults JSON，上限 300 条）

private static let diskKey = TmdbDiskSnapshot.key
/// 落盘整表只解码一次并内存持有：旧版每次命中/写入都
/// 整表重复解码，首页几十张卡片反复解 300 条 JSON。
private var diskCacheMemory: [String: TmdbMatch]?
private var diskPersistGeneration = 0

private func diskEntry(_ key: String) -> TmdbMatch? {
if diskCacheMemory == nil {
// 与同步快照共用一次解码结果，整表全程只解码一次。
diskCacheMemory = TmdbDiskSnapshot.shared.loadedTable()
}
return diskCacheMemory?[key]
}

private func storeDisk(_ key: String, _ match: TmdbMatch) {
_ = diskEntry(key)
guard var cache = diskCacheMemory else { return }
// 快速结果不覆盖已有全量结果，避免详情元数据被降级。
if match.isPosterOnly == true,
let existing = cache[key], existing.isPosterOnly != true {
return
}
cache[key] = match
if cache.count > 300 {
for stale in cache.keys.prefix(cache.count - 300) { cache[stale] = nil }
}
diskCacheMemory = cache
TmdbDiskSnapshot.shared.set(match, forKey: key)
scheduleDiskPersist()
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
