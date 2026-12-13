use scraper::{Html, Selector};
use std::collections::HashMap;

fn is_full_document(html: &str) -> bool {
    let head: String = html.trim_start().chars().take(256).collect();
    let low = head.to_ascii_lowercase();
    low.starts_with("<!doctype")
        || low.starts_with("<html")
        || low.contains("<html ")
        || low.contains("<html>")
}

/// HTML5 fragment parsing drops bare table tags (`<tr>`, `<td>`, `<th>`, `<tbody>`, etc.) unless
/// wrapped in their required table parent context. Returns `(wrapped_html, depth_to_target_element)`.
fn wrap_table_fragment(src: &str) -> Option<(String, usize)> {
    let t = src.trim_start();
    if !t.starts_with('<') {
        return None;
    }
    let tag: String = t[1..]
        .chars()
        .take_while(|c| c.is_ascii_alphanumeric())
        .collect::<String>()
        .to_ascii_lowercase();
    match tag.as_str() {
        "tr" => Some((format!("<table><tbody>{}</tbody></table>", src), 2)),
        "td" | "th" => Some((format!("<table><tbody><tr>{}</tr></tbody></table>", src), 3)),
        "tbody" | "thead" | "tfoot" | "caption" | "colgroup" => Some((format!("<table>{}</table>", src), 1)),
        "col" => Some((format!("<table><colgroup>{}</colgroup></table>", src), 2)),
        _ => None,
    }
}

fn descend_first_element<'a>(
    mut el: scraper::ElementRef<'a>,
    depth: usize,
) -> Option<scraper::ElementRef<'a>> {
    for _ in 0..depth {
        let mut next = None;
        for child in el.children() {
            if let Some(child_el) = scraper::ElementRef::wrap(child) {
                next = Some(child_el);
                break;
            }
        }
        el = next?;
    }
    Some(el)
}

/// Per-call HTML DOM handle table backing `host.html.parse` / `select` / `text` / `attr`.
#[derive(Default)]
pub struct HtmlSession {
    next_id: i64,
    nodes: HashMap<i64, String>,
}

impl HtmlSession {
    pub fn reset(&mut self) {
        self.next_id = 0;
        self.nodes.clear();
    }

    pub fn parse(&mut self, html: &str) -> i64 {
        self.next_id += 1;
        let id = self.next_id;
        // Canonicalize parsed HTML using html5ever so child `el.html()` strings match substrings of root `outerHtml()`.
        let canonical = if is_full_document(html) {
            Html::parse_document(html).html()
        } else if let Some((wrapped, depth)) = wrap_table_fragment(html) {
            let doc = Html::parse_fragment(&wrapped);
            descend_first_element(doc.root_element(), depth + 1)
                .map(|el| el.html())
                .unwrap_or_else(|| html.to_string())
        } else {
            let frag = Html::parse_fragment(html).root_element().inner_html();
            if frag.is_empty() && !html.trim().is_empty() {
                html.to_string()
            } else {
                frag
            }
        };
        self.nodes.insert(id, canonical);
        id
    }

    pub fn select(&mut self, id: i64, query: &str, first: bool) -> Result<Vec<i64>, String> {
        let Some(src) = self.nodes.get(&id).cloned() else {
            return Ok(Vec::new());
        };
        let selector = Selector::parse(query).map_err(|_| format!("CSS 选择器无效：{}", query))?;
        let mut out = Vec::new();
        if is_full_document(&src) {
            let doc = Html::parse_document(&src);
            for el in doc.select(&selector) {
                self.next_id += 1;
                let nid = self.next_id;
                self.nodes.insert(nid, el.html());
                out.push(nid);
                if first {
                    break;
                }
            }
        } else if let Some((wrapped, depth)) = wrap_table_fragment(&src) {
            let doc = Html::parse_fragment(&wrapped);
            if let Some(root_el) = descend_first_element(doc.root_element(), depth + 1) {
                if selector.matches(&root_el) {
                    self.next_id += 1;
                    let nid = self.next_id;
                    self.nodes.insert(nid, root_el.html());
                    out.push(nid);
                    if first {
                        return Ok(out);
                    }
                }
                for el in root_el.select(&selector) {
                    self.next_id += 1;
                    let nid = self.next_id;
                    self.nodes.insert(nid, el.html());
                    out.push(nid);
                    if first {
                        break;
                    }
                }
            }
        } else {
            let doc = Html::parse_fragment(&src);
            for el in doc.select(&selector) {
                self.next_id += 1;
                let nid = self.next_id;
                self.nodes.insert(nid, el.html());
                out.push(nid);
                if first {
                    break;
                }
            }
        }
        Ok(out)
    }

    pub fn text(&self, id: i64) -> String {
        let Some(src) = self.nodes.get(&id) else {
            return String::new();
        };
        if let Some((wrapped, depth)) = wrap_table_fragment(src) {
            let doc = Html::parse_fragment(&wrapped);
            if let Some(el) = descend_first_element(doc.root_element(), depth + 1) {
                return el.text().collect::<Vec<_>>().join("").trim().to_string();
            }
        }
        let doc = Html::parse_fragment(src);
        doc.root_element()
            .text()
            .collect::<Vec<_>>()
            .join("")
            .trim()
            .to_string()
    }

    pub fn html(&self, id: i64, outer: bool) -> String {
        let Some(src) = self.nodes.get(&id) else {
            return String::new();
        };
        if outer {
            return src.clone();
        }
        if let Some((wrapped, depth)) = wrap_table_fragment(src) {
            let doc = Html::parse_fragment(&wrapped);
            if let Some(el) = descend_first_element(doc.root_element(), depth + 1) {
                return el.inner_html();
            }
        }
        let doc = Html::parse_fragment(src);
        if let Some(child) = doc.root_element().first_child() {
            if let Some(el) = scraper::ElementRef::wrap(child) {
                return el.inner_html();
            }
        }
        src.clone()
    }

    pub fn attr(&self, id: i64, name: &str) -> Option<String> {
        let src = self.nodes.get(&id)?;
        if let Some((wrapped, depth)) = wrap_table_fragment(src) {
            let doc = Html::parse_fragment(&wrapped);
            if let Some(el) = descend_first_element(doc.root_element(), depth + 1) {
                return el.value().attr(name).map(|v| v.to_string());
            }
        }
        let doc = Html::parse_fragment(src);
        if let Some(child) = doc.root_element().first_child() {
            if let Some(el) = scraper::ElementRef::wrap(child) {
                return el.value().attr(name).map(|v| v.to_string());
            }
        }
        None
    }
}

/// 小果模块方言 `host.parseHtml(text)` 的返回值：整棵 DOM 树。
///
/// 形状必须和 guoappxp 侧车一致（`native/core/module_host.go` 的 `jsHTMLNode`）：
///
/// ```json
/// { "tag": "a", "attrs": { "href": "/v/x.html" }, "children": [ { "text": "标题" } ] }
/// ```
///
/// * 元素节点才有 `tag` / `attrs`（没有属性时**不出现** `attrs` 键）；
/// * 文本节点只有 `text`，且只带**自身**文本 —— 模块的 `nodeText()` 是
///   `node.text` 再递归拼 `children`，如果这里给整棵子树的文本会翻倍；
/// * 注释 / doctype / 处理指令直接丢弃；
/// * 根是文档节点（没有 `tag`），模块的 `findAll` 只看 `node.tag`，所以
///   根节点自己永远不会被当成元素。
///
/// **不能**用 `html.parse` 那套句柄（返回 int id）冒充：a123 这类模块直接读
/// `node.tag` / `node.attrs[name]` / `node.children`，拿到 idj1 的
/// `{select, attr, text}` 包装器时这些字段全是 undefined，于是
/// 「请求 200、列表 0 条」——看起来像站点改版，其实是宿主给错了形状。
pub fn tree(html: &str) -> serde_json::Value {
    use serde_json::{Map, Value};

    fn convert(node: ego_tree::NodeRef<'_, scraper::Node>) -> Option<Value> {
        match node.value() {
            scraper::Node::Text(text) => {
                let mut map = Map::new();
                map.insert("text".into(), Value::String(text.text.to_string()));
                Some(Value::Object(map))
            }
            scraper::Node::Element(element) => {
                let mut map = Map::new();
                map.insert("tag".into(), Value::String(element.name().to_string()));
                if element.attrs().next().is_some() {
                    let mut attrs = Map::new();
                    for (key, value) in element.attrs() {
                        attrs.insert(key.to_string(), Value::String(value.to_string()));
                    }
                    map.insert("attrs".into(), Value::Object(attrs));
                }
                let children = node
                    .children()
                    .filter_map(convert)
                    .collect::<Vec<Value>>();
                if !children.is_empty() {
                    map.insert("children".into(), Value::Array(children));
                }
                Some(Value::Object(map))
            }
            // 注释、doctype、处理指令：参考实现同样丢弃。
            _ => None,
        }
    }

    let document = Html::parse_document(html);
    let mut root = Map::new();
    let children = document
        .tree
        .root()
        .children()
        .filter_map(convert)
        .collect::<Vec<Value>>();
    if !children.is_empty() {
        root.insert("children".into(), Value::Array(children));
    }
    Value::Object(root)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_full_doc_outer_html_canonical_substring_match() {
        let raw = r#"<!doctype html><html><body><div class="container section-title-container"><h3 class="section-title"><span class="section-title-main" >Popular Cosplay</span></h3></div><div class="slider"><a href="/a/">A</a></div></body></html>"#;
        let mut sess = HtmlSession::default();
        let root = sess.parse(raw);
        let root_outer = sess.html(root, true);
        let h3s = sess.select(root, "h3", false).unwrap();
        assert_eq!(h3s.len(), 1);
        let h3_outer = sess.html(h3s[0], true);
        assert!(
            root_outer.contains(&h3_outer),
            "child outerHtml must match root outerHtml substring:\nchild={h3_outer}\nroot={root_outer}"
        );
    }

    #[test]
    fn test_table_row_fragment_select_and_attr() {
        let raw = r#"<!doctype html><html><body><div id="gdd"><table><tbody><tr data-k="len"><td class="gdt1">Length:</td><td class="gdt2">25 pages</td></tr></tbody></table></div></body></html>"#;
        let mut sess = HtmlSession::default();
        let root = sess.parse(raw);
        let rows = sess.select(root, "#gdd tr", false).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(sess.attr(rows[0], "data-k").as_deref(), Some("len"));
        let gdt1 = sess.select(rows[0], ".gdt1", true).unwrap();
        assert_eq!(gdt1.len(), 1);
        assert_eq!(sess.text(gdt1[0]), "Length:");
        let gdt2 = sess.select(rows[0], ".gdt2", true).unwrap();
        assert_eq!(gdt2.len(), 1);
        assert_eq!(sess.text(gdt2[0]), "25 pages");
    }

    /// `host.parseHtml` 的整树形状必须和 guoappxp 侧车一致：
    /// 模块直接读 `node.tag` / `node.attrs[name]` / `node.children` / `node.text`。
    #[test]
    fn tree_matches_guoapp_module_shape() {
        fn find<'a>(node: &'a serde_json::Value, tag: &str) -> Option<&'a serde_json::Value> {
            if node.get("tag").and_then(|t| t.as_str()) == Some(tag) {
                return Some(node);
            }
            node.get("children")?
                .as_array()?
                .iter()
                .find_map(|child| find(child, tag))
        }

        let tree = tree(
            r#"<html><body><a class="w4-item" href="/v/x.html"><span class="t">标题</span></a><p>纯文本</p></body></html>"#,
        );
        // 根是文档节点：没有 tag，只有 children。
        assert!(tree.get("tag").is_none(), "根节点不该有 tag：{}", tree);

        let link = find(&tree, "a").expect("要能找到 a 元素");
        assert_eq!(link["attrs"]["class"], "w4-item");
        assert_eq!(link["attrs"]["href"], "/v/x.html");

        let span = find(&tree, "span").expect("要能找到 span");
        assert_eq!(span["attrs"]["class"], "t");
        // 没有属性的元素**不能**带 attrs 键：模块写的是 `if (!node || !node.attrs) return ""`。
        let paragraph = find(&tree, "p").expect("要能找到 p");
        assert!(paragraph.get("attrs").is_none(), "无属性元素不该有 attrs：{}", paragraph);

        // 文本节点只有 text，且是**自身**文本 —— 模块的 nodeText() 会再递归拼 children，
        // 这里给整棵子树文本会翻倍。
        let text = &paragraph["children"][0];
        assert_eq!(text["text"], "纯文本");
        assert!(text.get("tag").is_none(), "文本节点不该有 tag");
        assert!(text.get("children").is_none(), "文本节点不该有 children");
    }
}
