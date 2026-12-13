package com.iduanjunew.app.plugin

import android.content.Context
import com.chaquo.python.Python
import com.chaquo.python.android.AndroidPlatform
import com.iduanjunew.app.core.compat.CompatExec
import com.iduanjunew.app.core.compat.PluginError
import org.json.JSONObject
import org.json.JSONTokener

/**
 * 带内嵌 CPython（`-Pidj.python=true`）时的 py 兼容源执行器。
 *
 * 与桌面端同构：`shared/py-host/idj_py_host.py` 负责 Spider 装载与动作分发，
 * `android/app/src/python/py/idj_compat_py.py` 负责把宿主回调接到 [HostBridge]，
 * 这里只做 Chaquopy 调用与结果/错误翻译。
 *
 * 必须同步：调用方（PluginHost）在插件工作线程上直接等结果，Python 侧也一样。
 */
class CompatPyExec(context: Context, private val xbpqExec: CompatExec? = null) : CompatExec {

    private val app = context.applicationContext

    private val module by lazy {
        if (!Python.isStarted()) Python.start(AndroidPlatform(app))
        Python.getInstance().getModule("idj_compat_py")
    }

    private val bridge = HostBridge()

    override val pyAvailable: Boolean
        get() = runCatching { module.callAttr("available").toBoolean() }.getOrDefault(false)

    override val xbpqAvailable: Boolean
        get() = xbpqExec?.xbpqAvailable ?: false

    override fun pyCall(path: String, request: JSONObject, hostCall: ((String, String) -> String)?): Any? {
        val m = module
        bridge.handler = hostCall
        try {
            // bind + call 串行化：Python 只有一个 GIL，宿主回调也挂在同一实例上。
            synchronized(bridge) {
                m.callAttr("bind", bridge)
                val raw = m.callAttr("call", path, request.toString()).toString()
                val reply = JSONTokener(raw).nextValue() as? JSONObject
                    ?: throw PluginError("E_PY", "py 宿主返回了无效结果")
                if (!reply.optBoolean("ok")) {
                    throw PluginError("E_PY", reply.optString("error", "py 源执行失败"))
                }
                return reply.opt("data")
            }
        } catch (e: PluginError) {
            throw e
        } catch (e: Exception) {
            // Chaquopy 把 Python 异常包成 PyException，消息里带 traceback 首行。
            throw PluginError("E_PY", e.message?.lineSequence()?.firstOrNull()?.take(200) ?: "py 源执行失败")
        } finally {
            bridge.handler = null
        }
    }

    override fun xbpq(rule: String, name: String, payload: JSONObject): Any? {
        val exec = xbpqExec ?: throw PluginError("E_XBPQ_UNSUPPORTED", "本版本未包含 XBPQ 规则引擎")
        return exec.xbpq(rule, name, payload)
    }

    /** Python 侧 `_idj_http` / `Crypto` shim 的回调入口（Chaquopy 直接调这个对象的方法）。 */
    class HostBridge {
        @Volatile
        var handler: ((String, String) -> String)? = null

        @Suppress("unused") // 由 Python 调用
        fun call(name: String, argsJson: String): String =
            handler?.invoke(name, argsJson)
                ?: "{\"ok\":false,\"error\":\"宿主未就绪\"}"
    }
}
