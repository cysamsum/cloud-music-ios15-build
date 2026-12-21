// MiniLyrics MBXML protocol adapted from the user-supplied minilyrics.js.
// Protocol reference: https://github.com/olee/minilyrics-proxy
(function () {
  const encoder = new TextEncoder(), decoder = new TextDecoder('utf-8');
  const bytes64 = b => btoa(Array.from(b, x => String.fromCharCode(x)).join(''));
  const un64 = s => Uint8Array.from(atob(s), c => c.charCodeAt(0));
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
  registerLyricsPlugin({
    id: 'custom.minilyrics', name: 'MiniLyrics JS', version: '1.0',
    async search(track, api) {
      const raw = api.base64ToBytes(miniQuery(track)), salt = new TextEncoder().encode('Mlv1clt4.0');
      const salted = new Uint8Array(raw.length + salt.length); salted.set(raw); salted.set(salt, raw.length);
      const hash = api.crypto({ op: 'md5', data: api.bytesToBase64(salted) });
      if (hash.error) throw new Error(hash.error);
      const key = Math.floor(Array.from(raw).reduce((sum, x) => sum + (x > 127 ? x - 256 : x), 0) / raw.length) & 255;
      const packet = new Uint8Array(raw.length + 22); packet.set([2, key, 4, 0, 0, 0]); packet.set(api.base64ToBytes(hash.base64), 6); packet.set(raw.map(x => x ^ key), 22);
      const r = await api.request('http://search.crintsoft.com/searchlyrics.htm', { method: 'POST', headers: { 'User-Agent': 'MiniLyrics 7.6.41 for Foobar2000', 'Content-Type': 'application/octet-stream' }, body: packet, responseType: 'base64' });
      if (r.status !== 200) throw new Error('MiniLyrics 搜索 HTTP ' + r.status);
      const result = miniRead(r.base64);
      return (result.children || []).filter(x => x.link && /\.lrc(?:$|\?)/i.test(x.link)).slice(0, 15).map(x => ({ trackName: x.title, artistName: x.artist, albumName: x.album || '', duration: Number(x.timelength) || 0, url: result.server_url + x.link }));
    },
    async lyrics(candidate, api) {
      const r = await api.request(candidate.url, { headers: { 'User-Agent': 'MiniLyrics 7.6.41 for Foobar2000' } });
      if (r.status !== 200) throw new Error('MiniLyrics 歌词下载失败');
      return r.text;
    }
  });
})();
