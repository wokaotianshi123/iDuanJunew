
'use strict';
// ---- CatPawOpen → idj1 适配层 ----
// CatPawOpen 脚本使用全局 fetch / jina / req；这里用 host.http 提供等价能力。
function __queryString(o) {
  if (!o) return '';
  const usp = [];
  for (const k of Object.keys(o)) {
    const v = o[k];
    if (v === undefined || v === null) continue;
    if (Array.isArray(v)) { for (const x of v) usp.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(x))); }
    else usp.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(v)));
  }
  return usp.join('&');
}
function __makeHeaders(h) {
  const out = {};
  if (h) for (const k of Object.keys(h)) out[k] = String(h[k]);
  return out;
}
async function __fetchImpl(url, opts) {
  opts = opts || {};
  let u = String(url);
  if (opts.params) u += (u.indexOf('?') >= 0 ? '&' : '?') + __queryString(opts.params);
  const r = await host.http.request({
    url: u,
    method: opts.method || 'GET',
    headers: __makeHeaders(opts.headers),
    body: opts.body,
    responseType: 'text'
  });
  const text = (typeof r.body === 'string') ? r.body : JSON.stringify(r.body == null ? '' : r.body);
  return {
    ok: r.status >= 200 && r.status < 300,
    status: r.status,
    url: r.url || u,
    headers: r.headers || {},
    text: async () => text,
    json: async () => { try { return typeof r.body === 'string' ? JSON.parse(r.body) : r.body; } catch (e) { return null; } }
  };
}
globalThis.fetch = __fetchImpl;
// 常见 CatPawOpen 全局别名
globalThis.jina = async (u, o) => (await __fetchImpl(u, o)).text();
globalThis.req = async (u, o) => (await __fetchImpl(u, o)).text();
