package com.iduanjunew.app.core.compat

import java.util.zip.Inflater

/**
 * 只读 zip 中央目录：兼容层只需要"看包结构"和"取一两个小文件"，绝不整包解压。
 *
 * 与 `prototypes/guoapp-compat/dart/lib/compat_zip.dart`、`desktop/rust/src/compat/zip.rs`
 * 对应。这里不用 `java.util.zip.ZipFile`，理由有两条：
 *  1. `ZipFile` 只接受文件路径，探测器是纯函数（字节进、结果出），不该落盘；
 *  2. `ZipInputStream` 会把整包走一遍，8 MB 的源包白解。
 * 所以自己扫中央目录，需要哪个文件才 inflate 哪个。
 */
object CompatZip {
    const val SIG_LOCAL = 0x04034b50
    const val SIG_CENTRAL = 0x02014b50
    const val SIG_EOCD = 0x06054b50

    class Entry(
        val name: String,
        val size: Int,
        val compressedSize: Int,
        val method: Int,
        val localHeaderOffset: Int,
        val isDir: Boolean,
    ) {
        /** 是否位于包根目录（不含 `/`）。 */
        val isRoot: Boolean get() = !name.contains('/')
    }

    class ZipFormatException(message: String) : Exception(message)

    /** 是否像 zip：正常包以本地头开头，空包只有 EOCD。 */
    fun isZip(bytes: ByteArray): Boolean {
        if (bytes.size < 4) return false
        if (u32(bytes, 0) == SIG_LOCAL) return true
        return bytes.size >= 22 && u32(bytes, bytes.size - 22) == SIG_EOCD
    }

    /** 读中央目录。找不到 EOCD 视为坏包。 */
    fun centralDirectory(bytes: ByteArray): List<Entry> {
        val eocd = findEocd(bytes) ?: throw ZipFormatException("没有找到中央目录结束标记")
        val total = u16(bytes, eocd + 10)
        var offset = u32(bytes, eocd + 16)
        val entries = ArrayList<Entry>(total)
        for (index in 0 until total) {
            if (offset + 46 > bytes.size || u32(bytes, offset) != SIG_CENTRAL) {
                throw ZipFormatException("中央目录第 $index 条记录损坏")
            }
            val method = u16(bytes, offset + 10)
            val compressed = u32(bytes, offset + 20)
            val size = u32(bytes, offset + 24)
            val nameLen = u16(bytes, offset + 28)
            val extraLen = u16(bytes, offset + 30)
            val commentLen = u16(bytes, offset + 32)
            val localOffset = u32(bytes, offset + 42)
            val nameEnd = offset + 46 + nameLen
            if (nameEnd > bytes.size) throw ZipFormatException("中央目录第 $index 条名字越界")
            // zip 规范里未置 UTF-8 标记的包是 CP437；这里按 UTF-8 解。
            // 兼容层只关心 ASCII 文件名（manifest.json / main.js / xiaoguo.json），
            // 中文名解不解得出来都不影响判定。
            val name = String(bytes, offset + 46, nameLen, Charsets.UTF_8)
            entries.add(
                Entry(
                    name = name,
                    size = size,
                    compressedSize = compressed,
                    method = method,
                    localHeaderOffset = localOffset,
                    isDir = name.endsWith("/"),
                ),
            )
            offset = nameEnd + extraLen + commentLen
        }
        return entries
    }

    /** 取一个文件的原始字节（按需解压，不全包解）。 */
    fun readEntry(bytes: ByteArray, entry: Entry): ByteArray {
        val offset = entry.localHeaderOffset
        if (offset + 30 > bytes.size || u32(bytes, offset) != SIG_LOCAL) {
            throw ZipFormatException("本地文件头损坏：${entry.name}")
        }
        val nameLen = u16(bytes, offset + 26)
        val extraLen = u16(bytes, offset + 28)
        val start = offset + 30 + nameLen + extraLen
        val end = start + entry.compressedSize
        if (end > bytes.size) throw ZipFormatException("文件数据越界：${entry.name}")
        return when (entry.method) {
            0 -> bytes.copyOfRange(start, end)
            8 -> inflate(bytes, start, end - start, entry)
            else -> throw ZipFormatException("不支持的压缩方式 ${entry.method}：${entry.name}")
        }
    }

    /** 按名字取文件（只认包根的同名文件）。 */
    fun readEntryByName(bytes: ByteArray, name: String, entries: List<Entry>? = null): ByteArray? {
        val list = entries ?: centralDirectory(bytes)
        val entry = list.firstOrNull { !it.isDir && it.name == name } ?: return null
        return readEntry(bytes, entry)
    }

    private fun inflate(bytes: ByteArray, offset: Int, length: Int, entry: Entry): ByteArray {
        // method=8 是 raw deflate（nowrap），没有 zlib 头。
        val inflater = Inflater(true)
        return try {
            inflater.setInput(bytes, offset, length)
            val chunk = ByteArray(8192)
            val out = java.io.ByteArrayOutputStream(entry.size.coerceAtLeast(64))
            while (!inflater.finished()) {
                val read = inflater.inflate(chunk)
                if (read == 0) {
                    // 输入吃完了却还没结束：数据被截断，中央目录声明的 size 也救不了。
                    if (inflater.needsInput() || inflater.needsDictionary()) break
                    continue
                }
                out.write(chunk, 0, read)
            }
            out.toByteArray()
        } catch (error: Exception) {
            throw ZipFormatException("解压失败 ${entry.name}：${error.message}")
        } finally {
            inflater.end()
        }
    }

    private fun findEocd(bytes: ByteArray): Int? {
        if (bytes.size < 22) return null
        val floor = (bytes.size - 22 - 0xFFFF).coerceAtLeast(0)
        var i = bytes.size - 22
        while (i >= floor) {
            if (u32(bytes, i) == SIG_EOCD) return i
            i--
        }
        return null
    }

    private fun u16(bytes: ByteArray, offset: Int): Int =
        (bytes[offset].toInt() and 0xFF) or ((bytes[offset + 1].toInt() and 0xFF) shl 8)

    private fun u32(bytes: ByteArray, offset: Int): Int =
        (bytes[offset].toInt() and 0xFF) or
            ((bytes[offset + 1].toInt() and 0xFF) shl 8) or
            ((bytes[offset + 2].toInt() and 0xFF) shl 16) or
            ((bytes[offset + 3].toInt() and 0xFF) shl 24)
}
