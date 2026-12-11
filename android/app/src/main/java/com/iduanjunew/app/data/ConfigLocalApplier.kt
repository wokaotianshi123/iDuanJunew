package com.iduanjunew.app.data

import android.content.Context
import com.iduanjunew.app.IdjApp
import com.iduanjunew.app.core.cms.CMSSite
import com.iduanjunew.app.core.plugin.PluginSubscription
import com.iduanjunew.app.core.sync.SyncDocument
import com.iduanjunew.app.core.tg.TGChannel
import com.iduanjunew.app.core.tg.TGRule
import com.iduanjunew.app.plugin.PluginStore
import com.iduanjunew.app.tg.TGStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

/**
 * 恢复 R' 之前把本机对齐到合并结果 M（规格「删除本机存在但 M 里没有的条目和键」）：
 * - 原生设置：删掉 M 里没有的键；
 * - 存在原生设置里的集合（采集站、订阅、TG 频道与规则、书源）：直接写成 M，恢复时的并集合并就不会把删掉的加回来；
 * - 插件、TVBox 仓库与仓库源：通过各自的 store 删除 M 里没有的条目。
 */
internal object ConfigLocalApplier {

    private class PrefsCollection(val prefsKey: String, val spec: CollectionSpec, val normalize: (JSONObject) -> JSONObject?)

    /** 写入前用各自的模型过一遍，保证 store 读得回来（一条坏数据会让 store 丢掉其后的全部条目）。 */
    private val prefsCollections = listOf(
        PrefsCollection(CMSStore.KEY, ConfigSyncNames.CMS_SITES) { item ->
            CMSSite.fromJSON(item).takeIf { it.key.isNotEmpty() && it.api.isNotEmpty() }?.toJSON()
        },
        PrefsCollection(PluginStore.SUBS, ConfigSyncNames.SUBSCRIPTIONS) { item ->
            runCatching { PluginSubscription.fromJSON(item) }.getOrNull()?.takeIf { it.url.isNotEmpty() }?.toJSON()
        },
        PrefsCollection(TGStore.KEY, ConfigSyncNames.TG_CHANNELS) { item ->
            val channel = TGChannel.fromJSON(item)
            TGChannel.normalize(channel.username)?.let { channel.copy(username = it).toJSON() }
        },
        PrefsCollection(TGStore.RULES, ConfigSyncNames.TG_RULES) { item ->
            runCatching { TGRule.fromJSON(item) }.getOrNull()?.toJSON()
        },
    )

    suspend fun apply(ctx: Context, local: SyncDocument, merged: SyncDocument) {
        val app = IdjApp.instance
        withContext(Dispatchers.IO) {
            removeNativeKeys(ctx, local, merged)
            writePrefsCollections(ctx, local, merged)
            writeLegadoSources(ctx, local, merged)
            removedIds(local, merged, ConfigSyncNames.PLUGIN_BUNDLES).forEach { app.plugins.remove(it) }
        }
        withContext(Dispatchers.Main.immediate) {
            removedIds(local, merged, ConfigSyncNames.TVBOX_REPOS).forEach { app.tvbox.remove(it) }
            removedIds(local, merged, ConfigSyncNames.TVBOX_DEPOTS).forEach { app.tvbox.removeDepot(it) }
        }
    }

    private fun removedIds(local: SyncDocument, merged: SyncDocument, spec: CollectionSpec): Set<String> =
        local.collections[spec.name]?.keys.orEmpty() - merged.collections[spec.name]?.keys.orEmpty()

    private fun removeNativeKeys(ctx: Context, local: SyncDocument, merged: SyncDocument) {
        for (prefName in AppBackup.BACKUP_PREFS) {
            val group = ConfigSyncNames.nativeGroup(prefName)
            val stale = local.groups[group]?.values?.keys.orEmpty() - merged.groups[group]?.values?.keys.orEmpty()
            if (stale.isEmpty()) continue
            val editor = ctx.getSharedPreferences(prefName, Context.MODE_PRIVATE).edit()
            stale.forEach { editor.remove(it) }
            editor.commit()
        }
    }

    private fun writePrefsCollections(ctx: Context, local: SyncDocument, merged: SyncDocument) {
        val changed = prefsCollections.filter { local.collections[it.spec.name] != merged.collections[it.spec.name] }
        if (changed.isEmpty()) return
        val editor = ctx.getSharedPreferences(SyncPrefKeys.PREFS_IDJ, Context.MODE_PRIVATE).edit()
        changed.forEach { target ->
            val items = ConfigDocWriter.toArray(merged.collections[target.spec.name])
            val normalized = JSONArray()
            for (index in 0 until items.length()) items.optJSONObject(index)?.let(target.normalize)?.let { normalized.put(it) }
            editor.putString(target.prefsKey, normalized.toString())
        }
        editor.commit()
    }

    private fun writeLegadoSources(ctx: Context, local: SyncDocument, merged: SyncDocument) {
        val name = ConfigSyncNames.LEGADO_SOURCES.name
        if (local.collections[name] == merged.collections[name]) return
        val sources = ConfigDocWriter.toArray(merged.collections[name]).toString()
        ctx.getSharedPreferences(NOVEL_PREFS, Context.MODE_PRIVATE).edit().putString(LEGADO_SOURCES_KEY, sources).commit()
    }

    private const val NOVEL_PREFS = "novel"
    private const val LEGADO_SOURCES_KEY = "sources"
}
