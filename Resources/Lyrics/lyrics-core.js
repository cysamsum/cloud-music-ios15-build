(function (root) {
  'use strict';
  const text = typeof module === 'object' && module.exports ? require('./music-text') : root.MusicText;
  function parse(text) {
    text = String(text || '').replace(/^\uFEFF/, '').replace(/\r\n?/g, '\n');
    const offsetMatch = text.match(/\[offset\s*:\s*([+-]?\d+)\s*\]/i);
    const offset = offsetMatch ? Number(offsetMatch[1]) / 1000 : 0;
    const rows = [], plain = [];
    for (const line of text.split('\n')) {
      // LRC mm:ss and extended hh:mm:ss; one, two or three decimal digits.
      const tags = [...line.matchAll(/\[(?:(\d+):)?(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]/g)];
      const content = line.replace(/\[(?:(\d+):)?(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]/g, '').trim();
      if (tags.length) {
        for (const m of tags) {
          if (Number(m[3]) >= 60 || (m[1] && Number(m[2]) >= 60)) continue;
          const t = Number(m[1] || 0) * 3600 + Number(m[2]) * 60 + Number(m[3]) + Number('0.' + (m[4] || '0')) - offset;
          rows.push({ t, text: content || '♪' });
        }
      } else if (content && !/^\[(ar|al|ti|au|by|re|ve|length|offset)\s*:.*\]$/i.test(content)) {
        plain.push(content);
      }
    }
    rows.sort((a, b) => a.t - b.t);
    return { rows, plain: plain.join('\n'), synced: rows.length > 0 };
  }
  function active(rows, elapsed, offset) {
    const now = Number(elapsed) + Number(offset || 0);
    let lo = 0, hi = rows.length;
    while (lo < hi) { const mid = (lo + hi) >>> 1; if (rows[mid].t <= now) lo = mid + 1; else hi = mid; }
    const index = lo - 1;
    if (index < 0) return [];
    let first = index;
    while (first > 0 && rows[first - 1].t === rows[index].t) first--;
    return Array.from({ length: index - first + 1 }, (_, n) => n + first);
  }
  function normal(s) { return text.simplify(s).toLowerCase().replace(/[\s\p{P}\p{S}]+/gu, ''); }
  // Query copies only: display metadata, saved lyrics and cache keys stay original.
  function searchTrack(input) {
    const t = { ...input };
    t.originalTitle = input.originalTitle === undefined ? input.title || '' : input.originalTitle;
    t.originalArtist = input.originalArtist === undefined ? input.artist || '' : input.originalArtist;
    t.originalAlbum = input.originalAlbum === undefined ? input.album || '' : input.originalAlbum;
    t.title = text.simplify(input.queryTitle === undefined ? t.originalTitle : input.queryTitle).replace(/\.(mp3|flac|m4a|wav|aac|ogg|opus|ape|wma)$/i, '').replace(/^\s*\d{1,3}[\s._-]+/, '').trim();
    t.artist = text.simplify(input.queryArtist === undefined ? t.originalArtist : input.queryArtist).trim();
    t.album = text.simplify(t.originalAlbum).trim();
    if (!t.artist) {
      const parts = t.title.match(/^(.{1,40}?)\s*[-–—]\s*(.+)$/u);
      if (parts) { t.artist = parts[1].trim(); t.title = parts[2].trim(); }
    }
    return t;
  }
  function sameTrack(candidate, track) {
    track = searchTrack(track);
    return normal(candidate.trackName) === normal(track.title) && normal(candidate.artistName) === normal(track.artist) &&
      Number(track.duration) > 0 && Math.abs(Number(candidate.duration) - Number(track.duration)) <= 3;
  }
  function autoMatches(items, track) {
    track = searchTrack(track);
    const title = normal(track.title), artist = normal(track.artist), duration = Number(track.duration);
    if (!title || !(duration > 0)) return [];
    const namedFile = /[-–—]/.test(String(track.title || ''));
    let matches = items.filter(c => (normal(c.trackName) === title || (!artist && namedFile && normal(c.artistName) && normal(c.artistName + c.trackName) === title)) && Number(c.duration) > 0 && Math.abs(Number(c.duration) - duration) <= 3);
    if (artist) matches = matches.filter(c => normal(c.artistName) === artist);
    else {
      // Some AVSub libraries omit per-track artists. A single singer across the
      // matching title/duration candidates is sufficient; competing singers need
      // manual selection. Album names are never guessed to be artist names.
      const artists = new Set(matches.map(c => normal(c.artistName)).filter(Boolean));
      if (artists.size !== 1) return [];
      matches = matches.filter(c => normal(c.artistName));
    }
    return matches.sort((a, b) => Math.abs(Number(a.duration) - duration) - Math.abs(Number(b.duration) - duration));
  }
  function trackKey(t) { return JSON.stringify([t.title || '', t.artist || '', t.album || '', Math.round(Number(t.duration) || 0)]); }
  const api = { parse, active, normal, searchTrack, sameTrack, autoMatches, trackKey };
  if (typeof module === 'object' && module.exports) module.exports = api;
  else root.LyricsCore = api;
})(typeof window !== 'undefined' ? window : globalThis);
