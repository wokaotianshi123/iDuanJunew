package com.iduanjunew.app.core.compat

import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 与 Dart 参考实现对拍：读 `docs/guoapp-compat/fixtures/detect_golden.json`，
 * 逐字段比 carrier / kind / name / ids / entries / score / reason。
 *
 * 这条路不依赖任何网络与模拟器，`./gradlew :core:test` 即可跑。golden 由
 * `dart prototypes/guoapp-compat/dart/bin/compat_golden.dart` 生成，别手改。
 */
class CompatDetectTest {

    @Test
    fun goldenCasesMatchDartReference() {
        val fixtures = fixturesDir()
        val golden = JSONObject(File(fixtures, "detect_golden.json").readText())
        val cases = golden.getJSONArray("cases")
        assertTrue("golden 用例为空", cases.length() > 0)

        val failures = ArrayList<String>()
        var checks = 0

        for (index in 0 until cases.length()) {
            val case = cases.getJSONObject(index)
            val id = case.optString("id")
            val input = case.getJSONObject("input")
            val fileName = input.optString("fileName")
            val result = when (input.optString("kind")) {
                "text" -> CompatDetect.detectText(input.optString("text"), fileName)
                "file" -> {
                    val file = File(fixtures, input.getString("path"))
                    val bytes = file.readBytes()
                    if (CompatZip.isZip(bytes)) {
                        CompatDetect.detectBytes(bytes, fileName)
                    } else {
                        CompatDetect.detectText(bytes.toString(Charsets.UTF_8), fileName)
                    }
                }
                else -> throw AssertionError("$id: 未知输入类型")
            }
            val expect = case.getJSONObject("expect")
            fun check(field: String, actual: String, expected: String) {
                checks++
                if (actual != expected) failures.add("$id · $field：实际 $actual，期望 $expected")
            }
            check("carrier", result.carrier.code, expect.optString("carrier"))
            check("kind", result.kind.code, expect.optString("kind"))
            check("name", result.name, expect.optString("name"))
            val expectedIds = expect.optJSONArray("ids")
            val idsText = (0 until (expectedIds?.length() ?: 0))
                .joinToString(",") { expectedIds!!.optString(it) }
            check("ids", result.sourceIds.joinToString(","), idsText)
            check("entries", result.entries.toString(), expect.optInt("entries").toString())
            check("score", result.score.toString(), expect.optInt("score").toString())
            check("reason", result.reason, expect.optString("reason"))
        }

        assertTrue(
            "${failures.size} / $checks 项不一致：\n" + failures.joinToString("\n"),
            failures.isEmpty(),
        )
        println("compat golden：$checks 项断言全绿（${cases.length()} 条用例）")
    }

    /** 从模块目录往上找仓库根（`android/core` → 仓库根要退两级）。 */
    private fun fixturesDir(): File {
        var dir: File? = File(System.getProperty("user.dir")).absoluteFile
        while (dir != null) {
            val candidate = File(dir, "docs/guoapp-compat/fixtures")
            if (candidate.isDirectory) return candidate
            dir = dir.parentFile
        }
        throw AssertionError("找不到 docs/guoapp-compat/fixtures，user.dir=${System.getProperty("user.dir")}")
    }
}
