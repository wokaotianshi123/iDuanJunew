use crate::cenc::{decrypt_cenc_mp4, descramble_stripes, strip_fake_ts_header};
use crate::crypto_host::{aes_crypt, decode_bytes};
use crate::plugin_runtime::LogSink;
use crate::security::is_safe_playback_url;
use axum::{
    body::Body,
    extract::{Path, Query, RawQuery, State},
    http::{header, HeaderMap, HeaderName, HeaderValue, Method, StatusCode},
    response::Response,
    routing::get,
    Router,
};
use bytes::Bytes;
use flate2::read::{DeflateDecoder, ZlibDecoder};
use futures_util::StreamExt;
use parking_lot::RwLock;
use serde::Deserialize;
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::io::Read;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use tokio::net::TcpListener;
use tokio::sync::{broadcast, Semaphore};
use url::Url;

pub struct TgVideoStreamMeta {
    pub status: StatusCode,
    pub content_type: String,
    pub content_length: u64,
    pub content_range: Option<String>,
    pub stream: Option<Pin<Box<dyn futures_util::Stream<Item = Result<Bytes, std::io::Error>> + Send>>>,
}

pub trait TgMediaHandler: Send + Sync {
    fn fetch_image(
        &self,
        ticket: String,
    ) -> Pin<Box<dyn Future<Output = Result<(String, Bytes), String>> + Send>>;

    fn open_video(
        &self,
        ticket: String,
        range_header: Option<String>,
        is_head: bool,
    ) -> Pin<Box<dyn Future<Output = Result<TgVideoStreamMeta, (StatusCode, String)>> + Send>>;
}

/// 兼容源自带的 `localProxy` 回调。
///
/// TVBox 方言里，脚本可以在 `localProxy(param)` 里自己拼出响应体
/// （`http://127.0.0.1:<port>/proxy?do=py&siteKey=<key>&...` 由 `getProxyUrl()` 生成）。
/// 宿主收到这个 HTTP 请求后要回到脚本里问一句「你打算回什么」。
///
/// 之前这条通道完全缺失：`proxyUrl` 回调没实现、`/proxy` 路由没注册，
/// 脚本里 `getProxyUrl()` 拿到空串，凡是依赖它的源都只能算半残。
/// 现在按 `TgMediaHandler` 的同一套模式接上 —— 代理层不认识 py/js，
/// 只认这个 trait，具体谁来答由插件运行时注册。
pub trait LocalProxyHandler: Send + Sync {
    /// `param` 是脚本约定的整段 query（含前导 `?`，见 TVBox 的 `localProxy(param)`）。
    /// 返回 `(status, content_type, headers, body)`。
    fn proxy(
        &self,
        kind: String,
        site_key: String,
        param: String,
    ) -> Pin<Box<dyn Future<Output = Result<LocalProxyReply, (StatusCode, String)>> + Send>>;
}

/// `localProxy` 的回包。`body` 已经是最终字节，宿主不再去拉。
pub struct LocalProxyReply {
    pub status: StatusCode,
    pub content_type: String,
    pub headers: Vec<(String, String)>,
    pub body: Bytes,
    /// 脚本返回 `{"url": ...}` 时填这里：宿主替脚本去拉，body 留空。
    ///
    /// TVBox 里这是常见写法 —— 脚本不想自己下载，只把「该拉哪个地址 + 带什么
    /// header」告诉壳。交给宿主拉还有个额外好处：能复用宿主的上游客户端
    /// （代理设置、连接超时、Range 透传）。
    pub fetch_url: Option<String>,
}

impl LocalProxyReply {
    /// 脚本自己的字节 / 状态码，宿主不再出网。
    pub fn inline(status: StatusCode, content_type: String, headers: Vec<(String, String)>, body: Bytes) -> Self {
        Self { status, content_type, headers, body, fetch_url: None }
    }
}

const HEAD_PREFETCH_BYTES: usize = 4 * 1024 * 1024;

/// 本机代理端口。进程内只有一个 `ProxyServer`，脚本侧的无状态 `proxyUrl`
/// 回调靠这个全局拿到端口，免得把 `ProxyServer` 一路穿进插件运行时的每个构造点。
static LOCAL_PROXY_PORT: std::sync::RwLock<Option<u16>> = std::sync::RwLock::new(None);

/// py 侧的 localProxy 接线：`(py 客户端, 脚本路径)`。
///
/// 插件运行时在首次拉起 py 宿主时登记一次；`/proxy?do=py` 来了就靠它
/// 找到「该问哪个进程、哪份脚本」。py 宿主异常重启时会先注销再重新登记。
static PY_LOCAL_PROXY: std::sync::RwLock<Option<(Arc<crate::compat::py::PyHostClient>, String)>> =
    std::sync::RwLock::new(None);

pub fn register_py_local_proxy(client: Arc<crate::compat::py::PyHostClient>, path: String) {
    if let Ok(mut slot) = PY_LOCAL_PROXY.write() {
        // 同一进程同一脚本反复登记是常态；不同脚本（多站点共用宿主）以最后一次为准，
        // 因为 py 宿主本身是「按 path 分实例」的，查询时还会再按 siteKey 找一遍。
        *slot = Some((client, path));
    }
}

pub fn unregister_py_local_proxy() {
    if let Ok(mut slot) = PY_LOCAL_PROXY.write() {
        *slot = None;
    }
}

/// `/proxy?do=py` 的实际答话人。
pub struct PyLocalProxyHandler;

impl PyLocalProxyHandler {
    pub fn new() -> Self {
        Self
    }
}

impl LocalProxyHandler for PyLocalProxyHandler {
    fn proxy(
        &self,
        kind: String,
        site_key: String,
        param: String,
    ) -> Pin<Box<dyn Future<Output = Result<LocalProxyReply, (StatusCode, String)>> + Send>> {
        Box::pin(async move {
            if kind != "py" {
                return Err((
                    StatusCode::NOT_IMPLEMENTED,
                    format!("不支持的 localProxy 类型：{}", kind),
                ));
            }
            let (client, path) = PY_LOCAL_PROXY
                .read()
                .ok()
                .and_then(|g| g.clone())
                .ok_or_else(|| {
                    (
                        StatusCode::SERVICE_UNAVAILABLE,
                        "py 宿主还没启动，localProxy 不可用".to_string(),
                    )
                })?;

            // py 侧 `dispatch` 的 proxy 动作会把 param 原样交给脚本的 localProxy。
            let reply = tokio::task::spawn_blocking(move || {
                client.call(
                    &path,
                    json!({
                        "action": "proxy",
                        "param": param,
                        "siteKey": site_key,
                    }),
                )
            })
            .await
            .map_err(|e| (StatusCode::BAD_GATEWAY, format!("localProxy 线程失败：{}", e)))?
            .map_err(|(_, msg)| (StatusCode::BAD_GATEWAY, msg))?;

            let status_code = reply
                .get("code")
                .and_then(|v| v.as_u64())
                .unwrap_or(200)
                .clamp(100, 599) as u16;
            let content_type = reply
                .get("type")
                .and_then(|v| v.as_str())
                .unwrap_or("application/octet-stream")
                .to_string();
            let headers: Vec<(String, String)> = reply
                .get("headers")
                .and_then(|v| v.as_object())
                .map(|obj| {
                    obj.iter()
                        .map(|(k, v)| {
                            (
                                k.clone(),
                                v.as_str().map(str::to_string).unwrap_or_else(|| v.to_string()),
                            )
                        })
                        .collect()
                })
                .unwrap_or_default();
            let body = reply
                .get("b64")
                .and_then(|v| v.as_str())
                .map(|s| {
                    base64::Engine::decode(&base64::engine::general_purpose::STANDARD, s)
                        .unwrap_or_default()
                })
                .unwrap_or_default();
            // 脚本回 `{"url": ...}` 时代拉：body 是空的，地址在这里。
            let fetch_url = reply
                .get("fetchUrl")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);

            Ok(LocalProxyReply {
                status: StatusCode::from_u16(status_code).unwrap_or(StatusCode::OK),
                content_type,
                headers,
                body: Bytes::from(body),
                fetch_url,
            })
        })
    }
}

pub fn local_proxy_base() -> Option<u16> {
    LOCAL_PROXY_PORT.read().ok().and_then(|g| *g)
}

/// 拼 `getProxyUrl()` 的返回值。结尾带 `&`，脚本直接往后接 `ac=list&...`。
pub fn local_proxy_url(port: u16, kind: &str, site_key: &str) -> String {
    let enc = |s: &str| url::form_urlencoded::byte_serialize(s.as_bytes()).collect::<String>();
    format!(
        "http://127.0.0.1:{}/proxy?do={}&siteKey={}&",
        port,
        enc(kind),
        enc(site_key)
    )
}
const FULL_SMALL_MP4_CAP: usize = 12 * 1024 * 1024;
const IMAGE_CACHE_MAX_BYTES: usize = 96 * 1024 * 1024;
const IMAGE_CACHE_MAX_ITEMS: usize = 180;
const IMAGE_CACHE_SINGLE_CAP: usize = 16 * 1024 * 1024;
const IMAGE_PREFETCH_CONCURRENCY: usize = 4;
const STREAM_TICKETS_MAX: usize = 1024;
const IMAGE_TICKETS_MAX: usize = 8192;

/// Huangguo AI CDN covers (pic.drleao.cn, *.qnlycc.cn, pic.gwvoos.com) are the whole body encrypted with
/// AES-128-CBC and no padding. Identical key material to the iOS `CoverCrypto.aiKey/aiIV`.
const AI_COVER_KEY: &[u8] = b"f5d965df75336270";
const AI_COVER_IV: &[u8] = b"97b60394abc2fbe1";

fn is_ai_aes_cover(lower_url: &str) -> bool {
    lower_url.contains("drleao.") || lower_url.contains("qnlycc.") || lower_url.contains("gwvoos.")
}

fn is_legacy_xor_cover(lower_url: &str) -> bool {
    lower_url.contains("lkkwip.cn") || (lower_url.contains("/cf") && lower_url.contains("/image/"))
}

/// Whether a cover URL is ciphertext that only the local proxy can decode. Plugins that omit
/// `coverTransform` (e.g. 黄果 v1.1.4) still need these URLs routed through the proxy instead of being
/// handed to Flutter as-is, otherwise every poster renders as a broken image.
pub fn cover_pipeline_required(url: &str) -> bool {
    let lower = url.to_ascii_lowercase();
    is_ai_aes_cover(&lower) || is_legacy_xor_cover(&lower)
}

#[derive(Debug)]
struct LruMap<V> {
    entries: HashMap<String, (u64, V)>,
    seq: u64,
    max_entries: usize,
}

impl<V> LruMap<V> {
    fn new(max_entries: usize) -> Self {
        Self {
            entries: HashMap::new(),
            seq: 0,
            max_entries: max_entries.max(1),
        }
    }

    fn contains_key(&self, key: &str) -> bool {
        self.entries.contains_key(key)
    }

    fn peek(&self, key: &str) -> Option<&V> {
        self.entries.get(key).map(|(_, v)| v)
    }

    fn get_cloned(&mut self, key: &str) -> Option<V>
    where
        V: Clone,
    {
        self.seq = self.seq.wrapping_add(1);
        let seq = self.seq;
        let entry = self.entries.get_mut(key)?;
        entry.0 = seq;
        Some(entry.1.clone())
    }

    fn insert(&mut self, key: String, val: V) -> Option<String> {
        let mut evicted = None;
        if !self.entries.contains_key(&key) && self.entries.len() >= self.max_entries {
            if let Some(oldest_key) = self
                .entries
                .iter()
                .min_by_key(|(_, (ts, _))| *ts)
                .map(|(k, _)| k.clone())
            {
                self.entries.remove(&oldest_key);
                evicted = Some(oldest_key);
            }
        }
        self.seq = self.seq.wrapping_add(1);
        self.entries.insert(key, (self.seq, val));
        evicted
    }

    fn remove(&mut self, key: &str) -> Option<V> {
        self.entries.remove(key).map(|(_, v)| v)
    }

    fn clear(&mut self) {
        self.entries.clear();
    }

    #[cfg(test)]
    fn len(&self) -> usize {
        self.entries.len()
    }
}

#[derive(Debug, Clone)]
struct CachedImage {
    content_type: String,
    bytes: Bytes,
    last_access: u64,
}

#[derive(Default)]
struct ImageCacheState {
    entries: HashMap<String, CachedImage>,
    total_bytes: usize,
    seq: u64,
}

impl ImageCacheState {
    fn contains(&self, token: &str) -> bool {
        self.entries.contains_key(token)
    }

    fn get(&mut self, token: &str) -> Option<(String, Bytes)> {
        self.seq = self.seq.wrapping_add(1);
        let seq = self.seq;
        let entry = self.entries.get_mut(token)?;
        entry.last_access = seq;
        Some((entry.content_type.clone(), entry.bytes.clone()))
    }

    fn insert(&mut self, token: String, content_type: String, bytes: Bytes) {
        let len = bytes.len();
        if len == 0 || len > IMAGE_CACHE_SINGLE_CAP {
            return;
        }
        if let Some(prev) = self.entries.remove(&token) {
            self.total_bytes = self.total_bytes.saturating_sub(prev.bytes.len());
        }
        while !self.entries.is_empty()
            && (self.entries.len() >= IMAGE_CACHE_MAX_ITEMS || self.total_bytes + len > IMAGE_CACHE_MAX_BYTES)
        {
            let oldest_key = self
                .entries
                .iter()
                .min_by_key(|(_, v)| v.last_access)
                .map(|(k, _)| k.clone());
            let Some(k) = oldest_key else { break };
            if let Some(removed) = self.entries.remove(&k) {
                self.total_bytes = self.total_bytes.saturating_sub(removed.bytes.len());
            }
        }
        self.seq = self.seq.wrapping_add(1);
        self.total_bytes += len;
        self.entries.insert(
            token,
            CachedImage {
                content_type,
                bytes,
                last_access: self.seq,
            },
        );
    }
}

type ImageFetchResult = Result<(String, Bytes), String>;
type CencFetchResult = Result<Arc<Vec<u8>>, String>;

struct ImageInFlightGuard {
    map: Arc<RwLock<HashMap<String, broadcast::Sender<ImageFetchResult>>>>,
    token: String,
}

impl Drop for ImageInFlightGuard {
    fn drop(&mut self) {
        self.map.write().remove(&self.token);
    }
}

struct CencInFlightGuard {
    map: Arc<RwLock<HashMap<String, broadcast::Sender<CencFetchResult>>>>,
    token: String,
}

impl Drop for CencInFlightGuard {
    fn drop(&mut self) {
        self.map.write().remove(&self.token);
    }
}

#[derive(Debug, Clone)]
struct PrefetchedHead {
    bytes: Arc<Vec<u8>>,
    total_len: Option<u64>,
    content_type: String,
    is_complete: bool,
}

#[derive(Debug, Clone, Default)]
pub struct ProxyTicket {
    pub url: String,
    pub headers: HashMap<String, String>,
    pub format: String,
    pub cenc_key: Option<String>,
    pub strip_fake_header: bool,
    pub hls_key_override: Option<String>,
    pub hls_key_bytes: Option<Vec<u8>>,
    pub inline_manifest: Option<String>,
    pub image_transform: Option<serde_json::Value>,
}

#[derive(Clone)]
pub struct ProxyServer {
    pub port: u16,
    stream_tickets: Arc<RwLock<LruMap<ProxyTicket>>>,
    image_tickets: Arc<RwLock<LruMap<ProxyTicket>>>,
    image_dedup: Arc<RwLock<HashMap<String, String>>>,
    image_cache: Arc<RwLock<ImageCacheState>>,
    image_in_flight: Arc<RwLock<HashMap<String, broadcast::Sender<ImageFetchResult>>>>,
    image_prefetch_sem: Arc<Semaphore>,
    cenc_cache: Arc<RwLock<LruMap<Arc<Vec<u8>>>>>,
    cenc_in_flight: Arc<RwLock<HashMap<String, broadcast::Sender<CencFetchResult>>>>,
    hls_cache: Arc<RwLock<LruMap<String>>>,
    seg_cache: Arc<RwLock<LruMap<(String, Bytes)>>>,
    head_cache: Arc<RwLock<LruMap<PrefetchedHead>>>,
    in_flight: Arc<RwLock<HashSet<String>>>,
    last_errors: Arc<RwLock<LruMap<String>>>,
    log_sink: Option<LogSink>,
    client: Arc<RwLock<reqwest::Client>>,
    direct_client: reqwest::Client,
    tg_handler: Arc<RwLock<Option<Arc<dyn TgMediaHandler>>>>,
    local_proxy_handler: Arc<RwLock<Option<Arc<dyn LocalProxyHandler>>>>,
}

fn build_proxy_upstream_client() -> Result<reqwest::Client, String> {
    // Use connect_timeout + read_timeout instead of total request timeout so long video streams never drop at 30s!
    // Keep idle pool timeout short (15s) to avoid reusing CDN keep-alive sockets closed by upstream edges.
    crate::net_proxy::apply_proxy_policy(
        reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::limited(8))
            .connect_timeout(std::time::Duration::from_secs(12))
            .read_timeout(std::time::Duration::from_secs(25))
            .pool_idle_timeout(std::time::Duration::from_secs(15))
            .tcp_keepalive(std::time::Duration::from_secs(15)),
    )
    .build()
    .map_err(|e| e.to_string())
}

impl ProxyServer {
    pub async fn start() -> Result<Self, String> {
        Self::start_with_logs(None).await
    }

    pub async fn start_with_logs(log_sink: Option<LogSink>) -> Result<Self, String> {
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .map_err(|e| format!("本地代理绑定端口失败：{}", e))?;
        let port = listener.local_addr().map_err(|e| e.to_string())?.port();

        let client = build_proxy_upstream_client()?;
        let direct_client = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::limited(8))
            .connect_timeout(std::time::Duration::from_secs(12))
            .read_timeout(std::time::Duration::from_secs(25))
            .pool_idle_timeout(std::time::Duration::from_secs(15))
            .tcp_keepalive(std::time::Duration::from_secs(15))
            .build()
            .map_err(|e| e.to_string())?;

        let server = Self {
            port,
            stream_tickets: Arc::new(RwLock::new(LruMap::new(STREAM_TICKETS_MAX))),
            image_tickets: Arc::new(RwLock::new(LruMap::new(IMAGE_TICKETS_MAX))),
            image_dedup: Arc::new(RwLock::new(HashMap::new())),
            image_cache: Arc::new(RwLock::new(ImageCacheState::default())),
            image_in_flight: Arc::new(RwLock::new(HashMap::new())),
            image_prefetch_sem: Arc::new(Semaphore::new(IMAGE_PREFETCH_CONCURRENCY)),
            cenc_cache: Arc::new(RwLock::new(LruMap::new(6))),
            cenc_in_flight: Arc::new(RwLock::new(HashMap::new())),
            hls_cache: Arc::new(RwLock::new(LruMap::new(16))),
            seg_cache: Arc::new(RwLock::new(LruMap::new(36))),
            head_cache: Arc::new(RwLock::new(LruMap::new(10))),
            in_flight: Arc::new(RwLock::new(HashSet::new())),
            last_errors: Arc::new(RwLock::new(LruMap::new(64))),
            log_sink,
            client: Arc::new(RwLock::new(client)),
            direct_client,
            tg_handler: Arc::new(RwLock::new(None)),
            local_proxy_handler: Arc::new(RwLock::new(None)),
        };

        let app = Router::new()
            .route("/stream/{token}", get(handle_stream).head(handle_stream))
            .route("/seg/{token}", get(handle_segment).head(handle_segment))
            .route("/key/{token}", get(handle_key))
            .route("/image/{token}", get(handle_image))
            .route("/tg/image/{ticket}", get(handle_tg_image))
            .route("/tg/video/{ticket}", get(handle_tg_video).head(handle_tg_video))
            .route("/proxy", get(handle_local_proxy).post(handle_local_proxy))
            .route("/health", get(|| async { "ok" }))
            .with_state(server.clone());

        tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        Ok(server)
    }

    fn record_stream_error(&self, token: &str, status: StatusCode, detail: &str, url: Option<&str>) {
        let host = url
            .and_then(|u| Url::parse(u).ok())
            .and_then(|u| u.host_str().map(|h| h.to_string()))
            .unwrap_or_default();
        let msg = if host.is_empty() {
            detail.to_string()
        } else {
            format!("{} ({})", detail, host)
        };
        self.last_errors.write().insert(token.to_string(), msg.clone());
        if let Some(ref sink) = self.log_sink {
            let short_tok = &token[..token.len().min(8)];
            sink(
                "proxy",
                "WARN",
                &format!("stream {} -> HTTP {}: {}", short_tok, status.as_u16(), msg),
            );
        }
    }

    fn clear_stream_error(&self, token: &str) {
        self.last_errors.write().remove(token);
    }

    pub fn last_error_for_stream(&self, url_or_token: &str) -> Option<String> {
        let token = extract_stream_token(url_or_token)?;
        self.last_errors.read().peek(&token).cloned()
    }

    /// Hot-reloads the upstream `reqwest::Client` whenever the user updates proxy settings.
    pub fn reload_client(&self) -> Result<(), String> {
        let fresh = build_proxy_upstream_client()?;
        *self.client.write() = fresh;
        self.last_errors.write().clear();
        Ok(())
    }
    pub fn set_tg_handler(&self, handler: Arc<dyn TgMediaHandler>) {
        *self.tg_handler.write() = Some(handler);
    }

    /// 注册兼容源的 `localProxy` 答话人（py / js 插件运行时在启动后调用一次）。
    pub fn set_local_proxy_handler(&self, handler: Arc<dyn LocalProxyHandler>) {
        *self.local_proxy_handler.write() = Some(handler);
        // 脚本侧 `getProxyUrl()` 走的是无状态的全局回调（见 `local_proxy_base`），
        // 这里顺手把端口记下来，省得那条路径还要把 ProxyServer 传进去。
        if let Ok(mut slot) = LOCAL_PROXY_PORT.write() {
            *slot = Some(self.port);
        }
    }

    /// `getProxyUrl()` / `base.localProxy.Proxy.getUrl()` 的返回值。
    ///
    /// 结尾故意带 `&`：TVBox 脚本的用法是 `getProxyUrl() + "ac=list&..."`，
    /// 不带分隔符就会拼成 `...siteKey=xac=list`。
    pub fn local_proxy_url(&self, kind: &str, site_key: &str) -> String {
        local_proxy_url(self.port, kind, site_key)
    }

    pub fn wrap_tg_web_image(&self, raw_url: &str) -> String {
        let trimmed = raw_url.trim();
        if trimmed.is_empty()
            || (!trimmed.starts_with("http://") && !trimmed.starts_with("https://"))
            || trimmed.starts_with("http://127.0.0.1:")
            || trimmed.starts_with("http://localhost:")
        {
            return trimmed.to_string();
        }
        let mut headers = HashMap::new();
        headers.insert("Referer".to_string(), "https://t.me/".to_string());
        self.register_image(ProxyTicket {
            url: trimmed.to_string(),
            headers,
            ..Default::default()
        })
    }

    pub fn wrap_tg_web_video(&self, raw_url: &str) -> String {
        let trimmed = raw_url.trim();
        if trimmed.is_empty()
            || (!trimmed.starts_with("http://") && !trimmed.starts_with("https://"))
            || trimmed.starts_with("http://127.0.0.1:")
            || trimmed.starts_with("http://localhost:")
        {
            return trimmed.to_string();
        }
        let mut headers = HashMap::new();
        headers.insert("Referer".to_string(), "https://t.me/".to_string());
        self.register_stream(ProxyTicket {
            url: trimmed.to_string(),
            headers,
            format: "mp4".to_string(),
            ..Default::default()
        })
    }


    async fn send_upstream_with_retry(
        &self,
        method: reqwest::Method,
        url: &str,
        headers: &HashMap<String, String>,
        incoming: &HeaderMap,
        identity_encoding: bool,
        max_attempts: usize,
    ) -> Result<reqwest::Response, reqwest::Error> {
        let attempts = max_attempts.max(1);
        let mut last_err = None;
        let active_client = self.client.read().clone();
        let manual_proxy = crate::net_proxy::is_manual_proxy_active();
        for attempt in 0..attempts {
            let req = apply_headers_ext(
                active_client.request(method.clone(), url),
                headers,
                incoming,
                identity_encoding,
            );
            match req.send().await {
                Ok(resp) => {
                    let code = resp.status().as_u16();
                    if matches!(code, 502..=504) && attempt + 1 < attempts {
                        tokio::time::sleep(std::time::Duration::from_millis(200 * (attempt as u64 + 1)))
                            .await;
                        continue;
                    }
                    return Ok(resp);
                }
                Err(e) => {
                    // Only fall back to direct when using ambient env/system proxy (in case a stale HTTP_PROXY
                    // was left behind); when the user explicitly chose manual proxy, surface proxy errors cleanly.
                    if e.is_connect() && !manual_proxy {
                        let direct_req = apply_headers_ext(
                            self.direct_client.request(method.clone(), url),
                            headers,
                            incoming,
                            identity_encoding,
                        );
                        if let Ok(resp) = direct_req.send().await {
                            let code = resp.status().as_u16();
                            if !matches!(code, 502..=504) || attempt + 1 >= attempts {
                                return Ok(resp);
                            }
                        }
                    }
                    last_err = Some(e);
                    if attempt + 1 < attempts {
                        tokio::time::sleep(std::time::Duration::from_millis(150 * (attempt as u64 + 1)))
                            .await;
                    }
                }
            }
        }
        Err(last_err.expect("send_upstream_with_retry ran >= 1 attempt"))
    }

    pub fn register_stream(&self, ticket: ProxyTicket) -> String {
        let token = uuid::Uuid::new_v4().simple().to_string();
        let is_hls = ticket.format.eq_ignore_ascii_case("hls")
            || ticket.inline_manifest.is_some()
            || ticket.hls_key_bytes.is_some()
            || ticket.url.to_ascii_lowercase().contains(".m3u8");
        let ext = if is_hls {
            ".m3u8"
        } else if ticket.cenc_key.as_ref().is_some_and(|k| !k.is_empty())
            || ticket.format.eq_ignore_ascii_case("mp4")
            || ticket.url.to_ascii_lowercase().contains(".mp4")
        {
            ".mp4"
        } else {
            ""
        };
        // Stream tickets live in their own LRU table so browsing hundreds/thousands of images
        // can NEVER evict active or prebuffered playback tokens!
        self.stream_tickets.write().insert(token.clone(), ticket);
        format!("http://127.0.0.1:{}/stream/{}{}", self.port, token, ext)
    }

    pub fn register_image(&self, ticket: ProxyTicket) -> String {
        let dedup_key = format!("{}|{:?}|{:?}", ticket.url, ticket.headers, ticket.image_transform);
        if let Some(existing_token) = self.image_dedup.read().get(&dedup_key).cloned() {
            if self.image_tickets.read().contains_key(&existing_token) {
                return format!("http://127.0.0.1:{}/image/{}", self.port, existing_token);
            }
        }
        let token = uuid::Uuid::new_v4().simple().to_string();
        self.image_tickets.write().insert(token.clone(), ticket);
        let mut dmap = self.image_dedup.write();
        if dmap.len() > IMAGE_TICKETS_MAX {
            dmap.clear();
        }
        dmap.insert(dedup_key, token.clone());
        format!("http://127.0.0.1:{}/image/{}", self.port, token)
    }

    pub fn original_url_for_proxied(&self, proxied: &str) -> Option<String> {
        let token = extract_image_token(proxied)?;
        self.image_tickets.read().peek(&token).map(|t| t.url.clone())
    }

    pub fn clear_prefetch_caches(&self) {
        self.cenc_cache.write().clear();
        self.hls_cache.write().clear();
        self.seg_cache.write().clear();
        self.head_cache.write().clear();
    }

    /// Background concurrent comic image prefetch into the bounded Rust LRU byte cache.
    /// Deduplicates already-cached and in-flight tokens and caps upstream concurrency.
    pub fn prefetch_images(&self, urls: Vec<String>) -> usize {
        let mut queued = 0usize;
        for raw in urls.into_iter().take(16) {
            let Some(token) = extract_image_token(&raw) else {
                continue;
            };
            if self.image_cache.read().contains(&token)
                || self.image_in_flight.read().contains_key(&token)
                || !self.image_tickets.read().contains_key(&token)
            {
                continue;
            }
            let srv = self.clone();
            queued += 1;
            tokio::spawn(async move {
                let Ok(_permit) = srv.image_prefetch_sem.clone().acquire_owned().await else {
                    return;
                };
                if srv.image_cache.read().contains(&token) {
                    return;
                }
                let _ = srv.fetch_or_get_image(&token).await;
            });
        }
        queued
    }

    async fn fetch_or_get_image(&self, token: &str) -> Result<(String, Bytes, bool), (StatusCode, String)> {
        if let Some((ct, bytes)) = self.image_cache.write().get(token) {
            return Ok((ct, bytes, true));
        }
        let Some(ticket) = self.image_tickets.write().get_cloned(token) else {
            return Err((StatusCode::NOT_FOUND, "image token expired".to_string()));
        };

        let existing_rx = {
            let mut map = self.image_in_flight.write();
            if let Some(tx) = map.get(token) {
                Some(tx.subscribe())
            } else {
                let (tx, _) = broadcast::channel(1);
                map.insert(token.to_string(), tx);
                None
            }
        };

        if let Some(mut rx) = existing_rx {
            if let Some((ct, bytes)) = self.image_cache.write().get(token) {
                return Ok((ct, bytes, true));
            }
            return match rx.recv().await {
                Ok(Ok((ct, bytes))) => Ok((ct, bytes, true)),
                Ok(Err(msg)) => Err((StatusCode::BAD_GATEWAY, msg)),
                Err(_) => {
                    if let Some((ct, bytes)) = self.image_cache.write().get(token) {
                        Ok((ct, bytes, true))
                    } else {
                        Err((StatusCode::BAD_GATEWAY, "image prefetch interrupted".to_string()))
                    }
                }
            };
        }

        let _guard = ImageInFlightGuard {
            map: self.image_in_flight.clone(),
            token: token.to_string(),
        };

        let fetched: ImageFetchResult = async {
            let mut fetched = None;
            let mut last_error = String::new();
            let active_client = self.client.read().clone();
            for attempt in 0..3 {
                let req = apply_headers(active_client.get(&ticket.url), &ticket.headers, &HeaderMap::new());
                let resp = match req.send().await {
                    Ok(r) if r.status().is_success() => r,
                    Ok(r) => {
                        last_error = format!("upstream HTTP {}", r.status());
                        if attempt < 2 {
                            continue;
                        }
                        return Err(last_error);
                    }
                    Err(e) => {
                        last_error = e.to_string();
                        if attempt < 2 {
                            continue;
                        }
                        return Err(last_error);
                    }
                };
                if let Some(len) = resp.content_length() {
                    if len > 25 * 1024 * 1024 {
                        return Err("image exceeds 25MB limit".to_string());
                    }
                }
                let ct = resp
                    .headers()
                    .get(header::CONTENT_TYPE)
                    .and_then(|v| v.to_str().ok())
                    .unwrap_or("image/jpeg")
                    .to_string();
                let data = match resp.bytes().await {
                    Ok(b) => b.to_vec(),
                    Err(e) => {
                        last_error = e.to_string();
                        if attempt < 2 {
                            continue;
                        }
                        return Err(last_error);
                    }
                };
                let head = String::from_utf8_lossy(&data[..data.len().min(64)]).to_ascii_lowercase();
                let challenge = ct.to_ascii_lowercase().contains("text/html")
                    || head.contains("<!doctype")
                    || head.contains("<html");
                if challenge {
                    last_error = "image upstream returned HTML challenge".to_string();
                    if attempt < 2 {
                        continue;
                    }
                    return Err(last_error);
                }
                fetched = Some((ct, data));
                break;
            }
            let (mut ct, mut data) = fetched.ok_or_else(|| {
                if last_error.is_empty() {
                    "image load failed".to_string()
                } else {
                    last_error
                }
            })?;
            if data.len() > 25 * 1024 * 1024 {
                return Err("image exceeds 25MB limit".to_string());
            }
            if let Some(ref tf) = ticket.image_transform {
                let kind = tf.get("type").and_then(|v| v.as_str()).unwrap_or("");
                if kind == "stripes" {
                    let segs = tf.get("segments").and_then(|v| v.as_u64()).unwrap_or(10) as u32;
                    if let Ok(fixed) = descramble_stripes(&data, segs) {
                        data = fixed;
                        ct = "image/jpeg".to_string();
                    }
                } else if kind == "aes" {
                    let mode = tf.get("mode").and_then(|v| v.as_str()).unwrap_or("cbc");
                    let k_str = tf.get("key").and_then(|v| v.as_str()).unwrap_or("");
                    let iv_str = tf.get("iv").and_then(|v| v.as_str());
                    let key_enc = tf.get("keyEncoding").and_then(|v| v.as_str()).unwrap_or("utf8");
                    let data_enc = tf.get("encoding").and_then(|v| v.as_str()).unwrap_or("raw");
                    let padding = tf.get("padding").and_then(|v| v.as_str()).unwrap_or("pkcs7") != "none";
                    let input_bytes = if data_enc == "base64" {
                        decode_bytes(&String::from_utf8_lossy(&data), Some("base64")).unwrap_or(data.clone())
                    } else {
                        data.clone()
                    };
                    if let Ok(key) = decode_bytes(k_str, Some(key_enc)) {
                        let iv = iv_str.and_then(|s| decode_bytes(s, Some(key_enc)).ok());
                        if let Ok(dec) = aes_crypt(false, mode, &key, iv.as_deref(), &input_bytes, padding) {
                            data = dec;
                        }
                    }
                } else if kind == "xor" {
                    let key = tf.get("key").and_then(|v| v.as_str()).unwrap_or("").as_bytes();
                    let cap = tf.get("maxBytes").and_then(|v| v.as_u64()).map(|n| n as usize);
                    apply_xor_transform(&mut data, key, cap);
                }
            } else {
                // Legacy CoverCrypto fallback for older plugins that omit explicit coverTransform.
                // 黄果 v1.1.4 and older only declare AES for pic.drleao.cn / *.qnlycc.cn, so the new
                // AI CDN host (pic.gwvoos.com) arrives here as raw ciphertext and must be decoded natively.
                let lower_u = ticket.url.to_ascii_lowercase();
                if is_ai_aes_cover(&lower_u) {
                    if data.len() >= 16 && data.len() % 16 == 0 {
                        if let Ok(dec) =
                            aes_crypt(false, "cbc", AI_COVER_KEY, Some(AI_COVER_IV), &data, false)
                        {
                            data = dec;
                            ct = "image/jpeg".to_string();
                        }
                    }
                } else if is_legacy_xor_cover(&lower_u) {
                    apply_xor_transform(&mut data, b"2019ysapp7527", Some(100));
                }
            }
            Ok((ct, Bytes::from(data)))
        }
        .await;

        if let Ok((ref ct, ref bytes)) = fetched {
            self.image_cache
                .write()
                .insert(token.to_string(), ct.clone(), bytes.clone());
        }
        if let Some(tx) = self.image_in_flight.write().remove(token) {
            let _ = tx.send(fetched.clone());
        }
        match fetched {
            Ok((ct, bytes)) => Ok((ct, bytes, false)),
            Err(msg) => Err((StatusCode::BAD_GATEWAY, msg)),
        }
    }

    /// Deduplicated CENC-CTR MP4 fetch + AES-128-CTR decryption shared between `prefetch_stream`
    /// and `handle_stream` so concurrent opens/prefetches never race or double-download the same episode.
    async fn fetch_or_decrypt_cenc(
        &self,
        token: &str,
        ticket: &ProxyTicket,
        key_hex: &str,
    ) -> Result<Arc<Vec<u8>>, (StatusCode, String)> {
        if let Some(cached) = self.cenc_cache.write().get_cloned(token) {
            return Ok(cached);
        }

        let existing_rx = {
            let mut map = self.cenc_in_flight.write();
            if let Some(tx) = map.get(token) {
                Some(tx.subscribe())
            } else {
                let (tx, _) = broadcast::channel(4);
                map.insert(token.to_string(), tx);
                None
            }
        };

        if let Some(mut rx) = existing_rx {
            if let Some(cached) = self.cenc_cache.write().get_cloned(token) {
                return Ok(cached);
            }
            return match rx.recv().await {
                Ok(Ok(clear)) => Ok(clear),
                Ok(Err(msg)) => Err((StatusCode::BAD_GATEWAY, msg)),
                Err(_) => {
                    if let Some(cached) = self.cenc_cache.write().get_cloned(token) {
                        Ok(cached)
                    } else {
                        Err((StatusCode::BAD_GATEWAY, "CENC 预加载中断".to_string()))
                    }
                }
            };
        }

        let _guard = CencInFlightGuard {
            map: self.cenc_in_flight.clone(),
            token: token.to_string(),
        };

        let fetched: CencFetchResult = async {
            let mut last_err = String::new();
            let mut downloaded: Option<Vec<u8>> = None;
            for attempt in 0..2 {
                let resp = match self
                    .send_upstream_with_retry(
                        reqwest::Method::GET,
                        &ticket.url,
                        &ticket.headers,
                        &HeaderMap::new(),
                        true,
                        3,
                    )
                    .await
                {
                    Ok(r) if r.status().is_success() => r,
                    Ok(r) => {
                        return Err(format!("上游返回 HTTP {}", r.status().as_u16()));
                    }
                    Err(e) => {
                        last_err = format!("上游连接失败: {}", e);
                        if attempt == 0 {
                            continue;
                        }
                        return Err(last_err);
                    }
                };
                match resp.bytes().await {
                    Ok(b) if !b.is_empty() => {
                        downloaded = Some(b.to_vec());
                        break;
                    }
                    Ok(_) => {
                        last_err = "上游返回空视频数据".to_string();
                        if attempt == 0 {
                            continue;
                        }
                        return Err(last_err);
                    }
                    Err(e) => {
                        last_err = format!("上游读取视频流中断: {}", e);
                        if attempt == 0 {
                            continue;
                        }
                        return Err(last_err);
                    }
                }
            }
            let mut data = downloaded.ok_or_else(|| {
                if last_err.is_empty() {
                    "上游视频下载失败".to_string()
                } else {
                    last_err
                }
            })?;
            let key_owned = key_hex.to_string();
            let decrypted = tokio::task::spawn_blocking(move || -> Result<Vec<u8>, String> {
                decrypt_cenc_mp4(&mut data, &key_owned)?;
                Ok(data)
            })
            .await
            .map_err(|e| format!("CENC 解密线程异常: {}", e))?
            .map_err(|e| format!("CENC 解密失败: {}", e))?;
            Ok(Arc::new(decrypted))
        }
        .await;

        if let Ok(ref clear) = fetched {
            self.cenc_cache.write().insert(token.to_string(), clear.clone());
        }
        if let Some(tx) = self.cenc_in_flight.write().remove(token) {
            let _ = tx.send(fetched.clone());
        }
        match fetched {
            Ok(clear) => Ok(clear),
            Err(msg) => {
                let status = if msg.starts_with("CENC 解密") {
                    StatusCode::INTERNAL_SERVER_ERROR
                } else {
                    StatusCode::BAD_GATEWAY
                };
                Err((status, msg))
            }
        }
    }

    /// Background pre-buffering for upcoming episodes (CENC MP4 full decrypt, HLS playlist + first 3 segments,
    /// or first 4MB head of direct MP4) so episode switching on Windows & macOS is instant.
    pub async fn prefetch_stream(&self, url_or_token: &str) {
        let Some(token) = extract_stream_token(url_or_token) else {
            return;
        };
        let Some(ticket) = self.stream_tickets.write().get_cloned(&token) else {
            return;
        };
        {
            let mut guard = self.in_flight.write();
            if !guard.insert(token.clone()) {
                return;
            }
        }
        let srv = self.clone();
        let tok_cleanup = token.clone();
        let _ = async move {
            let effective_hls_key = if ticket.hls_key_bytes.is_some() {
                Some(format!("http://127.0.0.1:{}/key/{}", srv.port, token))
            } else {
                ticket.hls_key_override.clone()
            };
            let is_hls = ticket.format.eq_ignore_ascii_case("hls")
                || ticket.inline_manifest.is_some()
                || ticket.hls_key_bytes.is_some()
                || ticket.url.to_ascii_lowercase().contains(".m3u8");

            // 1) HLS pre-buffer: playlist + first 3 segments
            if is_hls {
                let cached_hls = { srv.hls_cache.write().get_cloned(&token) };
                let rewritten = if let Some(cached) = cached_hls {
                    cached
                } else if let Some(ref inline) = ticket.inline_manifest {
                    if let Ok(base_url) = Url::parse(&ticket.url) {
                        let rw =
                            rewrite_m3u8(inline, &base_url, srv.port, &token, effective_hls_key.as_deref());
                        srv.hls_cache.write().insert(token.clone(), rw.clone());
                        rw
                    } else {
                        return;
                    }
                } else {
                    let Ok(resp) = srv
                        .send_upstream_with_retry(
                            reqwest::Method::GET,
                            &ticket.url,
                            &ticket.headers,
                            &HeaderMap::new(),
                            false,
                            2,
                        )
                        .await
                    else {
                        return;
                    };
                    if !resp.status().is_success() {
                        return;
                    }
                    let final_url = resp.url().clone();
                    let Ok(raw) = resp.bytes().await else { return };
                    let decoded = if is_png(&raw) {
                        unwrap_roud_png(&raw, 32 << 20)
                    } else {
                        raw.to_vec()
                    };
                    let text = String::from_utf8_lossy(&decoded);
                    let rw = rewrite_m3u8(&text, &final_url, srv.port, &token, effective_hls_key.as_deref());
                    srv.hls_cache.write().insert(token.clone(), rw.clone());
                    rw
                };

                // Prefetch first 3 media segments into seg_cache
                let seg_urls: Vec<String> = rewritten
                    .lines()
                    .filter(|l| l.contains("/seg/") && l.contains("?u="))
                    .filter_map(|l| {
                        let idx = l.find("?u=")?;
                        let encoded = &l[idx + 3..];
                        url::form_urlencoded::parse(format!("u={}", encoded).as_bytes())
                            .next()
                            .map(|(_, v)| v.into_owned())
                    })
                    .take(3)
                    .collect();

                for su in seg_urls {
                    if !is_safe_playback_url(&su, false) {
                        continue;
                    }
                    let cache_key = format!("{}|{}", token, su);
                    if srv.seg_cache.read().contains_key(&cache_key) {
                        continue;
                    }
                    let Ok(resp) = srv
                        .send_upstream_with_retry(
                            reqwest::Method::GET,
                            &su,
                            &ticket.headers,
                            &HeaderMap::new(),
                            true,
                            2,
                        )
                        .await
                    else {
                        continue;
                    };
                    if !resp.status().is_success() {
                        continue;
                    }
                    let ct = resp
                        .headers()
                        .get(header::CONTENT_TYPE)
                        .and_then(|v| v.to_str().ok())
                        .unwrap_or("video/mp2t")
                        .to_string();
                    let Ok(raw) = resp.bytes().await else { continue };
                    if raw.len() > 16 * 1024 * 1024 {
                        continue;
                    }
                    let lower_u = su.to_ascii_lowercase();
                    let might_transform = lower_u.contains(".png")
                        || ct.to_ascii_lowercase().contains("png")
                        || ticket.strip_fake_header;
                    let (final_ct, final_bytes) = if might_transform {
                        let unwrapped = if is_png(&raw) {
                            unwrap_roud_png(&raw, 32 << 20)
                        } else {
                            raw.to_vec()
                        };
                        let body = if ticket.strip_fake_header {
                            strip_fake_ts_header(&unwrapped).to_vec()
                        } else {
                            unwrapped
                        };
                        ("video/mp2t".to_string(), Bytes::from(body))
                    } else {
                        (ct, raw)
                    };
                    srv.seg_cache.write().insert(cache_key, (final_ct, final_bytes));
                }
                return;
            }

            // 2) CENC-CTR MP4 pre-buffer: fetch + decrypt full short drama episode (shared with handle_stream)
            if let Some(ref key_hex) = ticket.cenc_key {
                if !key_hex.is_empty() {
                    let _ = srv.fetch_or_decrypt_cenc(&token, &ticket, key_hex).await;
                    return;
                }
            }

            // 3) Direct MP4/FLV pre-buffer: fetch first 4MB via Range request
            if srv.head_cache.read().contains_key(&token) {
                return;
            }
            let mut range_hdrs = HeaderMap::new();
            if let Ok(hv) = HeaderValue::from_str(&format!("bytes=0-{}", HEAD_PREFETCH_BYTES - 1)) {
                range_hdrs.insert(header::RANGE, hv);
            }
            let Ok(resp) = srv
                .send_upstream_with_retry(
                    reqwest::Method::GET,
                    &ticket.url,
                    &ticket.headers,
                    &range_hdrs,
                    true,
                    2,
                )
                .await
            else {
                return;
            };
            let status = resp.status();
            if !status.is_success() {
                return;
            }
            let ct = resp
                .headers()
                .get(header::CONTENT_TYPE)
                .and_then(|v| v.to_str().ok())
                .unwrap_or("video/mp4")
                .to_string();
            let ct_low = ct.to_ascii_lowercase();
            // Do NOT cache playlists or error pages (HTML/JSON/XML) inside MP4 head_cache!
            if ct_low.contains("mpegurl")
                || ct_low.starts_with("text/")
                || ct_low.contains("html")
                || ct_low.contains("json")
                || ct_low.contains("xml")
                || ct_low.contains("javascript")
            {
                return;
            }
            let total_len = parse_content_range_total(resp.headers()).or_else(|| {
                if status == reqwest::StatusCode::OK {
                    resp.headers()
                        .get(header::CONTENT_LENGTH)
                        .and_then(|v| v.to_str().ok())
                        .and_then(|s| s.parse::<u64>().ok())
                } else {
                    None
                }
            });
            // If server ignored Range (200 OK) on a huge file > 12MB, read only first 4MB then drop stream
            let mut buf = Vec::with_capacity(
                HEAD_PREFETCH_BYTES.min(total_len.unwrap_or(HEAD_PREFETCH_BYTES as u64) as usize),
            );
            let mut stream = resp.bytes_stream();
            let cap = if status == reqwest::StatusCode::OK
                && total_len.is_some_and(|t| (t as usize) <= FULL_SMALL_MP4_CAP)
            {
                FULL_SMALL_MP4_CAP
            } else {
                HEAD_PREFETCH_BYTES
            };
            let mut truncated = false;
            while let Some(chunk) = stream.next().await {
                let Ok(b) = chunk else { return };
                if buf.len() + b.len() > cap {
                    let take = cap.saturating_sub(buf.len());
                    buf.extend_from_slice(&b[..take]);
                    truncated = true;
                    break;
                }
                buf.extend_from_slice(&b);
            }
            if buf.is_empty() {
                return;
            }
            // Reject disguised WAF/HTML/JSON error bodies even if Content-Type was application/octet-stream
            if let Some(&first_non_ws) = buf.iter().find(|b| !b.is_ascii_whitespace()) {
                if first_non_ws == b'<' || first_non_ws == b'{' {
                    return;
                }
            }
            let is_complete = !truncated
                && (status == reqwest::StatusCode::OK || total_len.is_some_and(|t| buf.len() as u64 >= t));
            srv.head_cache.write().insert(
                token.clone(),
                PrefetchedHead {
                    bytes: Arc::new(buf),
                    total_len,
                    content_type: ct,
                    is_complete,
                },
            );
        }
        .await;
        self.in_flight.write().remove(&tok_cleanup);
    }
}

fn extract_image_token(url_or_token: &str) -> Option<String> {
    let trimmed = url_or_token.trim();
    if trimmed.is_empty() {
        return None;
    }
    let raw = if let Some(idx) = trimmed.find("/image/") {
        &trimmed[idx + 7..]
    } else if !trimmed.contains("://") && !trimmed.contains('/') {
        trimmed
    } else {
        return None;
    };
    let clean = raw.split(['?', '#', '/']).next().unwrap_or("").trim();
    if clean.is_empty() {
        None
    } else {
        Some(clean.to_string())
    }
}

fn extract_stream_token(url_or_token: &str) -> Option<String> {
    let trimmed = url_or_token.trim();
    if trimmed.is_empty() {
        return None;
    }
    let raw = if let Some(idx) = trimmed.find("/stream/") {
        &trimmed[idx + 8..]
    } else {
        trimmed
    };
    let clean = raw
        .split(['?', '#', '/'])
        .next()
        .unwrap_or("")
        .split('.')
        .next()
        .unwrap_or("")
        .trim();
    if clean.is_empty() {
        None
    } else {
        Some(clean.to_string())
    }
}

fn parse_content_range_total(headers: &HeaderMap) -> Option<u64> {
    let cr = headers.get(header::CONTENT_RANGE)?.to_str().ok()?;
    let slash = cr.rfind('/')?;
    cr[slash + 1..].trim().parse::<u64>().ok()
}

fn parse_content_range_span(headers: &HeaderMap) -> Option<(u64, u64, u64)> {
    let cr = headers.get(header::CONTENT_RANGE)?.to_str().ok()?;
    let rest = cr.trim().strip_prefix("bytes ")?;
    let (range_part, total_part) = rest.split_once('/')?;
    let (start_s, end_s) = range_part.split_once('-')?;
    let start = start_s.trim().parse::<u64>().ok()?;
    let end = end_s.trim().parse::<u64>().ok()?;
    let total = total_part.trim().parse::<u64>().ok()?;
    Some((start, end, total))
}

#[derive(Deserialize)]
struct SegQuery {
    u: String,
    #[serde(default)]
    pl: Option<u8>,
}

const DEFAULT_BROWSER_UA: &str =
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

fn apply_headers(
    req: reqwest::RequestBuilder,
    headers: &HashMap<String, String>,
    incoming: &HeaderMap,
) -> reqwest::RequestBuilder {
    apply_headers_ext(req, headers, incoming, false)
}

fn apply_headers_ext(
    mut req: reqwest::RequestBuilder,
    headers: &HashMap<String, String>,
    incoming: &HeaderMap,
    identity_encoding: bool,
) -> reqwest::RequestBuilder {
    let mut has_ua = false;
    let mut has_accept = false;
    let mut has_accept_encoding = false;
    for (k, v) in headers {
        if k.eq_ignore_ascii_case("host") {
            continue;
        }
        if k.eq_ignore_ascii_case("user-agent") {
            has_ua = true;
        } else if k.eq_ignore_ascii_case("accept") {
            has_accept = true;
        } else if k.eq_ignore_ascii_case("accept-encoding") {
            has_accept_encoding = true;
        }
        if let (Ok(hn), Ok(hv)) = (HeaderName::from_bytes(k.as_bytes()), HeaderValue::from_str(v)) {
            req = req.header(hn, hv);
        }
    }
    if !has_ua {
        req = req.header(header::USER_AGENT, DEFAULT_BROWSER_UA);
    }
    if !has_accept {
        req = req.header(header::ACCEPT, "*/*");
    }
    if identity_encoding && !has_accept_encoding {
        req = req.header(header::ACCEPT_ENCODING, "identity");
    }
    if let Some(range) = incoming.get(header::RANGE) {
        req = req.header(header::RANGE, range.clone());
    }
    req
}

async fn handle_stream(
    State(srv): State<ProxyServer>,
    method: Method,
    Path(raw_token): Path<String>,
    incoming: HeaderMap,
) -> Response {
    let token = raw_token.split('.').next().unwrap_or(&raw_token).to_string();
    let Some(ticket) = srv.stream_tickets.write().get_cloned(&token) else {
        srv.record_stream_error(&token, StatusCode::NOT_FOUND, "本地代理流令牌已失效", None);
        return Response::builder()
            .status(StatusCode::NOT_FOUND)
            .body(Body::from("stream token expired"))
            .unwrap();
    };
    let is_head = method == Method::HEAD;

    let effective_hls_key = if ticket.hls_key_bytes.is_some() {
        Some(format!("http://127.0.0.1:{}/key/{}", srv.port, token))
    } else {
        ticket.hls_key_override.clone()
    };

    // Case 0: Inline pre-resolved HLS manifest (avoids redundant upstream fetch)
    if let Some(ref inline) = ticket.inline_manifest {
        if let Ok(base_url) = Url::parse(&ticket.url) {
            let rewritten = rewrite_m3u8(inline, &base_url, srv.port, &token, effective_hls_key.as_deref());
            srv.clear_stream_error(&token);
            return Response::builder()
                .status(StatusCode::OK)
                .header(
                    header::CONTENT_TYPE,
                    "application/vnd.apple.mpegurl; charset=utf-8",
                )
                .header(header::CONTENT_LENGTH, rewritten.len().to_string())
                .body(if is_head {
                    Body::empty()
                } else {
                    Body::from(rewritten)
                })
                .unwrap();
        }
    }

    // Case 1: HLS playlist rewriting (checked BEFORE CENC so HLS+AES-128 never hits MP4 CENC decrypt!)
    let is_hls = ticket.format.eq_ignore_ascii_case("hls")
        || ticket.hls_key_bytes.is_some()
        || ticket.url.to_ascii_lowercase().contains(".m3u8");
    if is_hls {
        let cached_hls = { srv.hls_cache.write().get_cloned(&token) };
        if let Some(cached) = cached_hls {
            srv.clear_stream_error(&token);
            return Response::builder()
                .status(StatusCode::OK)
                .header(
                    header::CONTENT_TYPE,
                    "application/vnd.apple.mpegurl; charset=utf-8",
                )
                .header(header::CONTENT_LENGTH, cached.len().to_string())
                .body(if is_head {
                    Body::empty()
                } else {
                    Body::from(cached)
                })
                .unwrap();
        }
        let resp = match srv
            .send_upstream_with_retry(
                reqwest::Method::GET,
                &ticket.url,
                &ticket.headers,
                &HeaderMap::new(),
                false,
                3,
            )
            .await
        {
            Ok(r) if r.status().is_success() => r,
            Ok(r) => {
                let detail = format!("上游 HLS 返回 HTTP {}", r.status().as_u16());
                srv.record_stream_error(&token, StatusCode::BAD_GATEWAY, &detail, Some(&ticket.url));
                return Response::builder()
                    .status(StatusCode::BAD_GATEWAY)
                    .body(Body::from(detail))
                    .unwrap();
            }
            Err(e) => {
                let detail = format!("上游 HLS 连接失败: {}", e);
                srv.record_stream_error(&token, StatusCode::BAD_GATEWAY, &detail, Some(&ticket.url));
                return Response::builder()
                    .status(StatusCode::BAD_GATEWAY)
                    .body(Body::from(detail))
                    .unwrap();
            }
        };
        let final_url = resp.url().clone();
        let raw_bytes = match resp.bytes().await {
            Ok(b) => b.to_vec(),
            Err(e) => {
                let detail = format!("读取上游 HLS 失败: {}", e);
                srv.record_stream_error(&token, StatusCode::BAD_GATEWAY, &detail, Some(&ticket.url));
                return Response::builder()
                    .status(StatusCode::BAD_GATEWAY)
                    .body(Body::from(detail))
                    .unwrap();
            }
        };
        let decoded = if is_png(&raw_bytes) {
            unwrap_roud_png(&raw_bytes, 32 << 20)
        } else {
            raw_bytes
        };
        let text = String::from_utf8_lossy(&decoded);
        let rewritten = rewrite_m3u8(&text, &final_url, srv.port, &token, effective_hls_key.as_deref());
        srv.hls_cache.write().insert(token.clone(), rewritten.clone());
        srv.clear_stream_error(&token);
        return Response::builder()
            .status(StatusCode::OK)
            .header(
                header::CONTENT_TYPE,
                "application/vnd.apple.mpegurl; charset=utf-8",
            )
            .header(header::CONTENT_LENGTH, rewritten.len().to_string())
            .body(if is_head {
                Body::empty()
            } else {
                Body::from(rewritten)
            })
            .unwrap();
    }

    // Case 2: CENC-CTR MP4 decryption (deduplicated with prefetch, cached in LRU, supports Range & fast HEAD)
    if let Some(ref key_hex) = ticket.cenc_key {
        if !key_hex.is_empty() {
            if is_head {
                if let Some(cached) = srv.cenc_cache.write().get_cloned(&token) {
                    srv.clear_stream_error(&token);
                    return serve_bytes_range(&cached, "video/mp4", &incoming, true);
                }
                // CENC decrypt is strictly in-place (identical byte length), so upstream HEAD answers instantly.
                if let Ok(resp) = srv
                    .send_upstream_with_retry(
                        reqwest::Method::HEAD,
                        &ticket.url,
                        &ticket.headers,
                        &HeaderMap::new(),
                        true,
                        2,
                    )
                    .await
                {
                    if resp.status().is_success() {
                        let mut b = Response::builder()
                            .status(StatusCode::OK)
                            .header(header::CONTENT_TYPE, "video/mp4")
                            .header(header::ACCEPT_RANGES, "bytes");
                        if let Some(cl) = resp.headers().get(header::CONTENT_LENGTH) {
                            b = b.header(header::CONTENT_LENGTH, cl.clone());
                        }
                        srv.clear_stream_error(&token);
                        return b.body(Body::empty()).unwrap();
                    }
                }
            }
            match srv.fetch_or_decrypt_cenc(&token, &ticket, key_hex).await {
                Ok(clear) => {
                    srv.clear_stream_error(&token);
                    return serve_bytes_range(&clear, "video/mp4", &incoming, is_head);
                }
                Err((status, msg)) => {
                    srv.record_stream_error(&token, status, &msg, Some(&ticket.url));
                    return Response::builder().status(status).body(Body::from(msg)).unwrap();
                }
            }
        }
    }

    // Case 3: Direct streaming passthrough with RAM head pre-buffer cache + Range support
    let cached_head = { srv.head_cache.write().get_cloned(&token) };
    if let Some(head) = cached_head {
        if head.is_complete {
            srv.clear_stream_error(&token);
            return serve_bytes_range(&head.bytes, &head.content_type, &incoming, is_head);
        }
        if is_head {
            if let Some(total) = head.total_len {
                srv.clear_stream_error(&token);
                return Response::builder()
                    .status(StatusCode::OK)
                    .header(header::CONTENT_TYPE, &head.content_type)
                    .header(header::ACCEPT_RANGES, "bytes")
                    .header(header::CONTENT_LENGTH, total.to_string())
                    .body(Body::empty())
                    .unwrap();
            }
        }
        let head_len = head.bytes.len() as u64;
        let range_spec = incoming
            .get(header::RANGE)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.strip_prefix("bytes="));
        if let Some(spec) = range_spec {
            let mut parts = spec.split('-');
            let start = parts.next().and_then(|s| s.parse::<u64>().ok());
            let end = parts.next().and_then(|s| s.parse::<u64>().ok());
            if let (Some(s), Some(e)) = (start, end) {
                if s <= e && e < head_len {
                    let slice = Bytes::copy_from_slice(&head.bytes[s as usize..=e as usize]);
                    let mut b = Response::builder()
                        .status(StatusCode::PARTIAL_CONTENT)
                        .header(header::CONTENT_TYPE, &head.content_type)
                        .header(header::ACCEPT_RANGES, "bytes")
                        .header(header::CONTENT_LENGTH, slice.len().to_string());
                    if let Some(total) = head.total_len {
                        b = b.header(header::CONTENT_RANGE, format!("bytes {}-{}/{}", s, e, total));
                    }
                    srv.clear_stream_error(&token);
                    return b
                        .body(if is_head { Body::empty() } else { Body::from(slice) })
                        .unwrap();
                }
            } else if let (Some(s), None) = (start, end) {
                if !is_head && s < head_len {
                    if let Some(total) = head.total_len {
                        if total > head_len {
                            let prefix = Bytes::copy_from_slice(&head.bytes[s as usize..]);
                            let mut tail_hdrs = HeaderMap::new();
                            if let Ok(hv) = HeaderValue::from_str(&format!("bytes={}-", head_len)) {
                                tail_hdrs.insert(header::RANGE, hv);
                            }
                            if let Ok(tail_resp) = srv
                                .send_upstream_with_retry(
                                    reqwest::Method::GET,
                                    &ticket.url,
                                    &ticket.headers,
                                    &tail_hdrs,
                                    true,
                                    2,
                                )
                                .await
                            {
                                let expected_tail = total - head_len;
                                let tail_covers_rest = tail_resp.status()
                                    == reqwest::StatusCode::PARTIAL_CONTENT
                                    && (parse_content_range_span(tail_resp.headers()).is_some_and(
                                        |(ts, te, tt)| ts == head_len && te + 1 == total && tt == total,
                                    ) || tail_resp.content_length() == Some(expected_tail));
                                if tail_covers_rest {
                                    let combined = futures_util::stream::once(async move {
                                        Ok::<Bytes, reqwest::Error>(prefix)
                                    })
                                    .chain(tail_resp.bytes_stream());
                                    srv.clear_stream_error(&token);
                                    return Response::builder()
                                        .status(StatusCode::PARTIAL_CONTENT)
                                        .header(header::CONTENT_TYPE, &head.content_type)
                                        .header(header::ACCEPT_RANGES, "bytes")
                                        .header(header::CONTENT_LENGTH, (total - s).to_string())
                                        .header(
                                            header::CONTENT_RANGE,
                                            format!("bytes {}-{}/{}", s, total - 1, total),
                                        )
                                        .body(Body::from_stream(combined))
                                        .unwrap();
                                }
                            }
                        }
                    }
                }
            }
        } else if !is_head {
            if let Some(total) = head.total_len {
                if total > head_len {
                    let prefix = Bytes::copy_from_slice(&head.bytes);
                    let mut tail_hdrs = HeaderMap::new();
                    if let Ok(hv) = HeaderValue::from_str(&format!("bytes={}-", head_len)) {
                        tail_hdrs.insert(header::RANGE, hv);
                    }
                    if let Ok(tail_resp) = srv
                        .send_upstream_with_retry(
                            reqwest::Method::GET,
                            &ticket.url,
                            &ticket.headers,
                            &tail_hdrs,
                            true,
                            2,
                        )
                        .await
                    {
                        let expected_tail = total - head_len;
                        let tail_covers_rest = tail_resp.status() == reqwest::StatusCode::PARTIAL_CONTENT
                            && (parse_content_range_span(tail_resp.headers()).is_some_and(|(ts, te, tt)| {
                                ts == head_len && te + 1 == total && tt == total
                            }) || tail_resp.content_length() == Some(expected_tail));
                        if tail_covers_rest {
                            let combined =
                                futures_util::stream::once(
                                    async move { Ok::<Bytes, reqwest::Error>(prefix) },
                                )
                                .chain(tail_resp.bytes_stream());
                            srv.clear_stream_error(&token);
                            return Response::builder()
                                .status(StatusCode::OK)
                                .header(header::CONTENT_TYPE, &head.content_type)
                                .header(header::ACCEPT_RANGES, "bytes")
                                .header(header::CONTENT_LENGTH, total.to_string())
                                .body(Body::from_stream(combined))
                                .unwrap();
                        }
                    }
                }
            }
        }
    }

    if is_head {
        match srv
            .send_upstream_with_retry(
                reqwest::Method::HEAD,
                &ticket.url,
                &ticket.headers,
                &incoming,
                true,
                2,
            )
            .await
        {
            Ok(resp) if resp.status() != reqwest::StatusCode::METHOD_NOT_ALLOWED => {
                let status = StatusCode::from_u16(resp.status().as_u16()).unwrap_or(StatusCode::OK);
                if !status.is_success() {
                    srv.record_stream_error(
                        &token,
                        status,
                        &format!("上游返回 HTTP {}", status.as_u16()),
                        Some(&ticket.url),
                    );
                } else {
                    srv.clear_stream_error(&token);
                }
                let mut builder = Response::builder().status(status);
                for key in [
                    header::CONTENT_TYPE,
                    header::CONTENT_LENGTH,
                    header::CONTENT_RANGE,
                    header::ACCEPT_RANGES,
                ] {
                    if let Some(val) = resp.headers().get(&key) {
                        builder = builder.header(key, val.clone());
                    }
                }
                return builder.body(Body::empty()).unwrap();
            }
            _ => {}
        }
    }

    match srv
        .send_upstream_with_retry(
            reqwest::Method::GET,
            &ticket.url,
            &ticket.headers,
            &incoming,
            true,
            3,
        )
        .await
    {
        Ok(resp) => {
            let ct_low = resp
                .headers()
                .get(header::CONTENT_TYPE)
                .and_then(|v| v.to_str().ok())
                .unwrap_or("")
                .to_ascii_lowercase();
            // Auto-detect HLS playlists served from extensionless URLs (e.g. SOOP / dynamic CDN gateways)
            if resp.status().is_success() && ct_low.contains("mpegurl") {
                let final_url = resp.url().clone();
                let raw_bytes = match resp.bytes().await {
                    Ok(b) => b,
                    Err(e) => {
                        let detail = format!("读取上游播放列表失败: {}", e);
                        srv.record_stream_error(&token, StatusCode::BAD_GATEWAY, &detail, Some(&ticket.url));
                        return Response::builder()
                            .status(StatusCode::BAD_GATEWAY)
                            .body(Body::from(detail))
                            .unwrap();
                    }
                };
                let decoded = if is_png(&raw_bytes) {
                    unwrap_roud_png(&raw_bytes, 32 << 20)
                } else {
                    raw_bytes.to_vec()
                };
                let text = String::from_utf8_lossy(&decoded);
                if text.contains("#EXTM3U") {
                    let rewritten =
                        rewrite_m3u8(&text, &final_url, srv.port, &token, effective_hls_key.as_deref());
                    srv.clear_stream_error(&token);
                    return Response::builder()
                        .status(StatusCode::OK)
                        .header(
                            header::CONTENT_TYPE,
                            "application/vnd.apple.mpegurl; charset=utf-8",
                        )
                        .header(header::CONTENT_LENGTH, rewritten.len().to_string())
                        .body(if is_head {
                            Body::empty()
                        } else {
                            Body::from(rewritten)
                        })
                        .unwrap();
                }
                srv.clear_stream_error(&token);
                return Response::builder()
                    .status(StatusCode::OK)
                    .header(header::CONTENT_TYPE, ct_low)
                    .header(header::CONTENT_LENGTH, decoded.len().to_string())
                    .body(if is_head {
                        Body::empty()
                    } else {
                        Body::from(decoded)
                    })
                    .unwrap();
            }
            let status = StatusCode::from_u16(resp.status().as_u16()).unwrap_or(StatusCode::OK);
            if !status.is_success() {
                srv.record_stream_error(
                    &token,
                    status,
                    &format!("上游返回 HTTP {}", status.as_u16()),
                    Some(&ticket.url),
                );
            } else {
                srv.clear_stream_error(&token);
            }
            let mut builder = Response::builder().status(status);
            for key in [
                header::CONTENT_TYPE,
                header::CONTENT_LENGTH,
                header::CONTENT_RANGE,
                header::ACCEPT_RANGES,
            ] {
                if let Some(val) = resp.headers().get(&key) {
                    builder = builder.header(key, val.clone());
                }
            }
            if is_head {
                return builder.body(Body::empty()).unwrap();
            }
            let stream = resp.bytes_stream();
            builder.body(Body::from_stream(stream)).unwrap()
        }
        Err(e) => {
            let detail = format!("上游连接失败: {}", e);
            srv.record_stream_error(&token, StatusCode::BAD_GATEWAY, &detail, Some(&ticket.url));
            Response::builder()
                .status(StatusCode::BAD_GATEWAY)
                .body(Body::from(detail))
                .unwrap()
        }
    }
}

async fn handle_key(State(srv): State<ProxyServer>, Path(token): Path<String>) -> Response {
    let key = {
        srv.stream_tickets
            .write()
            .get_cloned(&token)
            .and_then(|t| t.hls_key_bytes)
    };
    let Some(bytes) = key else {
        srv.record_stream_error(&token, StatusCode::NOT_FOUND, "HLS 密钥令牌已失效", None);
        return Response::builder()
            .status(StatusCode::NOT_FOUND)
            .body(Body::from("hls key not found"))
            .unwrap();
    };
    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "application/octet-stream")
        .header(header::CONTENT_LENGTH, bytes.len().to_string())
        .body(Body::from(bytes))
        .unwrap()
}

async fn handle_segment(
    State(srv): State<ProxyServer>,
    Path(token): Path<String>,
    Query(q): Query<SegQuery>,
    incoming: HeaderMap,
) -> Response {
    let Some(ticket) = srv.stream_tickets.write().get_cloned(&token) else {
        srv.record_stream_error(&token, StatusCode::NOT_FOUND, "本地代理分片令牌已失效", None);
        return Response::builder()
            .status(StatusCode::NOT_FOUND)
            .body(Body::from("segment token expired"))
            .unwrap();
    };
    if !is_safe_playback_url(&q.u, false) {
        return Response::builder()
            .status(StatusCode::FORBIDDEN)
            .body(Body::from("blocked non-public segment target"))
            .unwrap();
    }
    let seg_cache_key = format!("{}|{}", token, q.u);
    if incoming.get(header::RANGE).is_none() {
        let cached_seg = { srv.seg_cache.write().get_cloned(&seg_cache_key) };
        if let Some((cached_ct, cached_bytes)) = cached_seg {
            return Response::builder()
                .status(StatusCode::OK)
                .header(header::CONTENT_TYPE, cached_ct)
                .header(header::CONTENT_LENGTH, cached_bytes.len().to_string())
                .body(Body::from(cached_bytes))
                .unwrap();
        }
    }
    let resp = match srv
        .send_upstream_with_retry(reqwest::Method::GET, &q.u, &ticket.headers, &incoming, true, 3)
        .await
    {
        Ok(r) => r,
        Err(e) => {
            let detail = format!("上游分片连接失败: {}", e);
            srv.record_stream_error(&token, StatusCode::BAD_GATEWAY, &detail, Some(&q.u));
            return Response::builder()
                .status(StatusCode::BAD_GATEWAY)
                .body(Body::from(detail))
                .unwrap();
        }
    };
    let status = StatusCode::from_u16(resp.status().as_u16()).unwrap_or(StatusCode::OK);
    let ct = resp
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("video/mp2t")
        .to_string();
    let lower_u = q.u.to_ascii_lowercase();
    let effective_hls_key = if ticket.hls_key_bytes.is_some() {
        Some(format!("http://127.0.0.1:{}/key/{}", srv.port, token))
    } else {
        ticket.hls_key_override.clone()
    };

    let ct_low = ct.to_ascii_lowercase();
    let might_transform = q.pl == Some(1)
        || lower_u.contains(".m3u8")
        || ct_low.contains("mpegurl")
        || lower_u.contains(".png")
        || ct_low.contains("png")
        || ticket.strip_fake_header;

    if might_transform {
        let final_url = resp.url().clone();
        let raw_bytes = match resp.bytes().await {
            Ok(b) => b.to_vec(),
            Err(e) => {
                return Response::builder()
                    .status(StatusCode::BAD_GATEWAY)
                    .body(Body::from(e.to_string()))
                    .unwrap();
            }
        };
        let was_png = is_png(&raw_bytes);
        let unwrapped = if was_png {
            unwrap_roud_png(&raw_bytes, 32 << 20)
        } else {
            raw_bytes
        };
        if q.pl == Some(1)
            || lower_u.contains(".m3u8")
            || ct_low.contains("mpegurl")
            || unwrapped.starts_with(b"#EXTM3U")
        {
            let text = String::from_utf8_lossy(&unwrapped);
            let rewritten = rewrite_m3u8(&text, &final_url, srv.port, &token, effective_hls_key.as_deref());
            return Response::builder()
                .status(status)
                .header(
                    header::CONTENT_TYPE,
                    "application/vnd.apple.mpegurl; charset=utf-8",
                )
                .body(Body::from(rewritten))
                .unwrap();
        }
        let body = if ticket.strip_fake_header {
            strip_fake_ts_header(&unwrapped).to_vec()
        } else {
            unwrapped
        };
        let out_ct = if ticket.strip_fake_header || was_png {
            "video/mp2t".to_string()
        } else {
            ct
        };
        return Response::builder()
            .status(status)
            .header(header::CONTENT_TYPE, out_ct)
            .header(header::CONTENT_LENGTH, body.len().to_string())
            .body(Body::from(body))
            .unwrap();
    }

    let mut builder = Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, ct);
    for key in [
        header::CONTENT_LENGTH,
        header::CONTENT_RANGE,
        header::ACCEPT_RANGES,
    ] {
        if let Some(val) = resp.headers().get(&key) {
            builder = builder.header(key, val.clone());
        }
    }
    builder.body(Body::from_stream(resp.bytes_stream())).unwrap()
}

async fn handle_local_proxy(
    State(srv): State<ProxyServer>,
    method: Method,
    RawQuery(query): RawQuery,
    incoming: HeaderMap,
) -> Response {
    let raw = query.unwrap_or_default();

    // do / siteKey 由宿主自己消费，剩下的 query 原样交给脚本 ——
    // TVBox 的 `localProxy(param)` 期望的就是「?do=py&siteKey=x&其余全给脚本」。
    let mut kind = "py".to_string();
    let mut site_key = String::new();
    let mut rest: Vec<String> = Vec::new();
    for pair in raw.split('&').filter(|s| !s.is_empty()) {
        let (k, v) = match pair.split_once('=') {
            Some((k, v)) => (k, v),
            None => (pair, ""),
        };
        match k {
            "do" => kind = percent_decode(v),
            "siteKey" => site_key = percent_decode(v),
            _ => rest.push(pair.to_string()),
        }
    }
    let param = format!("?{}", rest.join("&"));

    let Some(handler) = srv.local_proxy_handler.read().clone() else {
        return Response::builder()
            .status(StatusCode::SERVICE_UNAVAILABLE)
            .body(Body::from("localProxy handler not initialized"))
            .unwrap();
    };

    match handler.proxy(kind, site_key, param).await {
        Ok(reply) => {
            // 脚本回 `{"url": ...}` 的走代拉：宿主出网，脚本只出主意。
            if let Some(target) = reply.fetch_url.clone().filter(|u| !u.trim().is_empty()) {
                return fetch_for_script(&srv, &target, reply, &incoming, method == Method::HEAD)
                    .await;
            }
            let mut builder = Response::builder()
                .status(reply.status)
                .header(header::CONTENT_TYPE, reply.content_type);
            for (k, v) in reply.headers {
                // Content-Length / Transfer-Encoding 由 axum 自己算，脚本乱设会让响应错位。
                let lower = k.to_ascii_lowercase();
                if lower == "content-length" || lower == "transfer-encoding" || lower == "connection" {
                    continue;
                }
                if let Ok(name) = header::HeaderName::from_bytes(k.as_bytes()) {
                    if let Ok(value) = header::HeaderValue::from_str(&v) {
                        builder = builder.header(name, value);
                    }
                }
            }
            builder.body(Body::from(reply.body)).unwrap()
        }
        Err((status, msg)) => Response::builder().status(status).body(Body::from(msg)).unwrap(),
    }
}

/// `/proxy` 的 `{"url": ...}` 代拉。
///
/// 脚本只出主意（拉哪个地址、带什么 header），出网交给宿主：
/// - 复用 `srv.client`（用户的代理设置、上游连接超时都跟着走）
/// - 透传播放器的 `Range` / `If-Range`，否则拖动进度条会退化成整段重下
/// - 上游的状态码、`Content-Range`、`Accept-Ranges` 原样回给播放器
async fn fetch_for_script(
    srv: &ProxyServer,
    target: &str,
    reply: LocalProxyReply,
    incoming: &HeaderMap,
    is_head: bool,
) -> Response {
    // SSRF 兜底：脚本能拼任意地址，但宿主不能替它打内网。
    // 允许公网 + 本机（脚本自带的中转可能就是 127.0.0.1）。
    let ok_target = {
        let parsed = Url::parse(target.trim());
        match parsed {
            Ok(u) if u.scheme() == "http" || u.scheme() == "https" => {
                let host = u.host_str().unwrap_or("");
                let loopback = host == "localhost"
                    || host == "::1"
                    || host.starts_with("127.")
                    || host == "0.0.0.0";
                // 本机放行（脚本自己的中转），其余必须过公网检查。
                loopback || is_safe_playback_url(target, true)
            }
            _ => false,
        }
    };
    if !ok_target {
        return Response::builder()
            .status(StatusCode::FORBIDDEN)
            .body(Body::from(format!("localProxy 代拉地址被拒绝：{}", target)))
            .unwrap();
    }

    let client = srv.client.read().clone();
    let mut req = client.request(
        if is_head { Method::HEAD } else { Method::GET },
        target,
    );
    // 脚本给的 header 优先（Referer / UA / Cookie 常是必需的防盗链条件）。
    for (k, v) in &reply.headers {
        let lower = k.to_ascii_lowercase();
        if lower == "host" || lower == "content-length" || lower == "connection" {
            continue;
        }
        req = req.header(k.as_str(), v.as_str());
    }
    // 除非脚本明确指定，否则把播放器的 Range 透给上游。
    if !reply
        .headers
        .iter()
        .any(|(k, _)| k.eq_ignore_ascii_case("range"))
    {
        for key in [header::RANGE, header::IF_RANGE] {
            if let Some(val) = incoming.get(&key) {
                req = req.header(key, val.clone());
            }
        }
    }

    let resp = match req.send().await {
        Ok(r) => r,
        Err(e) => {
            return Response::builder()
                .status(StatusCode::BAD_GATEWAY)
                .body(Body::from(format!("localProxy 代拉失败：{}", e)))
                .unwrap();
        }
    };

    let status = resp.status();
    let ct = resp
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or(&reply.content_type)
        .to_string();

    let mut builder = Response::builder().status(status).header(header::CONTENT_TYPE, ct);
    // 只透传影响播放的头，别把上游的 Content-Length 也搬过来 ——
    // 我们是流式转发，长度由 axum 按 chunked 自己算。
    for key in [
        header::CONTENT_RANGE,
        header::ACCEPT_RANGES,
        header::CONTENT_ENCODING,
        header::CACHE_CONTROL,
        header::ETAG,
        header::LAST_MODIFIED,
    ] {
        if let Some(val) = resp.headers().get(&key) {
            builder = builder.header(key, val.clone());
        }
    }
    if is_head {
        return builder.body(Body::empty()).unwrap();
    }
    builder.body(Body::from_stream(resp.bytes_stream())).unwrap()
}

/// `%XX` 解码，非法序列原样保留（query 里本来就可能混着未编码字符）。
fn percent_decode(raw: &str) -> String {
    url::form_urlencoded::parse(format!("x={}", raw).as_bytes())
        .next()
        .map(|(_, v)| v.into_owned())
        .unwrap_or_else(|| raw.to_string())
}

async fn handle_image(State(srv): State<ProxyServer>, Path(token): Path<String>) -> Response {
    match srv.fetch_or_get_image(&token).await {
        Ok((ct, bytes, hit)) => Response::builder()
            .status(StatusCode::OK)
            .header(header::CONTENT_TYPE, ct)
            .header(header::CACHE_CONTROL, "public, max-age=3600")
            .header("X-Idj-Cache", if hit { "HIT" } else { "MISS" })
            .body(Body::from(bytes))
            .unwrap(),
        Err((status, msg)) => Response::builder().status(status).body(Body::from(msg)).unwrap(),
    }
}

async fn handle_tg_image(State(srv): State<ProxyServer>, Path(raw_ticket): Path<String>) -> Response {
    let ticket = raw_ticket
        .split('.')
        .next()
        .unwrap_or(&raw_ticket)
        .to_string();
    let cache_key = format!("tgimg:{}", ticket);
    if let Some((ct, bytes)) = srv.image_cache.write().get(&cache_key) {
        return Response::builder()
            .status(StatusCode::OK)
            .header(header::CONTENT_TYPE, ct)
            .header(header::CACHE_CONTROL, "public, max-age=3600")
            .header("X-Idj-Cache", "HIT")
            .body(Body::from(bytes))
            .unwrap();
    }
    let Some(handler) = srv.tg_handler.read().clone() else {
        return Response::builder()
            .status(StatusCode::SERVICE_UNAVAILABLE)
            .body(Body::from("Telegram MTProto handler not initialized"))
            .unwrap();
    };
    let existing_rx = {
        let mut map = srv.image_in_flight.write();
        if let Some(tx) = map.get(&cache_key) {
            Some(tx.subscribe())
        } else {
            let (tx, _) = broadcast::channel(8);
            map.insert(cache_key.clone(), tx);
            None
        }
    };
    if let Some(mut rx) = existing_rx {
        return match rx.recv().await {
            Ok(Ok((ct, bytes))) => Response::builder()
                .status(StatusCode::OK)
                .header(header::CONTENT_TYPE, ct)
                .header(header::CACHE_CONTROL, "public, max-age=3600")
                .body(Body::from(bytes))
                .unwrap(),
            Ok(Err(msg)) => Response::builder()
                .status(StatusCode::BAD_GATEWAY)
                .body(Body::from(msg))
                .unwrap(),
            Err(_) => Response::builder()
                .status(StatusCode::BAD_GATEWAY)
                .body(Body::from("tg image in-flight channel closed"))
                .unwrap(),
        };
    }
    let _guard = ImageInFlightGuard {
        map: srv.image_in_flight.clone(),
        token: cache_key.clone(),
    };
    let fetched = handler.fetch_image(ticket).await;
    if let Some(tx) = srv.image_in_flight.read().get(&cache_key) {
        let _ = tx.send(fetched.clone());
    }
    match fetched {
        Ok((ct, bytes)) => {
            srv.image_cache
                .write()
                .insert(cache_key, ct.clone(), bytes.clone());
            Response::builder()
                .status(StatusCode::OK)
                .header(header::CONTENT_TYPE, ct)
                .header(header::CACHE_CONTROL, "public, max-age=3600")
                .header("X-Idj-Cache", "MISS")
                .body(Body::from(bytes))
                .unwrap()
        }
        Err(msg) => Response::builder()
            .status(StatusCode::BAD_GATEWAY)
            .body(Body::from(msg))
            .unwrap(),
    }
}

async fn handle_tg_video(
    State(srv): State<ProxyServer>,
    method: Method,
    Path(raw_ticket): Path<String>,
    incoming: HeaderMap,
) -> Response {
    let ticket = raw_ticket
        .split('.')
        .next()
        .unwrap_or(&raw_ticket)
        .to_string();
    let Some(handler) = srv.tg_handler.read().clone() else {
        return Response::builder()
            .status(StatusCode::SERVICE_UNAVAILABLE)
            .body(Body::from("Telegram MTProto handler not initialized"))
            .unwrap();
    };
    let is_head = method == Method::HEAD;
    let range_hdr = incoming
        .get(header::RANGE)
        .and_then(|v| v.to_str().ok())
        .map(str::to_string);
    match handler.open_video(ticket.clone(), range_hdr, is_head).await {
        Ok(meta) => {
            srv.clear_stream_error(&ticket);
            let mut builder = Response::builder()
                .status(meta.status)
                .header(header::CONTENT_TYPE, meta.content_type)
                .header(header::ACCEPT_RANGES, "bytes")
                .header(header::CONTENT_LENGTH, meta.content_length.to_string());
            if let Some(cr) = meta.content_range {
                builder = builder.header(header::CONTENT_RANGE, cr);
            }
            let body = match meta.stream {
                Some(s) if !is_head => Body::from_stream(s),
                _ => Body::empty(),
            };
            builder.body(body).unwrap()
        }
        Err((status, msg)) => {
            srv.record_stream_error(&ticket, status, &msg, None);
            let mut builder = Response::builder().status(status);
            if status == StatusCode::RANGE_NOT_SATISFIABLE && msg.starts_with("bytes */") {
                builder = builder
                    .header(header::CONTENT_RANGE, msg)
                    .header(header::CONTENT_LENGTH, "0");
                return builder.body(Body::empty()).unwrap();
            }
            builder.body(Body::from(msg)).unwrap()
        }
    }
}

fn rewrite_uri_attribute(line: &str, base: &Url, port: u16, token: &str, is_playlist: bool) -> String {
    if let Some(idx) = line.find("URI=\"") {
        let rest = &line[idx + 5..];
        if let Some(end_q) = rest.find('"') {
            let raw_uri = &rest[..end_q];
            let resolved = base
                .join(raw_uri)
                .map(|u| u.to_string())
                .unwrap_or_else(|_| raw_uri.to_string());
            let suffix = if is_playlist { "&pl=1" } else { "" };
            let proxied = format!(
                "http://127.0.0.1:{}/seg/{}?u={}{}",
                port,
                token,
                urlencoding(&resolved),
                suffix
            );
            let mut rebuilt = String::with_capacity(line.len() + proxied.len());
            rebuilt.push_str(&line[..idx + 5]);
            rebuilt.push_str(&proxied);
            rebuilt.push_str(&rest[end_q..]);
            return rebuilt;
        }
    }
    line.to_string()
}

fn rewrite_m3u8(text: &str, base: &Url, port: u16, token: &str, hls_key_override: Option<&str>) -> String {
    let mut out = String::with_capacity(text.len() + 256);
    let mut expect_playlist = false;
    for raw_line in text.lines() {
        let line = raw_line.trim();
        if line.is_empty() {
            continue;
        }
        let up = line.to_ascii_uppercase();
        if up.starts_with("#EXT-X-STREAM-INF:") {
            expect_playlist = true;
            out.push_str(line);
            out.push('\n');
        } else if up.starts_with("#EXT-X-KEY:") {
            if let Some(override_uri) = hls_key_override {
                out.push_str(&format!("#EXT-X-KEY:METHOD=AES-128,URI=\"{}\"\n", override_uri));
            } else {
                out.push_str(&rewrite_uri_attribute(line, base, port, token, false));
                out.push('\n');
            }
        } else if up.starts_with("#EXT-X-MAP:")
            || up.starts_with("#EXT-X-SESSION-KEY:")
            || up.starts_with("#EXT-X-PRELOAD-HINT:")
        {
            out.push_str(&rewrite_uri_attribute(line, base, port, token, false));
            out.push('\n');
        } else if up.starts_with("#EXT-X-MEDIA:")
            || up.starts_with("#EXT-X-I-FRAME-STREAM-INF:")
            || up.starts_with("#EXT-X-RENDITION-REPORT:")
        {
            out.push_str(&rewrite_uri_attribute(line, base, port, token, true));
            out.push('\n');
        } else if line.starts_with('#') {
            out.push_str(line);
            out.push('\n');
        } else {
            let resolved = base
                .join(line)
                .map(|u| u.to_string())
                .unwrap_or_else(|_| line.to_string());
            let is_pl = expect_playlist || line.to_ascii_lowercase().contains(".m3u8");
            expect_playlist = false;
            let suffix = if is_pl { "&pl=1" } else { "" };
            out.push_str(&format!(
                "http://127.0.0.1:{}/seg/{}?u={}{}\n",
                port,
                token,
                urlencoding(&resolved),
                suffix
            ));
        }
    }
    out
}

fn urlencoding(s: &str) -> String {
    url::form_urlencoded::byte_serialize(s.as_bytes()).collect()
}

fn serve_bytes_range(data: &[u8], content_type: &str, incoming: &HeaderMap, is_head: bool) -> Response {
    let total = data.len();
    if let Some(range_hdr) = incoming.get(header::RANGE).and_then(|v| v.to_str().ok()) {
        if let Some(spec) = range_hdr.trim().strip_prefix("bytes=") {
            // Take the first range spec (multi-range not needed for media players)
            let first = spec.split(',').next().unwrap_or("").trim();
            if let Some((start_s, end_s)) = first.split_once('-') {
                let range_bounds = if start_s.is_empty() {
                    // Suffix byte range: `bytes=-N` -> last N bytes
                    end_s.trim().parse::<usize>().ok().and_then(|suffix| {
                        if total == 0 || suffix == 0 {
                            None
                        } else {
                            let s = total.saturating_sub(suffix);
                            Some((s, total - 1))
                        }
                    })
                } else if let Ok(s) = start_s.trim().parse::<usize>() {
                    if total == 0 || s >= total {
                        None
                    } else if end_s.trim().is_empty() {
                        Some((s, total - 1))
                    } else {
                        end_s
                            .trim()
                            .parse::<usize>()
                            .ok()
                            .filter(|&e| e >= s)
                            .map(|e| (s, e.min(total - 1)))
                    }
                } else {
                    None
                };

                if let Some((start, end)) = range_bounds {
                    let slice_len = end - start + 1;
                    let body = if is_head {
                        Body::empty()
                    } else {
                        Body::from(Bytes::copy_from_slice(&data[start..=end]))
                    };
                    return Response::builder()
                        .status(StatusCode::PARTIAL_CONTENT)
                        .header(header::CONTENT_TYPE, content_type)
                        .header(header::ACCEPT_RANGES, "bytes")
                        .header(header::CONTENT_LENGTH, slice_len.to_string())
                        .header(
                            header::CONTENT_RANGE,
                            format!("bytes {}-{}/{}", start, end, total),
                        )
                        .body(body)
                        .unwrap();
                }

                return Response::builder()
                    .status(StatusCode::RANGE_NOT_SATISFIABLE)
                    .header(header::CONTENT_RANGE, format!("bytes */{}", total))
                    .header(header::CONTENT_LENGTH, "0")
                    .body(Body::empty())
                    .unwrap();
            }
        }
    }
    let body = if is_head {
        Body::empty()
    } else {
        Body::from(Bytes::copy_from_slice(data))
    };
    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, content_type)
        .header(header::ACCEPT_RANGES, "bytes")
        .header(header::CONTENT_LENGTH, total.to_string())
        .body(body)
        .unwrap()
}

pub fn apply_xor_transform(data: &mut [u8], key: &[u8], max_bytes: Option<usize>) {
    if key.is_empty() || data.is_empty() {
        return;
    }
    let n = max_bytes.map(|c| c.min(data.len())).unwrap_or(data.len());
    for (i, b) in data[..n].iter_mut().enumerate() {
        *b ^= key[i % key.len()];
    }
}

const PNG_SIGNATURE: [u8; 8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

pub fn is_png(data: &[u8]) -> bool {
    data.len() >= 8 && data[..8] == PNG_SIGNATURE
}

fn inflate_capped(src: &[u8], max_bytes: usize) -> Option<Vec<u8>> {
    fn run_zlib(src: &[u8], max_bytes: usize) -> Option<Vec<u8>> {
        let mut dec = ZlibDecoder::new(src);
        let mut out = Vec::new();
        let mut limited = dec.by_ref().take((max_bytes + 1) as u64);
        limited.read_to_end(&mut out).ok()?;
        if out.len() > max_bytes {
            return None;
        }
        Some(out)
    }
    fn run_raw(src: &[u8], max_bytes: usize) -> Option<Vec<u8>> {
        let mut dec = DeflateDecoder::new(src);
        let mut out = Vec::new();
        let mut limited = dec.by_ref().take((max_bytes + 1) as u64);
        limited.read_to_end(&mut out).ok()?;
        if out.len() > max_bytes {
            return None;
        }
        Some(out)
    }
    run_zlib(src, max_bytes).or_else(|| run_raw(src, max_bytes))
}

/// Unwrap PNG `roUd` chunk encapsulation (1:1 port of Apple `LocalHLSProxy.unwrapRoUdPNG`):
/// flag `0x00` = raw payload, flag `0x01` = zlib/deflate-compressed payload.
pub fn unwrap_roud_png(data: &[u8], max_bytes: usize) -> Vec<u8> {
    if !is_png(data) {
        return data.to_vec();
    }
    let mut off = 8usize;
    let total = data.len();
    while off + 12 <= total {
        let chunk_len = u32::from_be_bytes([data[off], data[off + 1], data[off + 2], data[off + 3]]) as usize;
        if off + 12 + chunk_len > total {
            break;
        }
        if &data[off + 4..off + 8] == b"roUd" {
            if chunk_len < 1 {
                break;
            }
            let payload_start = off + 8;
            let payload = &data[payload_start..payload_start + chunk_len];
            let flag = payload[0];
            let body = &payload[1..];
            if flag == 0x00 {
                return if body.len() <= max_bytes {
                    body.to_vec()
                } else {
                    data.to_vec()
                };
            }
            if flag == 0x01 {
                if let Some(inflated) = inflate_capped(body, max_bytes) {
                    return inflated;
                }
            }
            if let Some(inflated) = inflate_capped(payload, max_bytes) {
                return inflated;
            }
            return body.to_vec();
        }
        off += 12 + chunk_len;
    }
    data.to_vec()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn local_proxy_url_has_trailing_ampersand_for_script_concatenation() {
        // TVBox 脚本的用法是 `getProxyUrl() + "ac=list&..."`。
        // 少了结尾的 `&` 就会拼成 `...siteKey=xac=list`，脚本拿到空参数。
        let url = local_proxy_url(1234, "py", "红果短剧");
        assert!(url.starts_with("http://127.0.0.1:1234/proxy?do=py&"), "{url}");
        assert!(url.ends_with('&'), "缺少结尾分隔符：{url}");
        assert!(!url.contains(' '), "siteKey 没编码：{url}");
    }

    #[test]
    fn percent_decode_roundtrips_and_tolerates_raw_text() {
        assert_eq!(percent_decode("%E7%BA%A2%E6%9E%9C"), "红果");
        assert_eq!(percent_decode("plain"), "plain");
        // 没编码的原始中文 / 加号不应该被吃掉。
        assert_eq!(percent_decode("红果"), "红果");
    }

    #[test]
    fn test_rewrite_m3u8_handles_fmp4_map_media_and_extensionless_variants() {
        let master = "\
#EXTM3U
#EXT-X-VERSION:7
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aac\",NAME=\"Main\",URI=\"audio/index\"
#EXT-X-STREAM-INF:BANDWIDTH=2400000,RESOLUTION=720x1280,AUDIO=\"aac\"
variant/720p_stream?token=abc
";
        let base = Url::parse("https://vod.sooplive.co.kr/hls/master.m3u8").unwrap();
        let out = rewrite_m3u8(master, &base, 59080, "tok123", None);
        assert!(out.contains("http://127.0.0.1:59080/seg/tok123?u="));
        assert!(
            out.contains("&pl=1"),
            "extensionless variant and audio media playlist must carry pl=1:\n{out}"
        );

        let media = "\
#EXTM3U
#EXT-X-VERSION:7
#EXT-X-TARGETDURATION:4
#EXT-X-MAP:URI=\"init.mp4\"
#EXTINF:4.0,
seg001.m4s
";
        let media_base = Url::parse("https://vod.sooplive.co.kr/hls/variant/720p.m3u8").unwrap();
        let out_media = rewrite_m3u8(media, &media_base, 59080, "tok123", None);
        assert!(
            out_media.contains("#EXT-X-MAP:URI=\"http://127.0.0.1:59080/seg/tok123?u="),
            "EXT-X-MAP must be proxied:\n{out_media}"
        );
        assert!(
            out_media.contains("seg001.m4s"),
            "segment URL must be resolved & encoded:\n{out_media}"
        );
    }

    #[test]
    fn test_image_cache_lru_and_token_extraction() {
        assert_eq!(
            extract_image_token("http://127.0.0.1:59123/image/abc123def"),
            Some("abc123def".to_string())
        );
        assert_eq!(extract_image_token("https://example.com/a.jpg"), None);

        let mut cache = ImageCacheState::default();
        cache.insert("t1".into(), "image/jpeg".into(), Bytes::from_static(b"1111"));
        cache.insert("t2".into(), "image/webp".into(), Bytes::from_static(b"222222"));
        assert_eq!(cache.total_bytes, 10);
        let hit = cache.get("t1").expect("t1 should hit");
        assert_eq!(hit.0, "image/jpeg");
        assert_eq!(hit.1.as_ref(), b"1111");
    }

    #[tokio::test]
    async fn local_proxy_route_dispatches_query_to_handler() {
        // 端到端：真起代理服务、真注册一个 handler、真发 HTTP 打 `/proxy`。
        // 这条链路之前完全不存在 —— `getProxyUrl()` 回空串，
        // 凡是依赖 `localProxy` 的源都只能算半残。
        #[derive(Clone)]
        struct Echo;
        impl LocalProxyHandler for Echo {
            fn proxy(
                &self,
                kind: String,
                site_key: String,
                param: String,
            ) -> Pin<Box<dyn Future<Output = Result<LocalProxyReply, (StatusCode, String)>> + Send>>
            {
                Box::pin(async move {
                    // do / siteKey 由宿主摘走，param 里只能剩脚本自己的参数。
                    assert_eq!(kind, "py");
                    assert_eq!(site_key, "红果短剧");
                    Ok(LocalProxyReply::inline(
                        StatusCode::OK,
                        "text/plain; charset=utf-8".into(),
                        vec![("X-From-Script".into(), "1".into())],
                        Bytes::from(param),
                    ))
                })
            }
        }

        let srv = ProxyServer::start().await.expect("proxy start");
        srv.set_local_proxy_handler(Arc::new(Echo));

        // local_proxy_url 的结尾带 `&`，脚本直接往后接参数。
        let base = srv.local_proxy_url("py", "红果短剧");
        let url = format!("{}ac=detail&id=42", base);
        let resp = reqwest::Client::new()
            .get(&url)
            .send()
            .await
            .expect("proxy route respond");

        assert_eq!(resp.status(), 200);
        assert_eq!(
            resp.headers().get("X-From-Script").and_then(|v| v.to_str().ok()),
            Some("1"),
            "脚本设的 header 没透出去"
        );
        let body = resp.text().await.unwrap();
        // 脚本看到的是「去掉 do/siteKey 后的 query」，且带前导 `?`。
        assert_eq!(body, "?ac=detail&id=42", "param 没按约定交给脚本：{body}");

        // 备注：`local_proxy_base()` 是进程级单例，并行跑测试时会被别的
        // `ProxyServer::start()` 覆盖，这里不断言它，免得测试互相污染。
        // 生产只有一个 ProxyServer，那个值是对的。
    }

    #[tokio::test]
    async fn local_proxy_fetch_url_pulls_upstream_and_passes_range_through() {
        // 脚本回 `{"url": ...}` 时宿主替它出网。这里起一个假上游，验证：
        //  1. 脚本给的 header（Referer）真的带到了上游
        //  2. 播放器的 Range 被透传，上游的 206 / Content-Range 原样回给播放器
        use axum::routing::any;

        async fn upstream(headers: HeaderMap) -> Response {
            let referer = headers
                .get(header::REFERER)
                .and_then(|v| v.to_str().ok())
                .unwrap_or("");
            let range = headers
                .get(header::RANGE)
                .and_then(|v| v.to_str().ok())
                .unwrap_or("");
            if range.is_empty() {
                return Response::builder()
                    .status(StatusCode::OK)
                    .header(header::CONTENT_TYPE, "video/mp4")
                    .header(header::CONTENT_LENGTH, "11")
                    .body(Body::from("hello world"))
                    .unwrap();
            }
            // 上游按 Range 回 206 —— 宿主必须把这个状态码透出去，
            // 否则播放器拖动进度条会以为拿到整段。
            Response::builder()
                .status(StatusCode::PARTIAL_CONTENT)
                .header(header::CONTENT_TYPE, "video/mp4")
                .header(header::CONTENT_RANGE, "bytes 0-4/11")
                .header(header::ACCEPT_RANGES, "bytes")
                .header("X-Got-Referer", referer)
                .body(Body::from("hello"))
                .unwrap()
        }

        async fn serve_upstream() -> (u16, tokio::task::JoinHandle<()>) {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let app = Router::new().route("/v.mp4", any(upstream));
            let handle = tokio::spawn(async move {
                let _ = axum::serve(listener, app).await;
            });
            (port, handle)
        }

        #[derive(Clone)]
        struct Fetch {
            url: String,
            headers: Vec<(String, String)>,
        }
        impl LocalProxyHandler for Fetch {
            fn proxy(
                &self,
                _kind: String,
                _site_key: String,
                _param: String,
            ) -> Pin<Box<dyn Future<Output = Result<LocalProxyReply, (StatusCode, String)>> + Send>>
            {
                let url = self.url.clone();
                let headers = self.headers.clone();
                Box::pin(async move {
                    Ok(LocalProxyReply {
                        status: StatusCode::OK,
                        content_type: "application/octet-stream".into(),
                        headers,
                        body: Bytes::new(),
                        fetch_url: Some(url),
                    })
                })
            }
        }

        let (up_port, _up) = serve_upstream().await;
        let srv = ProxyServer::start().await.expect("proxy start");
        srv.set_local_proxy_handler(Arc::new(Fetch {
            url: format!("http://127.0.0.1:{}/v.mp4", up_port),
            headers: vec![("Referer".into(), "https://novel.snssdk.com/".into())],
        }));

        // 1) 不带 Range：上游回 200 + 完整 body。
        let full = reqwest::Client::new()
            .get(format!("{}x=1", srv.local_proxy_url("py", "k")))
            .send()
            .await
            .expect("fetch-url route respond");
        assert_eq!(full.status(), 200);
        assert_eq!(full.text().await.unwrap(), "hello world");

        // 2) 带 Range：206 与 Content-Range 必须原样到播放器。
        let part = reqwest::Client::new()
            .get(format!("{}x=1", srv.local_proxy_url("py", "k")))
            .header(header::RANGE, "bytes=0-4")
            .send()
            .await
            .expect("range fetch respond");
        assert_eq!(part.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(
            part.headers().get(header::CONTENT_RANGE).and_then(|v| v.to_str().ok()),
            Some("bytes 0-4/11"),
            "Content-Range 没透传，播放器会误判整段长度"
        );
        assert_eq!(part.text().await.unwrap(), "hello");
    }

    #[tokio::test]
    async fn local_proxy_fetch_url_rejects_private_upstream() {
        // 脚本能拼任意地址，但宿主只替它打公网和本机回环。
        #[derive(Clone)]
        struct Evil;
        impl LocalProxyHandler for Evil {
            fn proxy(
                &self,
                _kind: String,
                _site_key: String,
                _param: String,
            ) -> Pin<Box<dyn Future<Output = Result<LocalProxyReply, (StatusCode, String)>> + Send>>
            {
                Box::pin(async move {
                    Ok(LocalProxyReply {
                        status: StatusCode::OK,
                        content_type: "application/octet-stream".into(),
                        headers: Vec::new(),
                        body: Bytes::new(),
                        // 云元数据地址：典型 SSRF 目标。
                        fetch_url: Some("http://169.254.169.254/latest/meta-data/".into()),
                    })
                })
            }
        }

        let srv = ProxyServer::start().await.expect("proxy start");
        srv.set_local_proxy_handler(Arc::new(Evil));
        let resp = reqwest::Client::new()
            .get(format!("{}x=1", srv.local_proxy_url("py", "k")))
            .send()
            .await
            .expect("respond");
        assert_eq!(
            resp.status(),
            StatusCode::FORBIDDEN,
            "内网/metadata 地址必须挡掉"
        );
    }

    #[test]
    fn test_lru_map_evicts_oldest_not_active_entry() {
        let mut lru = LruMap::new(3);
        lru.insert("a".into(), 1u32);
        lru.insert("b".into(), 2u32);
        lru.insert("c".into(), 3u32);
        assert_eq!(lru.len(), 3);
        // Touch `a` so `b` becomes the least recently used entry
        assert_eq!(lru.get_cloned("a"), Some(1));
        let evicted = lru.insert("d".into(), 4u32);
        assert_eq!(evicted.as_deref(), Some("b"));
        assert_eq!(lru.len(), 3);
        assert!(lru.contains_key("a"));
        assert!(!lru.contains_key("b"));
        assert!(lru.contains_key("c"));
        assert!(lru.contains_key("d"));
    }

    #[tokio::test]
    async fn test_stream_tickets_isolated_from_image_burst() {
        let srv = ProxyServer::start().await.expect("proxy start");
        for i in 0..400 {
            srv.register_image(ProxyTicket {
                url: format!("https://img.example.com/before_{}.jpg", i),
                format: "image".into(),
                ..Default::default()
            });
        }
        let mut stream_tokens = Vec::new();
        for i in 0..16 {
            let proxied = srv.register_stream(ProxyTicket {
                url: format!("https://cdn.example.com/ep_{}.mp4", i),
                format: "mp4".into(),
                ..Default::default()
            });
            stream_tokens.push(extract_stream_token(&proxied).expect("stream token"));
        }
        for i in 0..400 {
            srv.register_image(ProxyTicket {
                url: format!("https://img.example.com/after_{}.jpg", i),
                format: "image".into(),
                ..Default::default()
            });
        }
        // None of the stream tokens may be evicted by image registrations!
        for tok in &stream_tokens {
            assert!(
                srv.stream_tickets.read().contains_key(tok),
                "stream token {} was unexpectedly evicted by image registrations",
                tok
            );
        }
    }

    #[tokio::test]
    async fn test_serve_bytes_range_handles_closed_open_suffix_head_and_416() {
        use axum::body::to_bytes;

        let data = b"0123456789";

        // 1) Closed range bytes=2-5
        let mut h = HeaderMap::new();
        h.insert(header::RANGE, HeaderValue::from_static("bytes=2-5"));
        let r = serve_bytes_range(data, "video/mp4", &h, false);
        assert_eq!(r.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(r.headers().get(header::CONTENT_RANGE).unwrap(), "bytes 2-5/10");
        assert_eq!(to_bytes(r.into_body(), 64).await.unwrap().as_ref(), b"2345");

        // 2) Open-ended range bytes=7-
        let mut h = HeaderMap::new();
        h.insert(header::RANGE, HeaderValue::from_static("bytes=7-"));
        let r = serve_bytes_range(data, "video/mp4", &h, false);
        assert_eq!(r.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(r.headers().get(header::CONTENT_RANGE).unwrap(), "bytes 7-9/10");
        assert_eq!(to_bytes(r.into_body(), 64).await.unwrap().as_ref(), b"789");

        // 3) Suffix range bytes=-3
        let mut h = HeaderMap::new();
        h.insert(header::RANGE, HeaderValue::from_static("bytes=-3"));
        let r = serve_bytes_range(data, "video/mp4", &h, false);
        assert_eq!(r.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(r.headers().get(header::CONTENT_RANGE).unwrap(), "bytes 7-9/10");
        assert_eq!(to_bytes(r.into_body(), 64).await.unwrap().as_ref(), b"789");

        // 4) Out-of-bounds range bytes=10- -> 416
        let mut h = HeaderMap::new();
        h.insert(header::RANGE, HeaderValue::from_static("bytes=10-"));
        let r = serve_bytes_range(data, "video/mp4", &h, false);
        assert_eq!(r.status(), StatusCode::RANGE_NOT_SATISFIABLE);
        assert_eq!(r.headers().get(header::CONTENT_RANGE).unwrap(), "bytes */10");

        // 5) HEAD request -> empty body with full Content-Length
        let r = serve_bytes_range(data, "video/mp4", &HeaderMap::new(), true);
        assert_eq!(r.status(), StatusCode::OK);
        assert_eq!(r.headers().get(header::CONTENT_LENGTH).unwrap(), "10");
        assert!(to_bytes(r.into_body(), 64).await.unwrap().is_empty());
    }

    #[tokio::test]
    async fn test_handle_stream_retries_503_dedups_cenc_and_records_errors() {
        use std::sync::atomic::{AtomicUsize, Ordering};

        let flaky_hits = Arc::new(AtomicUsize::new(0));
        let cenc_hits = Arc::new(AtomicUsize::new(0));

        // Minimal valid non-encrypted MP4 (`ftyp` + empty `moov`) so decrypt_cenc_mp4 returns Ok(false)
        let mut minimal_mp4 = Vec::new();
        minimal_mp4.extend_from_slice(&16u32.to_be_bytes());
        minimal_mp4.extend_from_slice(b"ftypisom");
        minimal_mp4.extend_from_slice(&0u32.to_be_bytes());
        minimal_mp4.extend_from_slice(&8u32.to_be_bytes());
        minimal_mp4.extend_from_slice(b"moov");
        let mp4_bytes = Bytes::from(minimal_mp4);

        let flaky_c = flaky_hits.clone();
        let flaky_body = mp4_bytes.clone();
        let cenc_c = cenc_hits.clone();
        let cenc_body = mp4_bytes.clone();

        let upstream = Router::new()
            .route(
                "/flaky.mp4",
                get(move || {
                    let hits = flaky_c.clone();
                    let body = flaky_body.clone();
                    async move {
                        let n = hits.fetch_add(1, Ordering::SeqCst);
                        if n == 0 {
                            Response::builder()
                                .status(StatusCode::SERVICE_UNAVAILABLE)
                                .body(Body::from("try again"))
                                .unwrap()
                        } else {
                            Response::builder()
                                .status(StatusCode::OK)
                                .header(header::CONTENT_TYPE, "video/mp4")
                                .header(header::CONTENT_LENGTH, body.len().to_string())
                                .body(Body::from(body))
                                .unwrap()
                        }
                    }
                })
                .head({
                    let len = mp4_bytes.len();
                    move || async move {
                        Response::builder()
                            .status(StatusCode::OK)
                            .header(header::CONTENT_TYPE, "video/mp4")
                            .header(header::CONTENT_LENGTH, len.to_string())
                            .body(Body::empty())
                            .unwrap()
                    }
                }),
            )
            .route(
                "/expired.mp4",
                get(|| async {
                    Response::builder()
                        .status(StatusCode::FORBIDDEN)
                        .body(Body::from("link expired"))
                        .unwrap()
                }),
            )
            .route(
                "/cenc.mp4",
                get(move || {
                    let hits = cenc_c.clone();
                    let body = cenc_body.clone();
                    async move {
                        hits.fetch_add(1, Ordering::SeqCst);
                        tokio::time::sleep(std::time::Duration::from_millis(80)).await;
                        Response::builder()
                            .status(StatusCode::OK)
                            .header(header::CONTENT_TYPE, "video/mp4")
                            .header(header::CONTENT_LENGTH, body.len().to_string())
                            .body(Body::from(body))
                            .unwrap()
                    }
                }),
            );

        let up_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let up_port = up_listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            let _ = axum::serve(up_listener, upstream).await;
        });

        let srv = ProxyServer::start().await.unwrap();
        let http = reqwest::Client::builder().no_proxy().build().unwrap();

        // 1) Transient 503 is transparently retried and succeeds on attempt 2
        let flaky_url = srv.register_stream(ProxyTicket {
            url: format!("http://127.0.0.1:{}/flaky.mp4", up_port),
            format: "mp4".into(),
            ..Default::default()
        });
        let r = http.get(&flaky_url).send().await.unwrap();
        assert_eq!(r.status(), reqwest::StatusCode::OK);
        assert_eq!(r.bytes().await.unwrap(), mp4_bytes);
        assert_eq!(flaky_hits.load(Ordering::SeqCst), 2);

        // 2) HEAD answers cleanly with exact Content-Length
        let hr = http.head(&flaky_url).send().await.unwrap();
        assert_eq!(hr.status(), reqwest::StatusCode::OK);
        assert_eq!(
            hr.headers().get(header::CONTENT_LENGTH).unwrap(),
            &mp4_bytes.len().to_string()
        );

        // 3) Upstream 403 is recorded in last_error_for_stream
        let expired_url = srv.register_stream(ProxyTicket {
            url: format!("http://127.0.0.1:{}/expired.mp4", up_port),
            format: "mp4".into(),
            ..Default::default()
        });
        let er = http.get(&expired_url).send().await.unwrap();
        assert_eq!(er.status(), reqwest::StatusCode::FORBIDDEN);
        let last_err = srv
            .last_error_for_stream(&expired_url)
            .expect("403 error should be recorded");
        assert!(last_err.contains("HTTP 403"), "unexpected err: {last_err}");

        // 4) Unknown stream token records expired error
        let missing_url = format!("http://127.0.0.1:{}/stream/deadbeefdeadbeef.mp4", srv.port);
        let mr = http.get(&missing_url).send().await.unwrap();
        assert_eq!(mr.status(), reqwest::StatusCode::NOT_FOUND);
        assert!(srv.last_error_for_stream(&missing_url).is_some());

        // 5) Concurrent CENC prefetch + 2 GET requests only hit upstream ONCE
        let cenc_url = srv.register_stream(ProxyTicket {
            url: format!("http://127.0.0.1:{}/cenc.mp4", up_port),
            format: "mp4".into(),
            cenc_key: Some("00112233445566778899aabbccddeeff".into()),
            ..Default::default()
        });
        let ((), r1, r2) = tokio::join!(
            srv.prefetch_stream(&cenc_url),
            http.get(&cenc_url).send(),
            http.get(&cenc_url).send(),
        );
        let r1 = r1.unwrap();
        let r2 = r2.unwrap();
        assert_eq!(r1.status(), reqwest::StatusCode::OK);
        assert_eq!(r2.status(), reqwest::StatusCode::OK);
        assert_eq!(r1.bytes().await.unwrap(), mp4_bytes);
        assert_eq!(r2.bytes().await.unwrap(), mp4_bytes);
        assert_eq!(
            cenc_hits.load(Ordering::SeqCst),
            1,
            "concurrent CENC prefetch + GETs must deduplicate to 1 upstream fetch"
        );
    }

    /// 黄果 AI CDN 换到 pic.gwvoos.com 后，插件 1.1.4 及更早版本不声明 coverTransform；
    /// 这些 URL 必须被识别为需要本机解密的密文，否则 Flutter 直接拿密文当图片渲染。
    #[test]
    fn covers_that_need_native_decryption_are_routed_through_the_proxy() {
        assert!(cover_pipeline_required(
            "https://pic.gwvoos.com/upload_01/upload/20260924/x.jpg?auth_key=1"
        ));
        assert!(cover_pipeline_required("https://pic.drleao.cn/u/a.jpg"));
        assert!(cover_pipeline_required("https://p.qnlycc.cn/u/a.jpg"));
        assert!(cover_pipeline_required(
            "https://zzzznnn.lkkwip.cn/cf230705/image/d3/x.jpg"
        ));
        assert!(!cover_pipeline_required("https://example.com/a.jpg"));
        assert!(!cover_pipeline_required(""));
    }

    /// 兜底解密必须和 iOS `CoverCrypto.aiKey/aiIV`、插件 coverTransformFor 用同一套 key 材料（无 padding）。
    #[test]
    fn ai_cover_aes_round_trip_matches_ios_key_material() {
        let mut plain = vec![0xFFu8, 0xD8, 0xFF, 0xE0];
        plain.extend(std::iter::repeat(0x41u8).take(12));
        let enc = aes_crypt(true, "cbc", AI_COVER_KEY, Some(AI_COVER_IV), &plain, false).unwrap();
        assert_eq!(enc.len(), plain.len());
        assert_ne!(enc, plain);
        let dec = aes_crypt(false, "cbc", AI_COVER_KEY, Some(AI_COVER_IV), &enc, false).unwrap();
        assert_eq!(dec, plain);
    }
}
