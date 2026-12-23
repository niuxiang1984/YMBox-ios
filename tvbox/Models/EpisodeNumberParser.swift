import Foundation

/// 集号解析（详情选集小卡/选集弹窗/播放器标题/继续观看/
/// 弹幕匹配/下载排序共用一份口径，调用方提取不到回退
/// 列表序号）。
///
/// 旧口径（移植 Android EpisodeMatcher）先剥 []/() 再找
/// 「分隔符+数字」，规格注没剥，`[1.6GB]03.mkv
/// 【X-心诉/4K EDR 50fps】` 先命中规格里的「 50」误显
/// 第50集；兜底把全串数字拼接，规格多的标题显一长串。
/// 新口径按语义强度分档，强档在原文上匹配（集号可能
/// 在【第3集】这类括号注里），弱档先剥括号注与规格
/// 数字再取首个独立数字；>4 位长串不截断、直接放弃
/// （日期/ID 类），回退列表序号。
enum EpisodeNumberParser {
static func parse(_ name: String) -> Int? {
let text = normalizeFullwidthDigits(name)
.trimmingCharacters(in:.whitespacesAndNewlines)
guard !text.isEmpty else { return nil}

// 强档 1：文件名 `03.mkv`（实际文件最可信，压过
// 括号注里的规格/总集数）；年份形（Movie.2024.mkv）
// 不是集号，跳过继续找。
if let number = firstNumber(
in: text,
pattern: #"(?<!\d)(\d{1,4})(?!\d)\s*\.(?:mkv|mp4|avi|mov|ts|m2ts|flv|wmv|webm|rmvb|mpg|mpeg)\b"#,
rejectYear: true
) { return number}
// 强档 2：S01E06。
if let number = firstNumber(
in: text,
pattern: #"(?i)(?<![A-Za-z0-9])S\d{1,2}\s*[-_.]?\s*E(\d{1,4})(?!\d)"#
) { return number}
// 强档 3：第X集/话/期/回（阿拉伯与中文数字；季号
// 「第1季」不在档内，「第1季第5集」命中 5）。
if let number = firstNumber(
in: text,
pattern: #"第\s*(\d{1,4})(?!\d)\s*[集话話期回]"#
) { return number}
if let raw = firstCapture(
in: text,
pattern: #"第\s*([零〇一二三四五六七八九十百千两]+)\s*[集话話期回]"#
), let number = chineseNumber(raw) { return number}
// 强档 4：EP12 / E03（E 前不许贴字母，EDR/HEVC/
// EAC3 这类规格词不误命中）。
if let number = firstNumber(
in: text,
pattern: #"(?i)(?<![A-Za-z])EP\s*[-_.]?\s*(\d{1,4})(?!\d)"#
) { return number}
if let number = firstNumber(
in: text,
pattern: #"(?i)(?<![A-Za-z0-9])E\s*[-_.]?\s*(\d{1,4})(?!\d)"#
) { return number}
// 强档 5：括号注后紧跟数字 `]03`/`】03`（无扩展名
// 的文件名形态）。
if let number = firstNumber(
in: text,
pattern: #"[\]】）)]\s*[-_.]?\s*(\d{1,4})(?!\d)"#,
rejectYear: true
) { return number}
// 强档 6：裸 `03集`/`12话`（全/共/更新至后的总集数
// 不是本集集号，排除）。
if let number = firstNumber(
in: text,
pattern: #"(?<![全共至\d])(\d{1,4})(?!\d)\s*[集话話期]"#
) { return number}

// 弱档：剥日期/时长/括号注/规格（大小、帧率、分辨率、
// 编码、码率、年份、季号、总集数）后，取首个独立
// 1~4 位数字；纯规格标题剥完无数字返回 nil。
var stripped = text
for pattern in specStripPatterns {
stripped = stripped.replacingOccurrences(
of: pattern, with: " ", options:.regularExpression)
}
return firstNumber(
in: stripped,
pattern: #"(?<!\d)(\d{1,4})(?!\d)"#,
rejectYear: true
)
}

/// 弱档剥除表：顺序即优先级（日期/括号注先于规格）。
private static let specStripPatterns: [String] = [
// 日期 2024-01-05 / 2024.01（综艺日期名不当集号）
#"\b\d{4}[-./]\d{1,2}(?:[-./]\d{1,2})?\b"#,
// 时长/进度 03:45
#"\b\d{1,2}:\d{2}(?::\d{2})?\b"#,
// 括号注（含，旧口径漏剥的正是它）
#"【[^】]*】|\[[^\]]*\]|（[^）]*）|\([^)]*\)"#,
// 总集数 全24集/共24集/更新至第24集
#"[全共]\s*\d+\s*[集话期]|更新至\s*第?\s*\d+\s*[集话期]"#,
// 大小/帧率/码率等带单位数字 1.6GB/50fps/8000kbps
#"(?i)\d+(?:\.\d+)?\s*(?:gb|mb|kb|tb|fps|hz|khz|mbps|kbps|mbit|bits?)\b"#,
#"\d+\s*帧"#,
// 分辨率 1080p/4K/1920x1080
#"(?i)\b\d{3,4}\s*[pi]\b"#,
#"(?i)\b[248]k\b"#,
#"\d{3,4}\s*[x×]\s*\d{3,4}"#,
// 编码/音轨 H265/HEVC/EAC3
#"(?i)\b(?:h|x)\.?26[45]\b|\bhevc\b|\bavc\b|\baac\b|\beac3\b|\bac3\b|\bdts\b|\bflac\b|\bopus\b"#,
// 动态范围 HDR10+/EDR（贴连数字一并剥，空格后的
// 数字可能是集号不动）
#"(?i)\b(?:hdr10\+?|hdr|edr)(?:\d+)?\b"#,
// 码率/时长裸数字
#"码率\s*\d+|比特率\s*\d+"#,
#"\d+\s*(?:分钟|秒)"#,
// 季号 第1季/S01（集号强档已先行，剩下的不是集号）
#"第\s*\d+\s*季"#,
#"(?i)(?<![A-Za-z])S\d{1,2}(?![A-Za-z0-9])"#,
// 年份与扩展名残字
#"\b(?:19|20)\d{2}\b"#,
#"(?i)\b(?:mkv|mp4|avi|mov|ts|m2ts|flv|wmv|webm|rmvb|mpg|mpeg)\b"#,
]

/// 首个合格捕获数字：年份形（弱档/文件名档）与小数
/// 碎片（1.6GB 的 1 与 6、3.5集 的 5）跳过继续找，
/// 不因首个不合格就放弃整串。
private static func firstNumber(in text: String, pattern: String,
rejectYear: Bool = false) -> Int? {
guard let regex = try? NSRegularExpression(pattern: pattern)
else { return nil}
let range = NSRange(text.startIndex..., in: text)
for match in regex.matches(in: text, range: range) {
guard match.numberOfRanges > 1,
let capture = Range(match.range(at: 1), in: text),
let value = Int(text[capture]) else { continue}
if rejectYear, (1900...2099).contains(value) { continue}
if isDecimalFragment(in: text, capture: capture) { continue}
return value
}
return nil
}

private static func firstCapture(in text: String,
pattern: String) -> String? {
guard let regex = try? NSRegularExpression(pattern: pattern),
let match = regex.firstMatch(
in: text, range: NSRange(text.startIndex..., in: text)),
match.numberOfRanges > 1,
let capture = Range(match.range(at: 1), in: text)
else { return nil}
return String(text[capture])
}

/// 小数碎片判定：捕获数字与相邻一位数字只隔一个小数点
/// （1.6/5.1/3.5）时是规格/特别篇小数，不是集号；
/// 相邻数字串更长（2024.03/S01.03/03.1080p）是分隔符
/// 形态，不算小数。
private static func isDecimalFragment(
in text: String, capture: Range<String.Index>
) -> Bool {
if capture.lowerBound > text.startIndex {
let dot = text.index(before: capture.lowerBound)
if text[dot] == ".", dot > text.startIndex {
let beforeDot = text.index(before: dot)
if text[beforeDot].isNumber,
beforeDot == text.startIndex
|| !text[text.index(before: beforeDot)].isNumber {
return true
}
}
}
if capture.upperBound < text.endIndex,
text[capture.upperBound] == "." {
let afterDot = text.index(after: capture.upperBound)
if afterDot < text.endIndex, text[afterDot].isNumber {
let afterRun = text.index(after: afterDot)
if afterRun == text.endIndex
|| !text[afterRun].isNumber {
return true
}
}
}
return false
}

/// 中文数字：第十二集=12、第二十三话=23、
/// 第一百零五集=105、第十集=10。
private static func chineseNumber(_ raw: String) -> Int? {
let digits: [Character: Int] = [
"零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3,
"四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
]
var total = 0
var current = 0
for character in raw {
if let digit = digits[character] {
current = digit
} else if character == "十" || character == "百"
|| character == "千" {
let unit = character == "十" ? 10
: (character == "百" ? 100 : 1000)
total += (current == 0 ? 1 : current) * unit
current = 0
} else {
return nil
}
}
let value = total + current
return value > 0 ? value : nil
}

/// 全角数字归一（０３→03），其余字符不动。
private static func normalizeFullwidthDigits(_ text: String) -> String {
String(text.map { character in
guard let scalar = character.unicodeScalars.first,
character.unicodeScalars.count == 1,
(0xFF10...0xFF19).contains(scalar.value),
let ascii = UnicodeScalar(scalar.value - 0xFEE0)
else { return character}
return Character(ascii)
})
}
}
