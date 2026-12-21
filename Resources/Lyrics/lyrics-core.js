(function (root) {
  'use strict';
  const text = typeof module === 'object' && module.exports ? require('./music-text') : root.MusicText;
  function parse(text) {
    text = String(text || '').replace(/^\uFEFF/, '').replace(/\r\n?/g, '\n');
    const offsetMatch = text.match(/\[offset\s*:\s*([+-]?\d+)\s*\]/i);
    const offset = offsetMatch ? Number(offsetMatch[1]) / 1000 : 0;
    const rows = [], plain = [];
    for (const line of text.split('\n')) {
      // YRC is plain text: line start/duration and word start/duration in ms.
      const yrc = line.match(/^\[(\d+),(\d+)\](.*)$/);
      if (yrc) {
        const start = Number(yrc[1]) / 1000 - offset, end = start + Number(yrc[2]) / 1000;
        const tokens = [...yrc[3].matchAll(/\((\d+),(\d+),(\d+)\)/g)];
        const words = tokens.map((m, i) => ({ t: Number(m[1]) / 1000 - offset, end: (Number(m[1]) + Number(m[2])) / 1000 - offset, text: yrc[3].slice(m.index + m[0].length, i + 1 < tokens.length ? tokens[i + 1].index : undefined) }));
        const value = words.map(w => w.text).join('');
        const valid = Number.isFinite(end) && end >= start && tokens.length && !yrc[3].slice(0, tokens[0].index).trim() && words.every((w, i) => w.t >= start && w.end >= w.t && w.end <= end + .001 && (!i || w.t >= words[i - 1].t));
        if (valid && value.trim()) rows.push({ t: start, end, text: value, words });
        continue;
      }
      if (/^\s*\{/.test(line)) continue; // YRC credit metadata is not sung text.
      // LRC mm:ss and extended hh:mm:ss; one, two or three decimal digits.
      const tags = [...line.matchAll(/\[(?:(\d+):)?(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]/g)];
      const content = line.replace(/\[(?:(\d+):)?(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]/g, '').trim();
      const wordTags = [...content.matchAll(/<(?:(\d+):)?(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?>/g)];
      if (tags.length) {
        for (const m of tags) {
          if (Number(m[3]) >= 60 || (m[1] && Number(m[2]) >= 60)) continue;
          const t = Number(m[1] || 0) * 3600 + Number(m[2]) * 60 + Number(m[3]) + Number('0.' + (m[4] || '0')) - offset;
          const row = { t, text: content.replace(/<(?:(\d+):)?(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?>/g, '').trim() || '♪' };
          if (wordTags.length) {
            const first = tags[0], base = Number(first[1] || 0) * 3600 + Number(first[2]) * 60 + Number(first[3]) + Number('0.' + (first[4] || '0')) - offset;
            const words = [];
            if (wordTags[0].index > 0) words.push({ t, text: content.slice(0, wordTags[0].index) });
            let valid = true, previous = t;
            wordTags.forEach((tag, i) => {
              const time = Number(tag[1] || 0) * 3600 + Number(tag[2]) * 60 + Number(tag[3]) + Number('0.' + (tag[4] || '0')) - offset + t - base;
              if (Number(tag[3]) >= 60 || (tag[1] && Number(tag[2]) >= 60) || time < previous) valid = false;
              previous = time;
              words.push({ t: time, text: content.slice(tag.index + tag[0].length, i + 1 < wordTags.length ? wordTags[i + 1].index : undefined) });
            });
            if (valid) row.words = words;
          }
          rows.push(row);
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
  const segmenter = typeof Intl.Segmenter === 'function' ? new Intl.Segmenter(undefined, { granularity: 'grapheme' }) : null;
  function karaokeParts(rows, index, duration) {
    const row = rows[index];
    if (!row) return [];
    // Translations sharing a timestamp use the next distinct line as their end.
    const next = rows.slice(index + 1).find(item => item.t > row.t);
    const end = Number.isFinite(row.end) ? row.end : next ? next.t : Number(duration) > row.t ? Number(duration) : row.t + 4;
    const words = row.words || [{ t: row.t, text: row.text }], parts = [];
    words.forEach((word, i) => {
      const chars = segmenter ? Array.from(segmenter.segment(word.text), item => item.segment) : Array.from(word.text);
      const start = Math.min(end, word.t), stop = row.words ? Math.max(start, Math.min(end, Number.isFinite(word.end) ? word.end : i + 1 < words.length ? words[i + 1].t : start)) : start;
      chars.forEach((text, n) => parts.push({ text, start: start + (stop - start) * n / chars.length, end: start + (stop - start) * (n + 1) / chars.length }));
    });
    return parts;
  }
  function karaokeProgress(part, elapsed, offset) {
    const now = Number(elapsed) + Number(offset || 0);
    return part.end > part.start ? Math.max(0, Math.min(1, (now - part.start) / (part.end - part.start))) : Number(now >= part.start);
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
  function wordTimingMatches(items, track) {
    const matches = autoMatches(items, track), duration = Number(track.duration);
    if (!matches.length) return [];
    const closest = Math.abs(Number(matches[0].duration) - duration);
    // Rounded server metadata is allowed, but never substitute a farther
    // recording just because the closest version has no word timestamps.
    return matches.filter(c => {
      const delta = Math.abs(Number(c.duration) - duration);
      return delta <= 1.5 && delta <= closest + .25;
    });
  }
  const api = { parse, active, karaokeParts, karaokeProgress, normal, searchTrack, sameTrack, autoMatches, wordTimingMatches, trackKey };
  if (typeof module === 'object' && module.exports) module.exports = api;
  else root.LyricsCore = api;
})(typeof window !== 'undefined' ? window : globalThis);
