/* Isolated JavaScriptCore host. Plugins have HTTP and crypto helpers, and no DOM,
 * filesystem, app credentials, Objective-C bridge, or playback controls. */
(function (root) {
  'use strict';
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  function b64(bytes) {
    let out = '';
    for (let i = 0; i < bytes.length; i += 3) {
      const n = (bytes[i] << 16) | ((bytes[i + 1] || 0) << 8) | (bytes[i + 2] || 0);
      out += alphabet[n >>> 18] + alphabet[(n >>> 12) & 63] + (i + 1 < bytes.length ? alphabet[(n >>> 6) & 63] : '=') + (i + 2 < bytes.length ? alphabet[n & 63] : '=');
    }
    return out;
  }
  function un64(s) {
    s = String(s || '').replace(/\s/g, '');
    if (!/^[A-Za-z0-9+/]*={0,2}$/.test(s) || s.length % 4 === 1) throw new Error('Base64 无效');
    const out = []; let value = 0, bits = 0;
    for (const ch of s.replace(/=+$/, '')) { value = (value << 6) | alphabet.indexOf(ch); bits += 6; if (bits >= 8) { bits -= 8; out.push((value >>> bits) & 255); } }
    return Uint8Array.from(out);
  }
  function utf8(s) { return Uint8Array.from(unescape(encodeURIComponent(String(s))), c => c.charCodeAt(0)); }
  function decode(bytes) { return decodeURIComponent(escape(Array.from(bytes, b => String.fromCharCode(b)).join(''))); }
  const log = [];
  root.console = { log: (...args) => { if (log.length < 10) log.push(args.map(String).join(' ').slice(0, 300)); }, warn: (...args) => root.console.log(...args) };
  root.btoa = s => b64(Uint8Array.from(String(s), c => c.charCodeAt(0) & 255));
  root.atob = s => Array.from(un64(s), b => String.fromCharCode(b)).join('');
  root.TextEncoder = class { encode(s) { return utf8(s); } };
  root.TextDecoder = class { decode(b) { return decode(new Uint8Array(b.buffer || b, b.byteOffset || 0, b.byteLength)); } };
  const qs = o => Object.keys(o).filter(k => o[k] !== undefined && o[k] !== null).map(k => encodeURIComponent(k) + '=' + encodeURIComponent(String(o[k]))).join('&');
  root.querystring = { stringify: qs };
  root.evalLib = name => { if (!/^querystring\//.test(name)) throw new Error('插件依赖库尚未支持：' + name); };
  root.messageLoop = () => {};
  function transport(settings) {
    const opts = { ...settings };
    if (opts.body instanceof ArrayBuffer || ArrayBuffer.isView(opts.body) || Array.isArray(opts.body)) {
      opts.bodyBase64 = b64(new Uint8Array(opts.body)); delete opts.body;
    }
    const r = JSON.parse(__nativeRequest(JSON.stringify(opts)));
    if (r.error) throw new Error(r.error);
    return r;
  }
  root.request = (settings, callback) => {
    try {
      const r = transport({ ...settings, responseType: settings.raw ? 'base64' : settings.responseType });
      callback(null, { statusCode: r.status }, settings.raw ? Array.from(un64(r.base64)) : r.text);
    } catch (e) { callback(e, { statusCode: 0 }, ''); }
  };
  const api = {
    request: async (url, options = {}) => transport({ ...options, url }),
    query: qs, encodeBase64: s => b64(utf8(s)), decodeBase64: s => decode(un64(s)),
    base64ToBytes: un64, bytesToBase64: b64, utf8: decode,
    crypto: options => JSON.parse(__nativeCrypto(JSON.stringify(options)))
  };
  function word(bytes) {
    bytes = new Uint8Array(bytes); const words = [];
    for (let i = 0; i < bytes.length; i++) words[i >>> 2] = (words[i >>> 2] || 0) | (bytes[i] << (24 - (i % 4) * 8));
    return { bytes, words, sigBytes: bytes.length, toString(enc) { return enc && enc.kind === 'utf8' ? decode(bytes) : Array.from(bytes, b => b.toString(16).padStart(2, '0')).join(''); } };
  }
  const crypto = {
    enc: { Utf8: { kind: 'utf8', parse: s => word(utf8(s)) }, Latin1: { parse: s => word(Uint8Array.from(s, c => c.charCodeAt(0))) }, Hex: { kind: 'hex' } },
    mode: { ECB: {} }, lib: { WordArray: { create: a => word(a) } },
    MD5: a => { const r = api.crypto({ op: 'md5', data: b64(a.bytes) }); if (r.error) throw new Error(r.error); return word(un64(r.base64)); },
    AES: { encrypt: (data, key) => { const r = api.crypto({ op: 'aes-ecb', data: b64(data.bytes), key: b64(key.bytes) }); if (r.error) throw new Error(r.error); return { ciphertext: word(un64(r.base64)) }; } }
  };
  root.__pluginResult = null;
  root.__runPlugin = async function (input) {
    try {
      let registration;
      const register = value => { if (registration) throw new Error('只能注册一个歌词来源'); registration = value; };
      const source = String(input.source || '').replace(/^\s*import\s+crypto\s+from\s+['"]crypto-es\/lib\/index.js['"];?\s*$/gm, '')
        .replace(/\bexport\s+(?=(?:async\s+)?function\b|const\b|let\b|var\b|class\b)/g, '');
      const legacy = new Function('registerLyricsPlugin', 'crypto', 'module', source + '\n;return {getConfig:typeof getConfig==="function"?getConfig:null,getLyrics:typeof getLyrics==="function"?getLyrics:null};')(register, crypto, { exports: {} });
      const cfg = {};
      if (legacy.getConfig) legacy.getConfig(cfg);
      const plugin = registration || { id: input.id || 'legacy', name: cfg.name || input.name || 'JS 歌词插件', version: cfg.version || '1', legacy };
      if (!plugin || !/^[a-z0-9_.-]{1,64}$/i.test(plugin.id) || typeof plugin.name !== 'string' || !plugin.name.trim() || plugin.name.length > 80) throw new Error('插件需要有效的 id 和 name');
      if (!plugin.legacy && (typeof plugin.search !== 'function' || typeof plugin.lyrics !== 'function')) throw new Error('插件需要 search 和 lyrics 方法');
      let result;
      if (input.operation === 'validate') result = { id: plugin.id, name: plugin.name, version: String(plugin.version || '1').slice(0, 40) };
      else if (plugin.legacy) {
        if (!legacy.getLyrics) throw new Error('未找到 getLyrics');
        const found = [], t = input.track || {};
        const meta = { ...t, rawTitle: t.title || '', rawArtist: t.artist || '', rawAlbum: t.album || '', duration: Number(t.duration) || 0 };
        legacy.getLyrics(meta, { createLyric: () => ({}), addLyric: x => { if (found.length < 15) found.push({ ...x, lyricData: x.lyricData ? Array.from(new Uint8Array(x.lyricData)) : undefined }); } });
        // All HTTP callbacks are synchronous in this isolated worker. Promise jobs
        // (used by legacy NetEase plugins) drain before this extra checkpoint.
        await Promise.resolve(); await Promise.resolve();
        result = found.map(x => {
          const text = x.lyricText || (x.lyricData ? decode(Uint8Array.from(x.lyricData)) : '');
          if (/^(krc1|\[offset:0\]\n[^\[])/.test(text) && !/\[\d+:\d+/.test(text)) throw new Error('该旧插件返回 KRC/QRC，请使用随包提供的 LRC 适配版');
          return { trackName: x.title || t.title, artistName: x.artist || t.artist, albumName: x.album || '', duration: Number(x.duration) || 0, text };
        });
      } else if (input.operation === 'search') {
        const items = await plugin.search(input.track || {}, api);
        if (!Array.isArray(items)) throw new Error('search 必须返回候选数组');
        result = items.slice(0, 20).map(x => {
          if (!x || typeof x.trackName !== 'string') throw new Error('候选需要 trackName');
          return { ...x, artistName: String(x.artistName || ''), albumName: String(x.albumName || ''), duration: Number(x.duration) || 0 };
        });
      } else if (input.operation === 'lyrics') {
        const text = input.candidate && input.candidate.text || await plugin.lyrics(input.candidate || {}, api);
        if (typeof text !== 'string' || !text.trim() || text.length > 2 * 1024 * 1024) throw new Error('lyrics 必须返回 LRC 或纯文本');
        result = { text };
      } else throw new Error('未知插件操作');
      root.__pluginResult = JSON.stringify({ data: result });
    } catch (e) { root.__pluginResult = JSON.stringify({ error: String(e.message || e).slice(0, 1000) }); }
  };
})(this);
