import XCTest
@testable import STV

/// 与 Dart 参考实现对拍：读 `docs/guoapp-compat/fixtures/detect_golden.json`，
/// 逐字段比 carrier / kind / name / ids / entries / score / reason。
///
/// golden 由 `dart prototypes/guoapp-compat/dart/bin/compat_golden.dart` 生成，别手改。
/// 跑法：`xcodebuild test -scheme STV -only-testing:STVTests/CompatDetectTests`
final class CompatDetectTests: XCTestCase {

    func testGoldenCasesMatchDartReference() throws {
        let fixtures = try Self.fixturesDir()
        let goldenURL = fixtures.appendingPathComponent("detect_golden.json")
        let data = try Data(contentsOf: goldenURL)
        let golden = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let cases = try XCTUnwrap(golden["cases"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty, "golden 用例为空")

        var failures: [String] = []
        var checks = 0

        for testCase in cases {
            let id = testCase["id"] as? String ?? "<无 id>"
            let input = try XCTUnwrap(testCase["input"] as? [String: Any])
            let fileName = input["fileName"] as? String ?? ""
            let result: DetectResult
            switch input["kind"] as? String {
            case "text":
                result = CompatDetect.detectText(input["text"] as? String ?? "", fileName: fileName)
            case "file":
                let path = try XCTUnwrap(input["path"] as? String)
                let bytes = [UInt8](try Data(contentsOf: fixtures.appendingPathComponent(path)))
                result = CompatZip.isZip(bytes)
                    ? CompatDetect.detectBytes(bytes, fileName: fileName)
                    : CompatDetect.detectText(String(decoding: bytes, as: UTF8.self), fileName: fileName)
            default:
                XCTFail("\(id): 未知输入类型")
                continue
            }
            let expect = try XCTUnwrap(testCase["expect"] as? [String: Any])
            func check(_ field: String, _ actual: String, _ expected: String) {
                checks += 1
                if actual != expected { failures.append("\(id) · \(field)：实际 \(actual)，期望 \(expected)") }
            }
            check("carrier", result.carrier.code, expect["carrier"] as? String ?? "")
            check("kind", result.kind.code, expect["kind"] as? String ?? "")
            check("name", result.name, expect["name"] as? String ?? "")
            let expectedIds = (expect["ids"] as? [String] ?? []).joined(separator: ",")
            check("ids", result.sourceIds.joined(separator: ","), expectedIds)
            check("entries", String(result.entries), String(expect["entries"] as? Int ?? 0))
            check("score", String(result.score), String(expect["score"] as? Int ?? 0))
            check("reason", result.reason, expect["reason"] as? String ?? "")
        }

        XCTAssertTrue(failures.isEmpty, "\(failures.count) / \(checks) 项不一致：\n" + failures.joined(separator: "\n"))
        print("compat golden：\(checks) 项断言全绿（\(cases.count) 条用例）")
    }

    /// 从本文件位置往上找仓库根，避免依赖 bundle 资源与 working directory。
    private static func fixturesDir() throws -> URL {
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while url.path != "/" {
            let candidate = url.appendingPathComponent("docs/guoapp-compat/fixtures")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            url = url.deletingLastPathComponent()
        }
        throw XCTSkip("找不到 docs/guoapp-compat/fixtures")
    }
}
