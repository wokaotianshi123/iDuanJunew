package com.iduanjunew.app.core.compat

import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 资源装载回归守卫。
 *
 * 历史事故：`core/build.gradle.kts` 里为了挂 `shared/compat-js` 用了
 * `resources.include(...)`（模式是 `compat-js` 前缀通配）。`include` 是**全局过滤器**，会把
 * `src/main/resources` 下的 `novel-prelude.js`、`medusa_tables.bin` 一起滤掉，
 * 表现是小说脚本大面积 `NullPointerException`（`NovelScript.prelude` 取不到资源），
 * 而编译与打包都完全正常 —— 只有跑测试才会暴露。
 *
 * 这里把「三类资源同时在 classpath 上」钉成断言：谁再动 resources 配置，先炸这里。
 */
class CompatResourcesTest {

    private fun resource(path: String): java.io.InputStream? =
        CompatResourcesTest::class.java.getResourceAsStream(path)

    @Test
    fun sharedCompatJsIsOnClasspath() {
        // CompatRuntime 按 `/compat-js/<name>` 读，目录名不能丢
        for (name in listOf("catpaw_prelude.js", "catpaw_tail.js")) {
            val stream = resource("/compat-js/$name")
            assertNotNull("共享 JS 模板缺失：/compat-js/$name（core 的 resources 没挂 shared/compat-js）", stream)
            val size = stream!!.use { it.readBytes().size }
            assertTrue("/compat-js/$name 内容为空", size > 0)
        }
    }

    @Test
    fun coreOwnResourcesSurviveCompatJsWiring() {
        // 这两个是 include 过滤器会顺手滤掉的老资源，必须仍在
        assertNotNull("novel-prelude.js 丢失（resources.include 全局过滤的典型症状）", resource("/novel-prelude.js"))
        assertNotNull("medusa_tables.bin 丢失（同上）", resource("/medusa_tables.bin"))
    }
}
