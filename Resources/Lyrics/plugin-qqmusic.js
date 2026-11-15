// Uses the plain LRC endpoints in the supplied qqmusic.js, avoiding QRC decoding.
registerLyricsPlugin({
  id: 'custom.qqmusic', name: 'QQ 音乐 JS', version: '1.0',
  async search(track, api) {
    const q = api.query({ format: 'json', n: 12, p: 0, w: [track.title, track.artist].filter(Boolean).join(' '), cr: 1, g_tk: 5381 });
    const r = await api.request('https://c.y.qq.com/soso/fcgi-bin/client_search_cp?' + q, { headers: { Referer: 'https://y.qq.com' } });
    if (r.status !== 200) throw new Error('QQ 搜索 HTTP ' + r.status);
    return (r.data.data && r.data.data.song && r.data.data.song.list || []).map(x => ({ trackName: x.songname, artistName: (x.singer || []).map(a => a.name).join('/'), albumName: x.albumname, duration: x.interval, id: x.songmid }));
  },
  async lyrics(candidate, api) {
    const q = api.query({ songmid: candidate.id, g_tk: 5381, loginUin: 0, hostUin: 0, inCharset: 'utf8', outCharset: 'utf-8', notice: 0, platform: 'yqq', needNewCode: 1, format: 'json' });
    const r = await api.request('https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?' + q, { headers: { Referer: 'https://y.qq.com' } });
    if (r.status !== 200 || !r.data.lyric) throw new Error('QQ 歌词下载失败');
    return api.decodeBase64(r.data.lyric) + (r.data.trans ? '\n' + api.decodeBase64(r.data.trans) : '');
  }
});
