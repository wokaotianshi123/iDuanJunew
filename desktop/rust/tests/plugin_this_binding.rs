use idj_core::state::CoreEngine;
use serde_json::json;

/// 插件方法必须保持 `this` 绑定到导出的插件对象。
///
/// 多多红果这类源会在 `home()` 里调用 `this.category(...)` 复用自身方法；
/// 宿主若用 `fn(arg)` 直接调用，strict 模式下 `this` 是 undefined，
/// 脚本一进来就抛 `cannot read property of undefined`，用户看到的是
/// 「打开源就报错、分类和列表都不加载」。
#[test]
fn plugin_methods_keep_this_bound_to_export_object() {
    let tmp = std::env::temp_dir().join(format!(
        "idj_this_{}",
        uuid::Uuid::new_v4().simple()
    ));
    let eng = CoreEngine::init(tmp.clone()).unwrap();
    let archive = json!({
        "manifest": {
            "schema": 1,
            "id": "com.test.this-binding",
            "name": "this 绑定测试源",
            "version": "1.0.0",
            "author": { "name": "QA" },
            "type": "shortdrama",
            "adult": false,
            "minAppVersion": "1.5",
            "entry": "main.js",
            "permissions": { "http": ["example.com"], "storage": true },
            "capabilities": ["home", "category", "detail", "play"]
        },
        "files": {
            "main.js": r#"
                export default {
                  async category() {
                    return { items: [{ id: 'x', title: '来自 category' }], hasMore: false };
                  },
                  async home() {
                    const page = await this.category();
                    return { categories: [{ id: 'all', name: '全部' }], items: page.items };
                  },
                  async detail() {
                    return { title: '测试', lines: [{ name: '默认', episodes: [{ id: 'e1', name: '第1集' }] }] };
                  },
                  async play() {
                    return { streams: [{ url: 'https://example.com/v.mp4' }] };
                  }
                };
            "#
        }
    });
    let install = eng.invoke("plugin.install_text", json!({ "text": archive.to_string() }));
    assert!(install.ok, "install failed: {:?}", install.error);

    let home = eng.invoke("plugin.home", json!({ "pluginId": "com.test.this-binding" }));
    assert!(home.ok, "home failed: {:?}", home.error);
    let data = home.data.unwrap();
    assert_eq!(data["items"][0]["title"], "来自 category");

    let _ = std::fs::remove_dir_all(&tmp);
}
