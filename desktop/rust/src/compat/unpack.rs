//! 把包摊平成内存文件表（纯函数，不碰磁盘、不写 state）。
//!
//! 与 `compat` 的判定一致：这里只决定「一个包里装了哪几个源」，
//! 判定成什么类型仍然只由 `detect` 说了算（铁律：判定逻辑只有一份）。
//!
//! 三种布局都要认（`FORMATS_ZH §1.2`）：
//!   - 单模块包：根目录 `manifest.json`（+ `main.js`）→ 一个源
//!   - 子 zip 合集：根目录若干 `*.zip` → 每个子包一个源（递归，深度上限 2）
//!   - 文件夹合集：一级目录里各有 `manifest.json` → 每个目录一个源
//!   - 其它（订阅包）：整包一个源，脚本在 `state::compat` 里再按扩展名拆

use super::zip;

/// 单包最多摊开多少个文件（与 Dart 参考实现同上限）。
pub const MAX_FILES: usize = 64;
/// 单文件上限。
pub const MAX_FILE_BYTES: usize = 8 * 1024 * 1024;
/// 整包摊开后的总字节上限。
pub const MAX_TOTAL_BYTES: usize = 32 * 1024 * 1024;
/// 子包递归深度上限。
pub const MAX_DEPTH: usize = 2;

#[derive(Debug, Clone)]
pub struct UnpackedFile {
    /// 包内相对路径（正斜杠），已经去掉外层合集前缀。
    pub path: String,
    pub bytes: Vec<u8>,
}

#[derive(Debug, Clone)]
pub struct UnpackedPackage {
    /// 包名提示（合集里用子包名，单包里用文件名）。
    pub name_hint: String,
    pub files: Vec<UnpackedFile>,
}

impl UnpackedPackage {
    pub fn file(&self, path: &str) -> Option<&UnpackedFile> {
        self.files.iter().find(|f| f.path == path)
    }

    pub fn has_root(&self, name: &str) -> bool {
        self.files.iter().any(|f| f.path == name)
    }
}

/// 摊平一个输入。非 zip 直接返回单包。
pub fn unpack(bytes: &[u8], file_name: &str) -> Result<Vec<UnpackedPackage>, String> {
    if !zip::is_zip(bytes) {
        if bytes.len() > MAX_FILE_BYTES {
            return Err(format!(
                "单个脚本超过 {} MB，拒绝导入",
                MAX_FILE_BYTES / 1024 / 1024
            ));
        }
        return Ok(vec![UnpackedPackage {
            name_hint: file_name.to_string(),
            files: vec![UnpackedFile {
                path: file_name.to_string(),
                bytes: bytes.to_vec(),
            }],
        }]);
    }
    unpack_zip(bytes, file_name, 0)
}

fn unpack_zip(
    bytes: &[u8],
    name_hint: &str,
    depth: usize,
) -> Result<Vec<UnpackedPackage>, String> {
    let entries = zip::central_directory(bytes)
        .map_err(|e| format!("zip 结构无法读取：{}", e.0))?;
    let files: Vec<&zip::ZipEntry> = entries.iter().filter(|e| !e.is_dir).collect();
    if files.len() > MAX_FILES {
        return Err(format!(
            "包内 {} 个文件，超过上限 {}",
            files.len(),
            MAX_FILES
        ));
    }

    // 布局 1：根目录直接有 manifest.json → 单模块包
    let root_manifest = files.iter().any(|e| e.name == "manifest.json");
    // 布局 2：根目录一堆子 zip
    let child_zips: Vec<&&zip::ZipEntry> = files
        .iter()
        .filter(|e| !e.name.contains('/') && e.name.to_lowercase().ends_with(".zip"))
        .collect();
    // 布局 3：一级目录里各有 manifest.json
    let mut folder_modules: Vec<String> = Vec::new();
    for e in &files {
        if let Some((head, tail)) = e.name.split_once('/') {
            if tail == "manifest.json" && !head.is_empty() && !folder_modules.iter().any(|f| f == head) {
                folder_modules.push(head.to_string());
            }
        }
    }

    if !root_manifest && !child_zips.is_empty() && depth < MAX_DEPTH {
        let mut out = Vec::new();
        for child in child_zips {
            let data = zip::read_entry(bytes, child)
                .map_err(|e| format!("{} 解压失败：{}", child.name, e.0))?;
            if !zip::is_zip(&data) {
                continue;
            }
            let stem = child
                .name
                .rsplit_once('.')
                .map(|(s, _)| s)
                .unwrap_or(&child.name)
                .to_string();
            out.extend(unpack_zip(&data, &stem, depth + 1)?);
        }
        if !out.is_empty() {
            return Ok(out);
        }
    }

    if !root_manifest && !folder_modules.is_empty() {
        let mut out = Vec::new();
        for folder in folder_modules {
            let prefix = format!("{}/", folder);
            let mut pkg_files = Vec::new();
            let mut total = 0usize;
            for e in &files {
                let Some(rest) = e.name.strip_prefix(&prefix) else {
                    continue;
                };
                if rest.is_empty() {
                    continue;
                }
                let data = zip::read_entry(bytes, e)
                    .map_err(|err| format!("{} 解压失败：{}", e.name, err.0))?;
                total += data.len();
                if total > MAX_TOTAL_BYTES {
                    return Err("包摊开后超过 32 MB，拒绝导入".to_string());
                }
                pkg_files.push(UnpackedFile {
                    path: rest.to_string(),
                    bytes: data,
                });
            }
            if !pkg_files.is_empty() {
                out.push(UnpackedPackage {
                    name_hint: folder,
                    files: pkg_files,
                });
            }
        }
        if !out.is_empty() {
            return Ok(out);
        }
    }

    // 其余：整包一个源（订阅包 / 未知包都走这里，脚本在上层按扩展名拆）
    let mut pkg_files = Vec::new();
    let mut total = 0usize;
    for e in &files {
        let data = zip::read_entry(bytes, e).map_err(|err| format!("{} 解压失败：{}", e.name, err.0))?;
        if data.len() > MAX_FILE_BYTES {
            return Err(format!("{} 超过 8 MB，拒绝导入", e.name));
        }
        total += data.len();
        if total > MAX_TOTAL_BYTES {
            return Err("包摊开后超过 32 MB，拒绝导入".to_string());
        }
        pkg_files.push(UnpackedFile {
            path: e.name.clone(),
            bytes: data,
        });
    }
    Ok(vec![UnpackedPackage {
        name_hint: name_hint.to_string(),
        files: pkg_files,
    }])
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::write::DeflateEncoder;
    use flate2::Compression;
    use std::io::Write;

    /// 造一个 stored/deflate 的极简 zip（只用本地头 + 中央目录，够读就行）。
    fn make_zip(files: &[(&str, &[u8])]) -> Vec<u8> {
        let mut out = Vec::new();
        let mut central = Vec::new();
        for (name, body) in files {
            let offset = out.len() as u32;
            let mut enc = DeflateEncoder::new(Vec::new(), Compression::default());
            enc.write_all(body).unwrap();
            let packed = enc.finish().unwrap();
            let crc = crc32(body);
            out.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
            out.extend_from_slice(&20u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&8u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(&crc.to_le_bytes());
            out.extend_from_slice(&(packed.len() as u32).to_le_bytes());
            out.extend_from_slice(&(body.len() as u32).to_le_bytes());
            out.extend_from_slice(&(name.len() as u16).to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(name.as_bytes());
            out.extend_from_slice(&packed);

            central.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
            central.extend_from_slice(&20u16.to_le_bytes());
            central.extend_from_slice(&20u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&8u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&crc.to_le_bytes());
            central.extend_from_slice(&(packed.len() as u32).to_le_bytes());
            central.extend_from_slice(&(body.len() as u32).to_le_bytes());
            central.extend_from_slice(&(name.len() as u16).to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u32.to_le_bytes());
            central.extend_from_slice(&offset.to_le_bytes());
            central.extend_from_slice(name.as_bytes());
        }
        let cd_offset = out.len() as u32;
        out.extend_from_slice(&central);
        out.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&(files.len() as u16).to_le_bytes());
        out.extend_from_slice(&(files.len() as u16).to_le_bytes());
        out.extend_from_slice(&(central.len() as u32).to_le_bytes());
        out.extend_from_slice(&cd_offset.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out
    }

    fn crc32(data: &[u8]) -> u32 {
        let mut crc = 0xffff_ffffu32;
        for byte in data {
            crc ^= *byte as u32;
            for _ in 0..8 {
                crc = if crc & 1 != 0 {
                    (crc >> 1) ^ 0xedb8_8320
                } else {
                    crc >> 1
                };
            }
        }
        !crc
    }

    #[test]
    fn single_module_zip_is_one_package() {
        let zip = make_zip(&[
            ("manifest.json", br#"{"id":"demo"}"#),
            ("main.js", b"var spider = {};"),
        ]);
        let packs = unpack(&zip, "demo.zip").unwrap();
        assert_eq!(packs.len(), 1);
        assert!(packs[0].has_root("manifest.json"));
        assert!(packs[0].has_root("main.js"));
    }

    #[test]
    fn child_zip_bundle_expands_per_module() {
        let inner_a = make_zip(&[
            ("manifest.json", br#"{"id":"a"}"#),
            ("main.js", b"var spider = {};"),
        ]);
        let inner_b = make_zip(&[
            ("manifest.json", br#"{"id":"b"}"#),
            ("main.js", b"var spider = {};"),
        ]);
        let bundle = make_zip(&[("a.zip", &inner_a), ("b.zip", &inner_b)]);
        let packs = unpack(&bundle, "modules.zip").unwrap();
        assert_eq!(packs.len(), 2, "2 个子包应摊成 2 个源");
        assert!(packs.iter().all(|p| p.has_root("manifest.json")));
        assert_eq!(packs[0].name_hint, "a");
    }

    #[test]
    fn folder_bundle_expands_per_folder() {
        let bundle = make_zip(&[
            ("a/manifest.json", br#"{"id":"a"}"#),
            ("a/main.js", b"var spider = {};"),
            ("b/manifest.json", br#"{"id":"b"}"#),
            ("b/main.js", b"var spider = {};"),
        ]);
        let packs = unpack(&bundle, "modules.zip").unwrap();
        assert_eq!(packs.len(), 2, "2 个目录应摊成 2 个源，不是 4 个");
        assert!(packs[0].has_root("manifest.json"));
    }

    /// GitHub `archive/refs/tags/<tag>.zip` 只有**一层**外层目录，
    /// 在线仓库（moduleIndex）的模块包全是这个形状。不剥掉外层，
    /// 包里就找不到根 `manifest.json`，模块会被当成订阅脚本拆。
    #[test]
    fn single_wrapped_folder_is_one_module() {
        let wrapped = make_zip(&[
            ("beabox-1.0.1/manifest.json", br#"{"id":"beabox","name":"beabox"}"#),
            ("beabox-1.0.1/main.js", b"var spider = {};"),
            ("beabox-1.0.1/.github/workflows/module.yml", b"name: build"),
        ]);
        let packs = unpack(&wrapped, "v1.0.1.zip").unwrap();
        assert_eq!(packs.len(), 1, "单层目录要剥成 1 个模块包，不是订阅包");
        assert!(packs[0].has_root("manifest.json"), "剥完外层，清单应在包根");
        assert!(packs[0].has_root("main.js"));
        assert_eq!(packs[0].name_hint, "beabox-1.0.1");
    }

    #[test]
    fn python_file_is_single_package() {
        let packs = unpack(b"class Spider(object):\n    pass\n", "demo.py").unwrap();
        assert_eq!(packs.len(), 1);
        assert_eq!(packs[0].files[0].path, "demo.py");
    }
}
