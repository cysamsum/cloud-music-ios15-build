(function () {
  'use strict';
  const $ = id => document.getElementById(id), core = window.LyricsCore;
  let track = null, identity = '', key = '', cache = Object.create(null), record = null, parsed = core.parse('');
  let version = 0, searchVersion = 0, counter = 0, current = '', manualUntil = 0, lastFollow = -1;
  let importPending = false, pluginImportPending = false, candidates = [], plugins = [];
  let karaokeRows = [], anchorElapsed = 0, anchorTime = 0, animation = 0, lastFrame = 0, webActive = true;
  const pending = new Map();
  function playhead() {
    if (!track) return 0;
    // Native playback time remains authoritative. Interpolate only between its
    // 100 ms samples; stop extrapolating if its actual clock stops arriving.
    const delta = track.playing && track.advancing !== false && webActive && !document.hidden ? Math.min(.25, Math.max(0, (performance.now() - anchorTime) / 1000)) : 0;
    const now = anchorElapsed + delta;
    return Number(track.duration) > 0 ? Math.min(Number(track.duration), now) : now;
  }
  function scheduleAnimation() {
    const running = track && track.playing && track.advancing !== false && parsed.synced && webActive && !document.hidden;
    if (!running) { if (animation) cancelAnimationFrame(animation); animation = 0; return; }
    if (!animation) animation = requestAnimationFrame(time => {
      animation = 0;
      if (time - lastFrame >= 32) { lastFrame = time; paint(); }
      scheduleAnimation();
    });
  }
  function send(action, body = {}) { window.webkit.messageHandlers.avsubLyrics.postMessage({ action, ...body }); }
  function status(text) { $('status').textContent = text; }
  function cacheKey(value) {
    const legacy = core.trackKey(value), stable = value.trackID ? 'track:' + value.trackID : legacy;
    if (!cache[stable] && cache[legacy]) cache[stable] = cache[legacy];
    return stable;
  }
  function stamp(n) { n = Math.max(0, Math.floor(Number(n) || 0)); return Math.floor(n / 60) + ':' + String(n % 60).padStart(2, '0'); }
  function controls() {
    const valid = !!(track && track.title);
    for (const id of ['search', 'manual', 'import']) $(id).disabled = !valid || (id === 'import' && importPending);
    for (const id of ['earlier', 'later', 'offset']) $(id).disabled = !parsed.synced;
  }
  function save() {
    if (!record || !key) return;
    record.savedAt = Date.now(); cache[key] = record;
    send('cache', { key, record });
  }
  function offsetLabel() {
    const n = Number(record && record.offset || 0);
    $('offset').textContent = (n > 0 ? '提前 ' + n.toFixed(1) : n < 0 ? '延后 ' + (-n).toFixed(1) : '偏移 0') + ' 秒 · 重置';
  }
  function display(value, note) {
    record = value; parsed = core.parse(value && value.text); current = ''; manualUntil = 0; lastFollow = -1;
    const el = $('lyrics'); el.replaceChildren(); el.className = ''; karaokeRows = [];
    $('follow').hidden = true;
    if (value && value.instrumental) {
      const p = document.createElement('p'); p.className = 'empty'; p.textContent = '纯音乐，暂无演唱歌词'; el.append(p);
    } else if (parsed.synced) {
      parsed.rows.forEach((row, index) => {
        const p = document.createElement('p'); p.className = 'line';
        p.setAttribute('aria-label', row.text);
        p.setAttribute('role', 'text');
        const parts = core.karaokeParts(parsed.rows, index, track && track.duration);
        const nodes = parts.map(part => { const span = document.createElement('span'); span.className = 'karaoke-char'; span.textContent = part.text; span.setAttribute('aria-hidden', 'true'); p.append(span); return span; });
        karaokeRows.push({ parts, nodes }); el.append(p);
      });
    } else if (parsed.plain) { el.className = 'plain'; el.textContent = parsed.plain; }
    else { const p = document.createElement('p'); p.className = 'empty'; p.textContent = note || '暂无歌词'; el.append(p); }
    $('source').textContent = value ? value.source || '已保存' : '尚未载入';
    $('timing').textContent = parsed.synced ? parsed.rows.some(row => row.words) ? '卡拉 OK · 源逐字时间' : '逐句同步 · 此版本无逐字时间' : parsed.plain ? '纯文本歌词' : '等待歌词';
    $('scroll').scrollTop = 0; offsetLabel(); controls(); paint(); scheduleAnimation();
  }
  function paint() {
    if (!track) return;
    const elapsed = playhead();
    $('time').textContent = stamp(elapsed) + ' / ' + stamp(track.duration);
    $('playPause').textContent = track.playing ? '暂停' : '播放';
    if (!parsed.synced) return;
    const indices = core.active(parsed.rows, elapsed, record && record.offset), token = indices.join(',');
    if (token !== current) {
      for (const p of $('lyrics').querySelectorAll('.current')) p.classList.remove('current');
      for (const n of indices) $('lyrics').children[n].classList.add('current');
      current = token;
    }
    for (const index of indices) {
      const row = karaokeRows[index];
      row.parts.forEach((part, n) => row.nodes[n].style.setProperty('--fill', (core.karaokeProgress(part, elapsed, record && record.offset) * 100).toFixed(2) + '%'));
    }
    if (Date.now() < manualUntil) { $('follow').hidden = false; return; }
    $('follow').hidden = true;
    if (indices.length && lastFollow !== indices[0]) {
      lastFollow = indices[0]; const el = $('lyrics').children[indices[0]], sc = $('scroll');
      const top = sc.scrollTop + el.getBoundingClientRect().top - sc.getBoundingClientRect().top - sc.clientTop - sc.clientHeight * .32;
      sc.scrollTo({ top: Math.max(0, Math.min(sc.scrollHeight - sc.clientHeight, top)), behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth' });
    }
  }
  function nativeRequest(url, options = {}) {
    const rid = String(++counter);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => { pending.delete(rid); reject(new Error('查询超时，请重试或导入 LRC。')); }, 14000);
      pending.set(rid, { resolve, reject, timer }); send('request', { ...options, url, rid });
    });
  }
  const stockProviders = window.LyricsProviders.create(nativeRequest, core);
  const pluginPrefix = 'plugin:';
  function pluginCall(id, operation, args) {
    const rid = String(++counter);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => { pending.delete(rid); reject(new Error('JS 插件执行超时')); }, 35000);
      pending.set(rid, { resolve, reject, timer, pluginId: id }); send('pluginRequest', { id, operation, ...args, rid });
    });
  }
  function sourceName(source) {
    return source && source.startsWith(pluginPrefix) ? (plugins.find(p => pluginPrefix + p.id === source) || {}).name || 'JS 插件' : window.LyricsProviders.names[source] || 'LRCLIB';
  }
  function sources() { return [...plugins.filter(p => p.enabled).map(p => pluginPrefix + p.id), ...window.LyricsProviders.order]; }
  const providers = {
    async searchOne(source, track) {
      track = core.searchTrack(track);
      if (!source.startsWith(pluginPrefix)) return stockProviders.searchOne(source, track);
      const r = await pluginCall(source.slice(pluginPrefix.length), 'search', { track });
      if (!Array.isArray(r.data)) throw new Error('插件候选格式无效');
      return r.data.map(c => ({ ...c, source, pluginTrack: track }));
    },
    async resolve(c) {
      if (!c.source || !c.source.startsWith(pluginPrefix)) return stockProviders.resolve(c);
      const r = c.text ? { data: { text: c.text } } : await pluginCall(c.source.slice(pluginPrefix.length), 'lyrics', { candidate: c, track: c.pluginTrack });
      const text = r.data && r.data.text, parsed = core.parse(text);
      if (!text || (!parsed.synced && !parsed.plain)) throw new Error('插件未返回可用歌词');
      return { ...c, syncedLyrics: parsed.synced ? text : '', plainLyrics: parsed.synced ? '' : text };
    },
    async searchAll(track, source) {
      const selected = source === 'all' ? sources() : [source];
      const results = await Promise.all(selected.map(async s => {
        try { return { items: await providers.searchOne(s, track) }; }
        catch (e) { return { items: [], error: sourceName(s) + '：' + e.message }; }
      }));
      return { items: results.flatMap(r => r.items), errors: results.filter(r => r.error).map(r => r.error) };
    }
  };
  function showPluginManager() {
    const d = $('pluginManager');
    if (!d.open) { if (typeof d.showModal === 'function') d.showModal(); else d.setAttribute('open', ''); }
  }
  function renderPlugins() {
    const list = $('pluginList'); list.replaceChildren();
    for (const p of plugins) {
      const row = document.createElement('div'); row.className = 'plugin-row';
      const label = document.createElement('strong'); label.textContent = p.name + ' · ' + p.version;
      const actions = document.createElement('div'); actions.className = 'plugin-actions';
      for (const [title, action] of [[p.enabled ? '停用' : '启用', 'pluginToggle'], ['导出 JS', 'pluginExport'], ['删除', 'pluginRemove']]) {
        const b = document.createElement('button'); b.textContent = title;
        b.addEventListener('click', () => { ++version; ++searchVersion; send(action, { id: p.id }); }); actions.append(b);
      }
      row.append(label, actions);
      if (p.error) { const error = document.createElement('p'); error.className = 'plugin-error'; error.textContent = p.error; row.append(error); }
      list.append(row);
    }
    $('pluginCount').textContent = plugins.length ? '已导入 ' + plugins.length + ' 个来源，启用的插件优先参与自动匹配。' : '尚未导入 JS 插件。';
    const selected = $('querySource').value || 'all'; $('querySource').replaceChildren();
    for (const [value, label] of [['all', '全部来源'], ...sources().map(s => [s, sourceName(s)])]) {
      const option = document.createElement('option'); option.value = value; option.textContent = label; $('querySource').append(option);
    }
    $('querySource').value = selected === 'all' || sources().includes(selected) ? selected : 'all';
  }

  function request(endpoint, params) {
    return nativeRequest('https://lrclib.net/api/' + endpoint + '?' + new URLSearchParams(params).toString());
  }
  function recordFor(c) {
    return { text: c.syncedLyrics || c.plainLyrics || '', instrumental: !!c.instrumental, source: sourceName(c.source), matchedDuration: Number(c.duration) || 0, offset: 0 };
  }
  function scheduleWordTiming() {
    const saved = record, snapshot = track && { ...track }, targetKey = key, mine = version;
    if (!saved || !snapshot || !(Number(snapshot.duration) > 0) || saved.manual || saved.source === '本地导入' || saved.instrumental || core.parse(saved.text).rows.some(row => row.words) || Date.now() - Number(saved.timingCheckedAt || 0) < 86400000) return;
    const valid = () => mine === version && key === targetKey && record === saved;
    setTimeout(async () => {
      if (!valid()) return;
      try {
        const found = await stockProviders.searchOne('netease', snapshot);
        if (!valid()) return;
        for (const candidate of core.wordTimingMatches(found, snapshot).slice(0, 2)) {
          const value = await stockProviders.resolve(candidate);
          if (!valid()) return;
          const timed = core.parse(value.syncedLyrics), original = core.normal(core.parse(saved.text).rows.map(row => row.text).join(''));
          const lines = timed.rows.filter(row => row.words).map(row => core.normal(row.text)).filter(Boolean);
          const length = lines.reduce((n, line) => n + line.length, 0), matching = lines.reduce((n, line) => n + (original.includes(line) ? line.length : 0), 0);
          if (length && matching / length >= .65) {
            display({ ...recordFor(value), offset: Number(saved.offset || 0), timingCheckedAt: Date.now() }); save();
            status('已切换为源逐字时间，停顿和字音时长按歌词数据同步。'); return;
          }
        }
      } catch (e) { /* The saved line lyrics remain immediately available offline. */ }
      if (valid()) { saved.timingCheckedAt = Date.now(); save(); status('此版本暂未取得逐字时间，保留逐句同步。'); }
    }, 300);
  }
  function accept(c, manual = false) {
    if (!c || (!c.syncedLyrics && !c.plainLyrics && !c.instrumental)) return;
    display({ ...recordFor(c), manual }); save(); scheduleWordTiming();
    status(c.instrumental ? '这首歌曲被标记为纯音乐。' : parsed.synced ? '歌词已保存，可离线查看。不同步时可在下方调整。' : '找到纯文本歌词；可导入 LRC 获得时间同步。');
  }
  function showCandidates(items) {
    candidates = items.filter(Boolean).slice(0, 75);
    $('results').replaceChildren();
    $('resultsStatus').textContent = candidates.length ? '请选择对应版本，避免现场版、翻唱版或时长不同造成错位。' : '未找到歌词，可修改歌名或导入本地 LRC。';
    for (const c of candidates) {
      const b = document.createElement('button'); b.className = 'candidate';
      const title = document.createElement('strong'); title.textContent = c.trackName || '未知歌曲';
      const sub = document.createElement('span'); sub.textContent = [sourceName(c.source), c.artistName, c.albumName, c.duration ? stamp(c.duration) : ''].filter(Boolean).join(' · ');
      const badge = document.createElement('em'); badge.textContent = c.syncedLyrics ? '同步歌词' : c.instrumental ? '纯音乐' : c.plainLyrics ? '纯文本' : '点击加载歌词';
      b.append(title, sub, badge); b.addEventListener('click', () => choose(c)); $('results').append(b);
    }
  }
  function openChooser() {
    $('find').disabled = false;
    $('queryTitle').value = track && track.title || ''; $('queryArtist').value = track && track.artist || '';
    if (!$('chooser').open) {
      // HTML dialog.showModal was introduced in iOS 15.4. Fallback supports 15.0–15.3.
      if (typeof $('chooser').showModal === 'function') $('chooser').showModal();
      else $('chooser').setAttribute('open', '');
    }
  }
  function hideChooser() {
    ++searchVersion;
    if (typeof $('chooser').close === 'function') $('chooser').close(); else $('chooser').removeAttribute('open');
  }
  async function choose(c) {
    const mine = ++version, targetKey = key;
    ++searchVersion; status('正在加载' + (sourceName(c.source)) + '歌词…');
    try {
      const resolved = await providers.resolve(c);
      if (mine !== version || key !== targetKey) return;
      accept(resolved, true); hideChooser();
    } catch (e) { if (mine === version && key === targetKey) { status(e.message); $('resultsStatus').textContent = e.message + '，可选择其他结果。'; } }
  }
  async function lookup(force) {
    if (!track || !track.title) return;
    const mine = ++version, snapshot = { ...track }, targetKey = key;
    if (!force && cache[key]) { display(cache[key]); status('已载入本地保存的歌词。'); scheduleWordTiming(); return; }
    const valid = () => mine === version && key === targetKey;
    const items = [], errors = [];
    // The old exact lookup may return 400/503. Every failure now falls through.
    try {
      if (plugins.some(p => p.enabled)) throw new Error("Use imported sources first");
      const query = core.searchTrack(snapshot);
      const params = { track_name: query.title, artist_name: query.artist || '' };
      if (query.album) params.album_name = query.album;
      if (snapshot.duration > 0) params.duration = String(Math.round(snapshot.duration));
      status('正在匹配歌词…');
      const exact = await request('get', params);
      if (!valid()) return;
      if (exact.status === 200 && exact.data && core.autoMatches([exact.data], snapshot).length && (exact.data.syncedLyrics || exact.data.plainLyrics || exact.data.instrumental)) {
        if (!core.parse(exact.data.syncedLyrics).rows.some(row => row.words) || core.wordTimingMatches([exact.data], snapshot).length) { accept(exact.data); return; }
      }
    } catch (e) { /* Continue with independent providers, including offline failures. */ }
    if (!valid()) return;
    for (const source of sources()) {
      status('正在搜索' + sourceName(source) + '…');
      try {
        const found = await providers.searchOne(source, snapshot);
        if (!valid()) return;
        items.push(...found);
        // Try the closest recording first; word data has a tighter version gate.
        const wordMatches = core.wordTimingMatches(found, snapshot);
        for (const candidate of core.autoMatches(found, snapshot).slice(0, 2)) {
          try {
            const resolved = await providers.resolve(candidate);
            if (!valid()) return;
            if (core.parse(resolved.syncedLyrics).rows.some(row => row.words) && !wordMatches.includes(candidate)) continue;
            accept(resolved); return;
          } catch (e) { errors.push(sourceName(source) + '：' + e.message); }
          if (!valid()) return;
        }
      } catch (e) { errors.push(sourceName(source) + '：' + e.message); }
      if (!valid()) return;
    }
    showCandidates(items);
    if (items.length) status('找到其他版本，点“手动搜索”选择歌词。');
    else {
      if (!record) display(null, '暂时没有找到歌词');
      status(errors.length === sources().length ? '各来源暂未返回可用结果，请重试或导入 LRC。' : '未匹配到歌词，可修改歌名搜索或导入 LRC。');
    }
  }
  async function manualSearch(event) {
    event.preventDefault(); ++version;
    const mine = ++searchVersion, targetKey = key;
    const title = $('queryTitle').value.trim(), artist = $('queryArtist').value.trim();
    if (!title) return;
    $('find').disabled = true; $('resultsStatus').textContent = '正在搜索…'; $('results').replaceChildren();
    try {
      const result = await providers.searchAll({ title, artist, duration: track && track.duration || 0 }, $('querySource').value || 'all');
      if (mine !== searchVersion || key !== targetKey) return;
      showCandidates(result.items);
      if (result.errors.length) $('resultsStatus').textContent += ' 部分来源未成功：' + result.errors.join('；');
    } catch (e) { if (mine === searchVersion && key === targetKey) $('resultsStatus').textContent = e.message; }
    finally { if (mine === searchVersion) $('find').disabled = false; }
  }
  window.AVSubLyrics = {
    setActive(value) { webActive = !!value; anchorElapsed = Number(track && track.elapsed) || 0; anchorTime = performance.now(); paint(); scheduleAnimation(); },
    plugins(value) {
      const defaults = ['custom.kugou', 'custom.netease', 'custom.qqmusic', 'custom.minilyrics'];
      plugins = Array.isArray(value) ? value.slice().sort((a, b) => defaults.indexOf(a.id) - defaults.indexOf(b.id)) : [];
      renderPlugins();
    },
    pluginImported(value) {
      pluginImportPending = false; $('importPlugin').disabled = false;
      $('pluginStatus').textContent = value.error || (value.data ? '已导入 ' + value.data.name + '，相同 id 会更新原插件。' : '已取消导入');
      showPluginManager();
    },
    restoreCache(value) { cache = Object.assign(Object.create(null), value || {}); },
    update(value) {
      // AVPlayer can refine a transcoded stream's duration repeatedly. Duration
      // changes must not clear the current LRC, restart lookup or reset scrolling.
      const next = value && value.title ? value.trackID || JSON.stringify([value.title, value.artist, value.album]) : '';
      const previousDuration = track && Number(track.duration) || 0;
      const sameClock = next === identity && track && Number(track.elapsed) === Number(value.elapsed) && !!track.playing === !!value.playing && track.advancing === value.advancing;
      track = value;
      if (!sameClock) { anchorElapsed = Number(value.elapsed) || 0; anchorTime = performance.now(); }
      if (next !== identity) {
        identity = next; key = next ? cacheKey(value) : ''; ++version; hideChooser(); $('find').disabled = false; candidates = []; $('results').replaceChildren();
        $('title').textContent = value.title || '等待播放';
        $('artist').textContent = [value.artist, value.album].filter(Boolean).join(' · ') || '播放歌曲后显示歌词';
        display(null, value.title ? '正在查找歌词…' : '播放一首歌曲后查看歌词');
        if (key) lookup(false); else status('播放一首歌曲后，自动查找歌词。');
      } else if (key && !record && previousDuration <= 0 && Number(value.duration) > 0) {
        key = cacheKey(value); lookup(false);
      } else if (key && record && previousDuration <= 0 && Number(value.duration) > 0) {
        scheduleWordTiming();
      }
      if (Number(value.duration) !== previousDuration) karaokeRows.forEach((row, index) => { row.parts = core.karaokeParts(parsed.rows, index, value.duration); });
      paint(); controls(); scheduleAnimation();
    },
    response(value) {
      const p = pending.get(value.rid); if (!p) return;
      clearTimeout(p.timer); pending.delete(value.rid);
      if (p.pluginId) { const plugin = plugins.find(item => item.id === p.pluginId); if (plugin) { plugin.error = value.error || ''; renderPlugins(); } }
      if (value.error) p.reject(new Error(value.error)); else p.resolve(value);
    },
    imported(value) {
      importPending = false; controls();
      if (value.error) { status(value.error); return; }
      if (!value.text || !value.key) return;
      const valueParsed = core.parse(value.text);
      if (!valueParsed.synced && !valueParsed.plain) { status('文件中没有可显示的歌词。'); return; }
      const imported = { text: value.text, source: '本地导入', offset: 0, savedAt: Date.now() };
      cache[value.key] = imported; send('cache', { key: value.key, record: imported });
      if (value.key === key) { ++version; ++searchVersion; display(imported); status(valueParsed.synced ? '本地 LRC 已保存，正在同步播放。' : '已导入纯文本歌词。'); }
      else status('歌词已保存到导入时选定的歌曲。');
    }
  };
  $('managePlugins').onclick = showPluginManager;
  $('dismissPlugins').onclick = () => { if (typeof $('pluginManager').close === 'function') $('pluginManager').close(); else $('pluginManager').removeAttribute('open'); };
  $('importPlugin').onclick = () => {
    if (pluginImportPending) return; ++version; ++searchVersion; pluginImportPending = true; $('importPlugin').disabled = true;
    $('pluginStatus').textContent = '请选择 .js 文件…'; send('importPlugin');
  };
  $('close').onclick = () => send('close');
  $('search').onclick = () => lookup(true);
  $('manual').onclick = () => { ++version; openChooser(); if (candidates.length) showCandidates(candidates); else $('resultsStatus').textContent = '可以修改歌名和歌手，选择匹配的歌曲版本。'; };
  $('dismiss').onclick = hideChooser;
  $('searchForm').onsubmit = manualSearch;
  $('import').onclick = () => { if (!key) return; ++version; importPending = true; controls(); send('import', { key }); };
  $('previous').onclick = () => send('previous'); $('next').onclick = () => send('next'); $('playPause').onclick = () => send('playPause');
  function adjust(delta) { if (!record || !parsed.synced) return; record.offset = Math.max(-60, Math.min(60, Math.round(((record.offset || 0) + delta) * 10) / 10)); offsetLabel(); save(); lastFollow = -1; paint(); }
  $('earlier').onclick = () => adjust(.5); $('later').onclick = () => adjust(-.5);
  $('offset').onclick = () => { if (record) adjust(-Number(record.offset || 0)); };
  $('scroll').addEventListener('touchstart', () => { manualUntil = Date.now() + 8000; lastFollow = -1; }, { passive: true });
  $('scroll').addEventListener('wheel', () => { manualUntil = Date.now() + 8000; lastFollow = -1; }, { passive: true });
  $('follow').onclick = () => { manualUntil = 0; lastFollow = -1; paint(); };
  document.addEventListener('visibilitychange', () => { anchorElapsed = Number(track && track.elapsed) || 0; anchorTime = performance.now(); paint(); scheduleAnimation(); });
  // A new WKWebView or embedded layout may initially have zero available height.
  // Re-centre after the actual viewport is established, without a polling timer.
  if (typeof ResizeObserver === 'function') {
    const observer = new ResizeObserver(() => { lastFollow = -1; paint(); });
    observer.observe($('scroll'));
    window.addEventListener('pagehide', () => observer.disconnect(), { once: true });
  }
  controls();
})();
