// AVSub lyrics plugin API v1. Edit the URLs or mapping here, then import again.
registerLyricsPlugin({
  id: 'custom.kugou', name: '酷狗 JS', version: '1.0',
  async search(track, api) {
    const query = api.query({ ver: 1, man: 'yes', client: 'pc', keyword: [track.artist, track.title].filter(Boolean).join('-'), duration: Math.round(track.duration || 0) * 1000, hash: '' });
    const r = await api.request('https://lyrics.kugou.com/search?' + query);
    if (r.status !== 200) throw new Error('酷狗搜索 HTTP ' + r.status);
    return (r.data.candidates || []).slice(0, 15).map(x => ({ trackName: x.song, artistName: x.singer, duration: x.duration / 1000, id: x.id, accesskey: x.accesskey }));
  },
  async lyrics(candidate, api) {
    const query = api.query({ ver: 1, client: 'pc', id: candidate.id, accesskey: candidate.accesskey, fmt: 'lrc', charset: 'utf8' });
    const r = await api.request('https://lyrics.kugou.com/download?' + query);
    if (r.status !== 200 || !r.data.content) throw new Error('酷狗歌词下载失败');
    return api.decodeBase64(r.data.content);
  }
});
