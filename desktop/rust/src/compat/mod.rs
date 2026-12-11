//! 小果兼容层（GuoApp compat）。
//!
//! 定位见 `docs/guoapp-compat/SPEC_ZH.md`，本模块只放**纯函数**部分：
//! 格式探测（`detect`）与 zip 中央目录读取（`zip`）。执行层（模块 host、
//! xbpq 引擎、侧车）在后续步骤接入，别往这里塞副作用。
//!
//! 铁律：判定逻辑只允许一份。改动 `detect.rs` 必须同时改
//! `prototypes/guoapp-compat/dart/lib/compat_detect.dart`（参考实现）与
//! Swift / Kotlin 两份，然后用 `detect_golden.json` 对拍。

pub mod detect;
pub mod ids;
pub mod unpack;
pub mod zip;

pub use detect::{detect, detect_bytes, detect_text, Carrier, CompatKind, DetectResult};
