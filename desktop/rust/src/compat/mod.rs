//! 小果兼容层（GuoApp compat）。
//!
//! 定位见 `docs/guoapp-compat/SPEC_ZH.md`。这里放探测器、zip 中央目录读取，
//! 以及执行层的纯适配部分：脚本文本生成（`runtime`）、Python 宿主客户端（`py`）
//! 与 guoappxp 侧车客户端（`sidecar`）。有副作用的落盘/注册仍在 `state/compat.rs`。
//!
//! 铁律：判定逻辑只允许一份。改动 `detect.rs` 必须同时改
//! `prototypes/guoapp-compat/dart/lib/compat_detect.dart`（参考实现）与
//! Swift / Kotlin 两份，然后用 `detect_golden.json` 对拍。

pub mod detect;
pub mod hosts;
pub mod ids;
pub mod py;
pub mod runtime;
pub mod sidecar;
pub mod unpack;
pub mod zip;

pub use detect::{detect, detect_bytes, detect_text, Carrier, CompatKind, DetectResult};
