// Adapted from the user-supplied netease.js; no fixed login cookie required.
registerLyricsPlugin({
  id: 'custom.netease', name: '网易云 JS', version: '1.1',
  async search(track, api) {
    const q = api.query({ s: [track.title, track.artist].filter(Boolean).join(' '), type: 1, limit: 12, offset: 0 });
    const r = await api.request('https://music.163.com/api/search/get?' + q, { headers: { Referer: 'https://music.163.com' } });
    if (r.status !== 200) throw new Error('网易云搜索 HTTP ' + r.status);
    return (r.data.result && r.data.result.songs || []).map(x => ({ trackName: x.name, artistName: (x.artists || []).map(a => a.name).join('/'), albumName: x.album && x.album.name, duration: x.duration / 1000, id: x.id }));
  },
  async lyrics(candidate, api) {
    try {
      const timed = await api.request('https://music.163.com/api/song/lyric/v1?' + api.query({ id: candidate.id, lv: -1, kv: -1, tv: -1, yv: -1, ytv: -1, yrv: -1 }), { headers: { Referer: 'https://music.163.com' } });
      const yrc = timed.data && timed.data.yrc && timed.data.yrc.lyric;
      if (timed.status === 200 && /^\[\d+,\d+\]\(\d+,\d+,\d+\)/m.test(yrc || '')) return yrc;
    } catch (e) { /* A provider without word timing still supports line lyrics. */ }
    const r = await api.request('https://music.163.com/api/song/lyric?' + api.query({ id: candidate.id, lv: -1, kv: -1, tv: -1 }), { headers: { Referer: 'https://music.163.com' } });
    if (r.status !== 200) throw new Error('网易云歌词下载失败');
    return (r.data.lrc && r.data.lrc.lyric || '') + '\n' + (r.data.tlyric && r.data.tlyric.lyric || '');
  }
});
