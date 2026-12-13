package com.iduanjunew.app.plugin

import android.content.Context
import com.iduanjunew.app.core.compat.CompatExec
import com.iduanjunew.app.core.compat.PluginError
import org.json.JSONObject

/**
 * 不带内嵌 Python（`-Pidj.python` 未开启）时的占位实现。
 *
 * 关键：`pyAvailable = false` 必须如实上报，宿主据此给出「本版本未包含 Python 运行时」
 * 的明确错误，而不是让 py 源静默返回空列表。XBPQ 规则引擎不依赖 Python，仍然可用
 * （由 [xbpqExec] 注入）。
 */
class CompatPyExec(context: Context, private val xbpqExec: CompatExec? = null) : CompatExec {

    private val app: Context = context.applicationContext

    override val pyAvailable: Boolean = false

    override val xbpqAvailable: Boolean
        get() = xbpqExec?.xbpqAvailable ?: false

    override fun pyCall(path: String, request: JSONObject, hostCall: ((String, String) -> String)?): Any? =
        throw PluginError("E_PY_UNSUPPORTED", "本版本未包含 Python 运行时（未开启 idj.python），py 源无法执行")

    override fun xbpq(rule: String, name: String, payload: JSONObject): Any? {
        val exec = xbpqExec ?: throw PluginError("E_XBPQ_UNSUPPORTED", "本版本未包含 XBPQ 规则引擎")
        return exec.xbpq(rule, name, payload)
    }
}
