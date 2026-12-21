/* Adapters for the four user-supplied provider scripts. Host-specific request,
 * man and messageLoop APIs are replaced by the app's asynchronous native bridge.
 * MiniLyrics MBXML protocol: olee/minilyrics-proxy, as referenced in minilyrics.js.
 * NetEase uses the public API URLs from netease.js without its fixed cookie.
 */
(function (root) {
  'use strict';
  const names = { kugou: '酷狗', netease: '网易云', qqmusic: 'QQ 音乐', minilyrics: 'MiniLyrics', lrclib: 'LRCLIB' };
  const order = Object.keys(names);
  const encoder = new TextEncoder(), decoder = new TextDecoder('utf-8');
  function bytes64(bytes) { return btoa(Array.from(bytes, b => String.fromCharCode(b)).join('')); }
  function un64(s) { return Uint8Array.from(atob(s || ''), c => c.charCodeAt(0)); }
  function text64(s) { return decoder.decode(un64(s)); }
  function url(base, params) { return base + '?' + new URLSearchParams(params).toString(); }
  function miniQuery(t) {
    const pairs = [['filetype', 'lyrics'], ['artist', t.artist || ''], ['title', t.title],
      ['client', 'MiniLyrics 7.6.41 for Foobar2000'], ['ProtoVer', '0.9'], ['OnlyMatched', '1'], ['ClientCharEncoding', 'utf-8']];
    const strings = ['searchV1', ...pairs.flat()];
    const table = encoder.encode(strings.join('\0') + '\0CT');
    const body = new Uint8Array(10 + table.length), bv = new DataView(body.buffer);
    body.set([83, 84]); bv.setUint32(2, body.length - 2, true); bv.setUint32(6, strings.length, true); body.set(table, 10);
    const tail = new Uint8Array(7 + pairs.length * 2), tv = new DataView(tail.buffer);
    tv.setUint32(0, pairs.length * 2 + 3, true); tail.set([2, 10], 4);
    for (let i = 0; i < pairs.length * 2; i++) tail[6 + i] = 11 + i;
    tail[tail.length - 1] = 4;
    const result = new Uint8Array(14 + body.length + tail.length), v = new DataView(result.buffer);
    result.set(encoder.encode('MBXML1')); v.setUint32(6, 2, true); v.setUint32(10, result.length, true);
    result.set(body, 14); result.set(tail, 14 + body.length);
    return bytes64(result);
  }
  function miniRead(base64) {
    const packet = un64(base64);
    if (packet.length < 36 || packet[0] !== 2) throw new Error('MiniLyrics 返回格式无效');
    const b = packet.slice(22).map(x => x ^ packet[1]), v = new DataView(b.buffer);
    let pos = 14, nodes = 0;
    if (decoder.decode(b.slice(0, 6)) !== 'MBXML1' || v.getUint32(6, true) !== 2) throw new Error('MiniLyrics 协议版本不支持');
    const need = n => { if (n < 0 || pos + n > b.length) throw new Error('MiniLyrics 数据不完整'); };
    need(10);
    if (b[pos++] !== 83 || b[pos++] !== 84) throw new Error('MiniLyrics 缺少字符串表');
    const length = v.getUint32(pos, true) - 8; pos += 4;
    const count = v.getUint32(pos, true); pos += 4; need(length);
    const strings = decoder.decode(b.slice(pos, pos + length)).split('\0').slice(0, count); pos += length;
    need(4); pos += 4;
    function value() { need(1); const n = b[pos++] - 10; if (n < 0 || n >= strings.length) throw new Error('MiniLyrics 字符串索引无效'); return strings[n]; }
    function node(depth) {
      if (++nodes > 200 || depth > 8) throw new Error('MiniLyrics 数据过多');
      need(2); if (b[pos++] !== 2) throw new Error('MiniLyrics 节点无效');
      const out = { _type: value(), children: [] };
      while (pos < b.length && b[pos] >= 10) { const key = value(); out[key] = value(); }
      need(1);
      if (b[pos] === 3) { pos++; while (pos < b.length && b[pos] !== 4) out.children.push(node(depth + 1)); }
      need(1); if (b[pos++] !== 4) throw new Error('MiniLyrics 节点未结束');
      return out;
    }
    return node(0);
  }
  function create(request, core) {
    async function read(u, options = {}) {
      const r = await request(u, options);
      if (r.status !== 200) throw new Error('HTTP ' + (r.status || '网络错误'));
      return r;
    }
    const candidate = (source, trackName, artistName, albumName, duration, extra) =>
      ({ source, trackName, artistName, albumName, duration: Number(duration) || 0, ...extra });
    async function searchOne(source, t) {
      t = core.searchTrack(t);
      let d;
      if (source === 'kugou') {
        d = (await read(url('https://lyrics.kugou.com/search', { ver: 1, man: 'yes', client: 'pc', keyword: [t.artist, t.title].filter(Boolean).join('-'), duration: Math.round(t.duration || 0) * 1000, hash: '' }))).data;
        return (d.candidates || []).slice(0, 15).map(x => candidate(source, x.song, x.singer, '', x.duration / 1000, { id: x.id, accesskey: x.accesskey }));
      }
      if (source === 'netease') {
        d = (await read(url('https://music.163.com/api/search/get', { s: [t.title, t.artist].filter(Boolean).join(' '), type: 1, limit: 12, offset: 0 }))).data;
        return (d.result && d.result.songs || []).slice(0, 12).map(x => candidate(source, x.name, (x.artists || []).map(a => a.name).join('/'), x.album && x.album.name, x.duration / 1000, { id: x.id }));
      }
      if (source === 'qqmusic') {
        d = (await read(url('https://c.y.qq.com/soso/fcgi-bin/client_search_cp', { format: 'json', n: 12, p: 0, w: [t.title, t.artist].filter(Boolean).join(' '), cr: 1, g_tk: 5381 }))).data;
        return (d.data && d.data.song && d.data.song.list || []).slice(0, 12).map(x => candidate(source, x.songname, (x.singer || []).map(a => a.name).join('/'), x.albumname, x.interval, { id: x.songmid }));
      }
      if (source === 'minilyrics') {
        const r = await read('http://search.crintsoft.com/searchlyrics.htm', { method: 'POST', body: miniQuery(t), responseType: 'base64', miniPacket: true });
        d = miniRead(r.base64);
        return (d.children || []).filter(x => x.link && /\.lrc(?:$|\?)/i.test(x.link)).slice(0, 15).map(x => candidate(source, x.title, x.artist, x.album, x.timelength, { url: new URL(x.link, d.server_url).href }));
      }
      d = (await read(url('https://lrclib.net/api/search', { track_name: t.title, ...(t.artist ? { artist_name: t.artist } : {}) }))).data;
      if (!Array.isArray(d)) throw new Error('LRCLIB 返回格式无效');
      return d.filter(x => x.syncedLyrics || x.plainLyrics || x.instrumental).slice(0, 15).map(x => ({ ...x, source }));
    }
    async function resolve(c) {
      let text = '', d;
      if (c.source === 'kugou') {
        d = (await read(url('https://lyrics.kugou.com/download', { ver: 1, client: 'pc', id: c.id, accesskey: c.accesskey, fmt: 'lrc', charset: 'utf8' }))).data;
        text = text64(d.content);
      } else if (c.source === 'netease') {
        try {
          const timed = (await read(url('https://music.163.com/api/song/lyric/v1', { id: c.id, lv: -1, kv: -1, tv: -1, yv: -1, ytv: -1, yrv: -1 }))).data;
          const yrc = timed.yrc && timed.yrc.lyric || '';
          if (core.parse(yrc).rows.some(row => row.words)) return { ...c, syncedLyrics: yrc, plainLyrics: '' };
        } catch (e) { /* Retain the ordinary lyric fallback. */ }
        d = (await read(url('https://music.163.com/api/song/lyric', { id: c.id, lv: -1, kv: -1, tv: -1 }))).data;
        text = (d.lrc && d.lrc.lyric || '') + '\n' + (d.tlyric && d.tlyric.lyric || '');
      } else if (c.source === 'qqmusic') {
        d = (await read(url('https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg', { songmid: c.id, g_tk: 5381, loginUin: 0, hostUin: 0, inCharset: 'utf8', outCharset: 'utf-8', notice: 0, platform: 'yqq', needNewCode: 1, format: 'json' }))).data;
        text = text64(d.lyric) + (d.trans ? '\n' + text64(d.trans) : '');
      } else if (c.source === 'minilyrics') {
        text = (await read(c.url, { responseType: 'text' })).text || '';
      } else return c;
      if (!text.trim() || /^krc1/.test(text)) throw new Error(names[c.source] + ' 未返回可用 LRC');
      const parsed = core.parse(text);
      if (!parsed.synced && (!parsed.plain || /^\s*</.test(parsed.plain))) throw new Error('歌词内容无效');
      return { ...c, syncedLyrics: parsed.synced ? text : '', plainLyrics: parsed.synced ? '' : text };
    }
    async function searchAll(t, source = 'all') {
      const sources = source === 'all' ? order : [source];
      const results = await Promise.all(sources.map(async s => {
        try { return { source: s, items: await searchOne(s, t) }; }
        catch (e) { return { source: s, items: [], error: e.message }; }
      }));
      return { items: results.flatMap(r => r.items), errors: results.filter(r => r.error).map(r => names[r.source] + '：' + r.error) };
    }
    return { searchOne, searchAll, resolve };
  }
  const api = { create, names, order, miniQuery, miniRead };
  if (typeof module === 'object' && module.exports) module.exports = api; else root.LyricsProviders = api;
})(typeof window !== 'undefined' ? window : globalThis);
