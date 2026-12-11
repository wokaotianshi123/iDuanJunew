import Compression
import Foundation

/// 只读 zip 中央目录：兼容层只需要"看包结构"和"取一两个小文件"，绝不整包解压。
///
/// iOS 侧没有系统 zip API（`.idjplugin` 是 JSON 文本，既有代码用不到 zip），
/// 所以这里自己扫中央目录；解压用 libcompression 的 `COMPRESSION_ZLIB`
/// —— 它就是 raw deflate（zip method 8），不需要再引第三方库。
///
/// 与 `prototypes/guoapp-compat/dart/lib/compat_zip.dart` 对应。
enum CompatZip {

    struct Entry: Equatable {
        let name: String
        let size: Int
        let compressedSize: Int
        let method: Int
        let localHeaderOffset: Int
        let isDir: Bool

        /// 是否位于包根目录（不含 `/`）。
        var isRoot: Bool { !name.contains("/") }
    }

    struct ZipError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let sigLocal: UInt32 = 0x0403_4b50
    static let sigCentral: UInt32 = 0x0201_4b50
    static let sigEocd: UInt32 = 0x0605_4b50

    /// 是否像 zip：正常包以本地头开头，空包只有 EOCD。
    static func isZip(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 4 else { return false }
        if u32(bytes, 0) == sigLocal { return true }
        return bytes.count >= 22 && u32(bytes, bytes.count - 22) == sigEocd
    }

    /// 读中央目录。找不到 EOCD 视为坏包。
    static func centralDirectory(_ bytes: [UInt8]) throws -> [Entry] {
        guard let eocd = findEocd(bytes) else {
            throw ZipError(message: "没有找到中央目录结束标记")
        }
        let total = Int(u16(bytes, eocd + 10))
        var offset = Int(u32(bytes, eocd + 16))
        var entries: [Entry] = []
        entries.reserveCapacity(total)
        for index in 0..<total {
            guard offset + 46 <= bytes.count, u32(bytes, offset) == sigCentral else {
                throw ZipError(message: "中央目录第 \(index) 条记录损坏")
            }
            let method = Int(u16(bytes, offset + 10))
            let compressed = Int(u32(bytes, offset + 20))
            let size = Int(u32(bytes, offset + 24))
            let nameLen = Int(u16(bytes, offset + 28))
            let extraLen = Int(u16(bytes, offset + 30))
            let commentLen = Int(u16(bytes, offset + 32))
            let localOffset = Int(u32(bytes, offset + 42))
            let nameEnd = offset + 46 + nameLen
            guard nameEnd <= bytes.count else {
                throw ZipError(message: "中央目录第 \(index) 条名字越界")
            }
            // zip 规范里未置 UTF-8 标记的包是 CP437；这里按 UTF-8 解。
            // 兼容层只关心 ASCII 文件名（manifest.json / main.js / xiaoguo.json），
            // 中文名解不解得出来都不影响判定。
            let name = String(decoding: bytes[(offset + 46)..<nameEnd], as: UTF8.self)
            entries.append(
                Entry(
                    name: name,
                    size: size,
                    compressedSize: compressed,
                    method: method,
                    localHeaderOffset: localOffset,
                    isDir: name.hasSuffix("/")
                )
            )
            offset = nameEnd + extraLen + commentLen
        }
        return entries
    }

    /// 取一个文件的原始字节（按需解压，不全包解）。
    static func readEntry(_ bytes: [UInt8], _ entry: Entry) throws -> [UInt8] {
        let offset = entry.localHeaderOffset
        guard offset + 30 <= bytes.count, u32(bytes, offset) == sigLocal else {
            throw ZipError(message: "本地文件头损坏：\(entry.name)")
        }
        let nameLen = Int(u16(bytes, offset + 26))
        let extraLen = Int(u16(bytes, offset + 28))
        let start = offset + 30 + nameLen + extraLen
        let end = start + entry.compressedSize
        guard end <= bytes.count else {
            throw ZipError(message: "文件数据越界：\(entry.name)")
        }
        let raw = bytes[start..<end]
        switch entry.method {
        case 0:
            return Array(raw)
        case 8:
            // method=8 是 raw deflate；中央目录里的 size 是解压后长度，正常包够用。
            for capacity in [max(entry.size, 64), 1 << 16, 1 << 22] {
                if let out = inflateRaw(raw, capacity: capacity) {
                    if out.count != capacity { return out }
                    // 填满了目标缓冲：可能是包内 size 撒谎被截断，加大再试。
                    if capacity == entry.size { continue }
                    return out
                }
            }
            throw ZipError(message: "解压失败：\(entry.name)")
        default:
            throw ZipError(message: "不支持的压缩方式 \(entry.method)：\(entry.name)")
        }
    }

    /// 按名字取文件（只认包根的同名文件）。
    static func readEntryByName(_ bytes: [UInt8], _ name: String, entries: [Entry]? = nil) -> [UInt8]? {
        let list: [Entry]
        if let entries {
            list = entries
        } else {
            guard let parsed = try? centralDirectory(bytes) else { return nil }
            list = parsed
        }
        guard let entry = list.first(where: { !$0.isDir && $0.name == name }) else { return nil }
        return try? readEntry(bytes, entry)
    }

    static func findEocd(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 22 else { return nil }
        let floor = max(bytes.count - 22 - 0xFFFF, 0)
        var i = bytes.count - 22
        while i >= floor {
            if u32(bytes, i) == sigEocd { return i }
            i -= 1
        }
        return nil
    }

    /// 解 gzip（HGhubX 分享口令里可能是 gzip 压缩的 JSON）。
    /// 只处理头部（FEXTRA/FNAME/FCOMMENT/FHCRC），deflate 段复用 `inflateRaw`。
    static func gunzip(_ bytes: [UInt8]) -> [UInt8]? {
        guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b else { return nil }
        let flags = bytes[3]
        var idx = 10
        if flags & 0x04 != 0 {
            guard idx + 2 <= bytes.count else { return nil }
            let extra = Int(bytes[idx]) | (Int(bytes[idx + 1]) << 8)
            idx += 2 + extra
        }
        if flags & 0x08 != 0 {
            while idx < bytes.count, bytes[idx] != 0 { idx += 1 }
            idx += 1
        }
        if flags & 0x10 != 0 {
            while idx < bytes.count, bytes[idx] != 0 { idx += 1 }
            idx += 1
        }
        if flags & 0x02 != 0 { idx += 2 }
        guard idx < bytes.count else { return nil }
        let capacity = min(16 * 1024 * 1024, max(4096, bytes.count * 20))
        return inflateRaw(bytes[idx...], capacity: capacity)
    }

    private static func inflateRaw(_ input: ArraySlice<UInt8>, capacity: Int) -> [UInt8]? {
        let source = Array(input)
        var output = [UInt8](repeating: 0, count: capacity)
        let written = source.withUnsafeBufferPointer { src -> Int in
            guard let base = src.baseAddress else { return 0 }
            return output.withUnsafeMutableBufferPointer { dst -> Int in
                guard let dbase = dst.baseAddress else { return 0 }
                return compression_decode_buffer(dbase, dst.count, base, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        return Array(output.prefix(written))
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}
