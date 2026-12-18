import Foundation

/// 防搬防抄：密钥/盐类字符串 XOR 混淆存储，运行时还原。
/// 只抬高静态扫描与直接搬运成本，不防运行时 dump（与 YMMusic 同口径）。
enum ObfuscatedString {
    static func decode(_ bytes: [UInt8], key: UInt8) -> String {
        let plain = bytes.enumerated().map { index, byte in
            byte ^ key ^ UInt8(index & 0xFF)
        }
        return String(decoding: plain, as: UTF8.self)
    }
}
