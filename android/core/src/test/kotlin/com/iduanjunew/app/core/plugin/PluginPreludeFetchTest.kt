package com.iduanjunew.app.core.plugin

import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * `PluginGlue.PRELUDE` 必须给 JS 沙箱提供 `fetch`。
 *
 * CatPawOpen / TVBox 方言的源普遍直接写 `await fetch(url, {headers, method, body})`，
 * 而 idj1 原生只有 `host.http.request`。PRELUDE 缺这个 shim 时，凡是这么写的源
 * （官方免费短剧、国产剧网、红果显季…）在第一次联网就 `ReferenceError: fetch is not defined`，
 * 症状是「导入成功、分类能显示（写死的静态数组），但列表 / 详情 / 取流全空」。
 *
 * 这里只做静态断言：PRELUDE 字符串里必须存在这些成员。真正的执行验证在
 * `scripts/` 下的 Node 脚本里（JVM 侧没有 JS 引擎）。
 */
class PluginPreludeFetchTest {

    private val prelude = PluginGlue.PRELUDE

    @Test
    fun preludeDefinesGlobalFetch() {
        assertTrue("PRELUDE 没有注入 globalThis.fetch", prelude.contains("globalThis.fetch = async function"))
    }

    @Test
    fun fetchMapsToHostHttpRequest() {
        assertTrue("fetch 没有走 host 的 http.request 通道", prelude.contains("call('http.request'"))
    }

    @Test
    fun fetchResponseExposesHeadersGet() {
        // 官方源用 `response.headers.get('content-type')` 做 HEAD 健康检查；
        // 缺 get() 会误判 MEDIA_TYPE_INVALID，把好地址当成坏地址。
        assertTrue("响应对象缺 headers.get()", prelude.contains("const resHeaders"))
        assertTrue("headers.get 未实现", prelude.contains("get: (n) =>"))
    }

    @Test
    fun fetchSupportsHeadMethod() {
        // method 必须原样透传（大写），HEAD 不能被吞成 GET
        assertTrue("method 没有透传", prelude.contains("String(i.method"))
        assertTrue("method 未转大写", prelude.contains(".toUpperCase()"))
    }

    @Test
    fun fetchResponseExposesTextJsonAndBody() {
        assertTrue("缺 text()", prelude.contains("text: async () => decode()"))
        assertTrue("缺 json()", prelude.contains("json: async () => JSON.parse(decode())"))
        // 部分源读 res.body（字符串）
        assertTrue("缺 body getter", prelude.contains("'body'"))
    }
}
