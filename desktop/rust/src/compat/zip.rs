//! 只读 zip 中央目录：兼容层只需要"看包结构"和"取一两个小文件"，
//! 绝不整包解压（8 MB 的源包全解开是纯浪费，与 Dart 参考实现同约束）。
//!
//! 与 `prototypes/guoapp-compat/dart/lib/compat_zip.dart` 对应；这边用现成的
//! `flate2` 解 deflate，不再手写 inflate。

use flate2::read::DeflateDecoder;
use std::io::Read;

const SIG_LOCAL: u32 = 0x0403_4b50;
const SIG_CENTRAL: u32 = 0x0201_4b50;
const SIG_EOCD: u32 = 0x0605_4b50;

/// 中央目录里的一条记录。
#[derive(Debug, Clone)]
pub struct ZipEntry {
    pub name: String,
    pub size: u32,
    pub compressed_size: u32,
    pub method: u16,
    pub local_header_offset: u32,
    pub is_dir: bool,
}

impl ZipEntry {
    /// 是否位于包根目录（不含 `/`）。
    pub fn is_root(&self) -> bool {
        !self.name.contains('/')
    }
}

#[derive(Debug, Clone)]
pub struct ZipError(pub String);

impl std::fmt::Display for ZipError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.0)
    }
}

impl std::error::Error for ZipError {}

fn u16le(b: &[u8], o: usize) -> u16 {
    u16::from_le_bytes([b[o], b[o + 1]])
}

fn u32le(b: &[u8], o: usize) -> u32 {
    u32::from_le_bytes([b[o], b[o + 1], b[o + 2], b[o + 3]])
}

/// 是否像 zip：正常包以本地头开头，空包只有 EOCD。
pub fn is_zip(bytes: &[u8]) -> bool {
    if bytes.len() < 4 {
        return false;
    }
    if u32le(bytes, 0) == SIG_LOCAL {
        return true;
    }
    bytes.len() >= 22 && u32le(bytes, bytes.len() - 22) == SIG_EOCD
}

fn find_eocd(bytes: &[u8]) -> Option<usize> {
    if bytes.len() < 22 {
        return None;
    }
    let floor = bytes.len().saturating_sub(22 + 0xFFFF);
    let mut i = bytes.len() - 22;
    loop {
        if u32le(bytes, i) == SIG_EOCD {
            return Some(i);
        }
        if i == floor || i == 0 {
            return None;
        }
        i -= 1;
    }
}

/// 读中央目录。找不到 EOCD 视为坏包。
pub fn central_directory(bytes: &[u8]) -> Result<Vec<ZipEntry>, ZipError> {
    let eocd = find_eocd(bytes).ok_or_else(|| ZipError("没有找到中央目录结束标记".into()))?;
    let total = u16le(bytes, eocd + 10) as usize;
    let mut offset = u32le(bytes, eocd + 16) as usize;
    let mut entries = Vec::with_capacity(total);
    for index in 0..total {
        if offset + 46 > bytes.len() || u32le(bytes, offset) != SIG_CENTRAL {
            return Err(ZipError(format!("中央目录第 {index} 条记录损坏")));
        }
        let method = u16le(bytes, offset + 10);
        let compressed = u32le(bytes, offset + 20);
        let size = u32le(bytes, offset + 24);
        let name_len = u16le(bytes, offset + 28) as usize;
        let extra_len = u16le(bytes, offset + 30) as usize;
        let comment_len = u16le(bytes, offset + 32) as usize;
        // 中央目录里存的就是 u32，照原宽保存；当索引用的时候再转 usize，
        // 免得 32 位平台上 `as usize` 静默截断还能编译通过。
        let local_offset = u32le(bytes, offset + 42);
        let name_end = offset + 46 + name_len;
        if name_end > bytes.len() {
            return Err(ZipError(format!("中央目录第 {index} 条名字越界")));
        }
        // zip 规范里非 UTF-8 标记的包是 CP437；这里按 UTF-8 宽松解，
        // 兼容层只关心 ASCII 文件名（manifest.json / main.js / xiaoguo.json），
        // 中文名解不解得出来都不影响判定。
        let name = String::from_utf8_lossy(&bytes[offset + 46..name_end]).to_string();
        entries.push(ZipEntry {
            is_dir: name.ends_with('/'),
            name,
            size,
            compressed_size: compressed,
            method,
            local_header_offset: local_offset,
        });
        offset = name_end + extra_len + comment_len;
    }
    Ok(entries)
}

/// 取一个文件的原始字节（按需解压，不全包解）。
pub fn read_entry(bytes: &[u8], entry: &ZipEntry) -> Result<Vec<u8>, ZipError> {
    let offset = entry.local_header_offset as usize;
    if offset + 30 > bytes.len() || u32le(bytes, offset) != SIG_LOCAL {
        return Err(ZipError(format!("本地文件头损坏：{}", entry.name)));
    }
    let name_len = u16le(bytes, offset + 26) as usize;
    let extra_len = u16le(bytes, offset + 28) as usize;
    let start = offset + 30 + name_len + extra_len;
    let end = start + entry.compressed_size as usize;
    if end > bytes.len() {
        return Err(ZipError(format!("文件数据越界：{}", entry.name)));
    }
    let raw = &bytes[start..end];
    match entry.method {
        0 => Ok(raw.to_vec()),
        8 => {
            let mut out = Vec::with_capacity(entry.size as usize);
            DeflateDecoder::new(raw)
                .read_to_end(&mut out)
                .map_err(|error| ZipError(format!("解压失败 {}：{error}", entry.name)))?;
            Ok(out)
        }
        other => Err(ZipError(format!("不支持的压缩方式 {other}：{}", entry.name))),
    }
}

/// 按名字取文件（只认包根的同名文件）。
pub fn read_entry_by_name(
    bytes: &[u8],
    name: &str,
    entries: Option<&[ZipEntry]>,
) -> Option<Vec<u8>> {
    match entries {
        Some(list) => list
            .iter()
            .find(|entry| !entry.is_dir && entry.name == name)
            .and_then(|entry| read_entry(bytes, entry).ok()),
        None => central_directory(bytes).ok().and_then(|list| {
            list.iter()
                .find(|entry| !entry.is_dir && entry.name == name)
                .and_then(|entry| read_entry(bytes, entry).ok())
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // 空包：只有 EOCD，是合法 zip（兼容层要判成「空压缩包」而不是坏包）。
    #[test]
    fn empty_zip_is_zip() {
        let bytes = [
            0x50, 0x4b, 0x05, 0x06, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        ];
        assert!(is_zip(&bytes));
        assert!(central_directory(&bytes).unwrap().is_empty());
    }

    #[test]
    fn not_zip() {
        assert!(!is_zip(b"{}"));
        assert!(central_directory(b"{}").is_err());
    }
}
