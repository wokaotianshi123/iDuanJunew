package com.iduanjunew.app.core.compat

import org.json.JSONObject

/**
 * 兼容层执行器的宿主侧入口。core 不依赖具体运行时（Android 是 Chaquopy + 规则引擎，
 * iOS 是 CPython + 规则引擎），由 app 层注入。
 *
 * 两个方法都必须**同步返回**（宿主在校验线程上调用），成功返回 JSON 值
 * （[JSONObject]/[org.json.JSONArray]/String/Number/Boolean），失败抛 [PluginError]。
 */
interface CompatExec {

    /**
     * `host.compat.pyCall({path, request})`：在 py 源脚本里调 `categories/catalog/detail/resolve`。
     *
     * [hostCall] 是 py 源反向调用宿主的通道（`_idj_http` / `Crypto` shim 的
     * `call("http"|"inflate"|"cipher"|"hash"|"rsa", …)`）。桌面端由 `py_host_exec`
     * 提供；这里由调用方（PluginHost）注入，返回 `{"ok":true,"data":…}` /
     * `{"ok":false,"error":…}` 的 JSON 文本。为 null 时执行器只能走本地直连，
     * 仅用于单元测试。
     */
    fun pyCall(path: String, request: JSONObject, hostCall: ((String, String) -> String)? = null): Any?

    /**
     * `host.compat.xbpq({path,name,rule,action,…})`：用 XBPQ 规则引擎执行
     * `categories/catalog/detail/resolve`。`payload` 里已含 `action` 与各动作参数。
     *
     * Android 的实际执行者是 [XbpqEngine]（Kotlin 原生移植，**不依赖 Python**），
     * 由 [com.iduanjunew.app.core.plugin.PluginHost] 直接持有并把 `host.compat.xbpq`
     * 路由过去；实现方仍保留这个方法，是为了端上执行器契约一致（iOS 侧同名协议）。
     */
    fun xbpq(rule: String, name: String, payload: JSONObject): Any?

    /** py 运行时是否可用（决定 `host.has('compat.py')`，缺运行时必须显式报错而不是静默空列表）。 */
    val pyAvailable: Boolean

    /** XBPQ 规则引擎是否可用。 */
    val xbpqAvailable: Boolean
}
