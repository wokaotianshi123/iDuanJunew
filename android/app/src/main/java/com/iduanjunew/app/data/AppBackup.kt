package com.iduanjunew.app.data

import android.content.Context
import android.util.Base64
import com.iduanjunew.app.IdjApp
import com.iduanjunew.app.core.cms.CMSCategory
import com.iduanjunew.app.core.cms.CMSSite
import com.iduanjunew.app.core.hls.HLSAdFilter
import com.iduanjunew.app.core.manga.MangaItem
import com.iduanjunew.app.core.novel.LegadoCookies
import com.iduanjunew.app.core.novel.LegadoLogin
import com.iduanjunew.app.core.novel.LegadoReplaceStore
import com.iduanjunew.app.core.novel.NovelCache
import com.iduanjunew.app.core.novel.NovelChapter
import com.iduanjunew.app.core.novel.NovelHit
import com.iduanjunew.app.core.plugin.DomainRule
import com.iduanjunew.app.core.plugin.PluginBundle
import com.iduanjunew.app.core.plugin.PluginSubscription
import com.iduanjunew.app.core.tg.TGChannel
import com.iduanjunew.app.core.tvbox.LenientJson
import com.iduanjunew.app.core.tvbox.TVBoxState
import com.iduanjunew.app.manga.MangaStore
import com.iduanjunew.app.music.LXDeclaredPlatform
import com.iduanjunew.app.music.LXMusicSourceConfig
import com.iduanjunew.app.music.MusicEntitlement
import com.iduanjunew.app.music.MusicFreePluginConfig
import com.iduanjunew.app.music.MusicFreeSubscription
import com.iduanjunew.app.music.MusicNASConfig
import com.iduanjunew.app.music.MusicPlaylist
import com.iduanjunew.app.music.MusicSourceKind
import com.iduanjunew.app.music.MusicSourcePref
import com.iduanjunew.app.music.MusicStore
import com.iduanjunew.app.music.MusicSyncMeta
import com.iduanjunew.app.music.MusicTrack
import com.iduanjunew.app.novel.NovelProgressStore
import com.iduanjunew.app.novel.NovelSyncBus
import com.iduanjunew.app.plugin.PluginStore
import com.iduanjunew.app.ui.home.BoardCache
import com.iduanjunew.app.ui.home.HomeCacheRevision
import com.iduanjunew.app.ui.home.HomeFingerprint
import com.iduanjunew.app.ui.home.HomeStateSnapshot
import com.iduanjunew.app.ui.home.PluginEditorialCache
import com.iduanjunew.app.ui.home.applyRestore
import com.iduanjunew.app.ui.home.homeRefreshGate
import com.iduanjunew.app.ui.home.toFingerprint
import com.iduanjunew.app.ui.profile.invalidateActorRanking
import com.iduanjunew.app.ui.search.clearSearchHotCache
import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.zip.Deflater
import java.util.zip.Inflater


/**
 * Full-fidelity local backup & smart-merge restore (`.idjbackup`).
 *
 * Binary framing (`IDJB\x01` + raw deflate RFC 1951) and JSON schema are 100% compatible with iOS `AppBackup.swift`,
 * including the `portable` cross-platform payload so iOS <-> Android WebDAV sync merges watch progress, favorites,
 * installed plugins, subscriptions, MacCMS sites, TVBox configs, Legado book sources, manga & TG channels seamlessly.
 */
object AppBackup {
    const val FILE_EXTENSION = "idjbackup"
    const val MAGIC_STRING = "idjbackup-v1"
    private val BINARY_HEADER = byteArrayOf(0x49, 0x44, 0x4A, 0x42, 0x01) // "IDJB" + v1

    data class RestoreSummary(
        val plugins: Int = 0,
        val cmsSites: Int = 0,
        val favorites: Int = 0,
        val history: Int = 0,
        val bookSources: Int = 0,
        val books: Int = 0,
        /** 本次真正从云端拉下来的观看进度（远端比本地新或本地没有），电视端「最近一次从云端合并」用它接着看。 */
        val pulled: List<WatchProgress> = emptyList(),
    ) {
        val toastText: String
            get() {
                val parts = ArrayList<String>()
                if (plugins > 0) parts += "插件 $plugins 个"
                if (cmsSites > 0) parts += "采集站 $cmsSites 个"
                if (favorites > 0) parts += "收藏 $favorites 部"
                if (history > 0) parts += "历史 $history 条"
                if (bookSources > 0) parts += "书源 $bookSources 个"
                if (books > 0) parts += "书籍 $books 本"
                return if (parts.isEmpty()) "已恢复备份设置" else "已恢复：" + parts.joinToString(" · ")
            }
    }

    /** Peer-platform (iOS) native blobs preserved across mixed-OS WebDAV two-way syncs. */
    data class RemoteCarryover(
        val defaultsPlistBase64: String? = null,
        val pluginsIndexBase64: String? = null,
        val extraNovelFiles: Map<String, String> = emptyMap(),
        val extraPluginFiles: Map<String, Map<String, String>> = emptyMap(),
    )

    fun extractCarryover(rawData: ByteArray): RemoteCarryover? = runCatching {
        val obj = JSONObject(String(decodeArchive(rawData), Charsets.UTF_8))
        val plist = obj.optString("defaultsPlistBase64", "").takeIf { it.isNotEmpty() }
        val pluginsIndex = obj.optString("pluginsIndexBase64", "").takeIf { it.isNotEmpty() }
        val extraNovels = LinkedHashMap<String, String>()
        obj.optJSONObject("novelFiles")?.let { nf ->
            nf.keys().forEach { k ->
                if (isSafeRelativePath(k) && k != "novel-local.txt" && !k.startsWith("android-books/")) {
                    val v = nf.optString(k, "")
                    if (v.isNotEmpty()) extraNovels[k] = v
                }
            }
        }
        val extraPlugins = LinkedHashMap<String, Map<String, String>>()
        obj.optJSONObject("pluginFiles")?.let { pf ->
            pf.keys().forEach { dir ->
                if (!isSafeSingleName(dir)) return@forEach
                val filesObj = pf.optJSONObject(dir) ?: return@forEach
                val fileMap = LinkedHashMap<String, String>()
                filesObj.keys().forEach { name ->
                    if (isSafeSingleName(name)) {
                        val v = filesObj.optString(name, "")
                        if (v.isNotEmpty()) fileMap[name] = v
                    }
                }
                if (fileMap.isNotEmpty()) extraPlugins[dir] = fileMap
            }
        }
        RemoteCarryover(
            defaultsPlistBase64 = plist,
            pluginsIndexBase64 = pluginsIndex,
            extraNovelFiles = extraNovels,
            extraPluginFiles = extraPlugins,
        )
    }.getOrNull()

    internal val gson = Gson()

    class BackupException(message: String) : Exception(message)

    fun isBackupData(data: ByteArray): Boolean {
        if (data.size >= BINARY_HEADER.size && BINARY_HEADER.indices.all { data[it] == BINARY_HEADER[it] }) return true
        if (data.isNotEmpty() && data[0] == '{'.code.toByte()) {
            val head = String(data, 0, minOf(data.size, 320), Charsets.UTF_8)
            return head.contains("\"$MAGIC_STRING\"")
        }
        return false
    }

    internal val BACKUP_PREFS = listOf("idj", "library", "novel", "danmaku", "player", "stv_music_fx_v1", "idj_player_prefs")

    suspend fun createBackupData(ctx: Context, preserving: RemoteCarryover? = null): ByteArray {
        val root = createBackupJson(ctx, preserving)
        return withContext(Dispatchers.IO) { encodeArchive(root.toString().toByteArray(Charsets.UTF_8)) }
    }

    internal suspend fun createBackupJson(
        ctx: Context,
        preserving: RemoteCarryover? = null,
        excludeSyncV2LargeFiles: Boolean = false,
        forDocOnly: Boolean = false,
    ): JSONObject = createBackupJsonImpl(ctx, preserving, excludeSyncV2LargeFiles, forDocOnly)

    suspend fun restore(ctx: Context, rawData: ByteArray): RestoreSummary {
        val parsed = withContext(Dispatchers.IO) { parseArchive(rawData) }
        return restore(ctx, parsed)
    }

    internal fun parseArchive(rawData: ByteArray): JSONObject {
        if (!isBackupData(rawData)) throw BackupException("不是有效的 i短剧 备份文件（.idjbackup）")
        val obj = runCatching { JSONObject(String(decodeArchive(rawData), Charsets.UTF_8)) }.getOrNull()
            ?: throw BackupException("备份文件已损坏或版本不受支持")
        if (obj.optString("magic") != MAGIC_STRING) throw BackupException("不是有效的 i短剧 备份文件（.idjbackup）")
        return obj
    }

    internal suspend fun restore(ctx: Context, parsed: JSONObject): RestoreSummary =
        restoreImpl(ctx, parsed)

    // ── Compression & Wire Framing (100% compatible with Apple NSData .zlib = raw deflate) ─────────────

    internal fun encodeArchive(jsonBytes: ByteArray): ByteArray {
        val deflater = Deflater(Deflater.DEFAULT_COMPRESSION, true) // nowrap = true -> RFC 1951 raw deflate (matches iOS)
        return try {
            deflater.setInput(jsonBytes)
            deflater.finish()
            val out = ByteArrayOutputStream(jsonBytes.size / 2 + 16)
            out.write(BINARY_HEADER)
            val buf = ByteArray(8192)
            while (!deflater.finished()) {
                val n = deflater.deflate(buf)
                if (n <= 0) break
                out.write(buf, 0, n)
            }
            out.toByteArray()
        } catch (_: Exception) {
            jsonBytes
        } finally {
            deflater.end()
        }
    }

    internal fun decodeArchive(raw: ByteArray): ByteArray {
        if (raw.size >= BINARY_HEADER.size && BINARY_HEADER.indices.all { raw[it] == BINARY_HEADER[it] }) {
            val payload = raw.copyOfRange(BINARY_HEADER.size, raw.size)
            // First try raw deflate (nowrap = true, iOS NSData .zlib), then fallback to standard zlib header.
            return inflate(payload, nowrap = true) ?: inflate(payload, nowrap = false)
                ?: throw BackupException("备份文件已损坏或版本不受支持")
        }
        return raw
    }

    private fun inflate(payload: ByteArray, nowrap: Boolean): ByteArray? {
        val inflater = Inflater(nowrap)
        return try {
            inflater.setInput(payload)
            val out = ByteArrayOutputStream(payload.size * 2)
            val buf = ByteArray(8192)
            while (!inflater.finished()) {
                val n = inflater.inflate(buf)
                if (n <= 0) {
                    if (inflater.needsInput() || inflater.needsDictionary()) break
                } else {
                    out.write(buf, 0, n)
                }
                if (out.size() > (96 shl 20)) return null
            }
            val bytes = out.toByteArray()
            bytes.takeIf { it.isNotEmpty() && it[0] == '{'.code.toByte() }
        } catch (_: Exception) {
            null
        } finally {
            inflater.end()
        }
    }

    internal fun b64(bytes: ByteArray): String = Base64.encodeToString(bytes, Base64.NO_WRAP)
    internal fun unb64(s: String): ByteArray = Base64.decode(s, Base64.DEFAULT)

    internal fun writeAtomic(dest: File, bytes: ByteArray) {
        dest.parentFile?.mkdirs()
        val tmp = File(dest.path + ".tmp")
        tmp.writeBytes(bytes)
        if (!tmp.renameTo(dest)) { dest.delete(); tmp.renameTo(dest) }
    }

    internal fun isSafeSingleName(name: String): Boolean =
        name.isNotEmpty() && name != "." && name != ".." && !name.contains('/') && !name.contains('\\') && !name.contains('\u0000')

    internal fun isSafeRelativePath(rel: String): Boolean {
        val parts = rel.split('/')
        return parts.isNotEmpty() && parts.all { isSafeSingleName(it) }
    }
}
