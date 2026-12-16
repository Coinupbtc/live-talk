(() => {
  'use strict';

  const STORAGE_KEY = 'livetalk_watch_v1';
  const MAX_EVENTS = 40;
  const DIFF_POLL_MS = 5000;
  const PREVIEW_POLL_MS = 4000;
  const DESKTOP_POLL_MS = 12000;

  const BLANK_GIF = 'data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7';

  const state = {
    base: '/',
    send: null,
    isWsOpen: null,
    unlockAudio: null,
    toggleMic: null,
    onVoiceEyesChange: null,
    showNotice: null,
    open: false,
    tab: 'diff',
    repo: '',
    previewPath: '/today/',
    presets: [],
    autoReload: true,
    fps: 3,
    monitor: 0,
    voiceEyes: false,
    liveWanted: true,
    desktopOnline: false,
    desktopExpanded: false,
    events: [],
    projectsLoaded: false,
    previewLoadedFor: '',
    previewStamp: null,
    diffTimer: null,
    previewTimer: null,
    desktopTimer: null,
    diffReqSeq: 0,
    replyTurnId: null,
    replyText: '',
    streamActive: false,
    streamRetries: 0,
    streamRetryTimer: null,
    initialized: false,
  };

  const $ = (id) => document.getElementById(id);

  function api(path) {
    const b = state.base || '/';
    return b.endsWith('/') ? b + path : b + '/' + path;
  }

  function savePrefs() {
    try {
      localStorage.setItem(STORAGE_KEY, JSON.stringify({
        tab: state.tab,
        repo: state.repo,
        previewPath: state.previewPath,
        autoReload: state.autoReload,
        fps: state.fps,
        monitor: state.monitor,
      }));
    } catch (_) { /* ignore */ }
  }

  function loadPrefs() {
    try {
      const raw = localStorage.getItem(STORAGE_KEY);
      if (!raw) return;
      const p = JSON.parse(raw);
      if (p && typeof p === 'object') {
        if (p.tab === 'diff' || p.tab === 'preview' || p.tab === 'desktop') state.tab = p.tab;
        if (typeof p.repo === 'string') state.repo = p.repo;
        if (typeof p.previewPath === 'string' && p.previewPath.startsWith('/')) state.previewPath = p.previewPath;
        if (typeof p.autoReload === 'boolean') state.autoReload = p.autoReload;
        if (typeof p.fps === 'number' && [1, 3, 5].includes(p.fps)) state.fps = p.fps;
        if (typeof p.monitor === 'number' && p.monitor >= 0) state.monitor = p.monitor;
      }
    } catch (_) { /* ignore */ }
  }

  function clearTimer(key) {
    if (state[key]) {
      clearInterval(state[key]);
      state[key] = null;
    }
  }

  function stopAllPollers() {
    clearTimer('diffTimer');
    clearTimer('previewTimer');
    clearTimer('desktopTimer');
  }

  function setDesktopExpanded(on) {
    state.desktopExpanded = !!on;
    const app = $('app');
    if (app) app.classList.toggle('desktop-full', state.desktopExpanded);
    const btn = $('desktopExpandBtn');
    if (btn) {
      btn.textContent = state.desktopExpanded ? 'Exit Full' : 'Expand';
      btn.classList.toggle('active', state.desktopExpanded);
    }
  }

  function syncLiveBtn() {
    const liveBtn = $('desktopLiveBtn');
    if (!liveBtn) return;
    liveBtn.textContent = state.liveWanted ? 'Pause' : 'Resume';
    liveBtn.classList.toggle('active', !state.liveWanted);
  }

  function stopDesktopStream() {
    state.streamActive = false;
    state.streamRetries = 0;
    if (state.streamRetryTimer) {
      clearTimeout(state.streamRetryTimer);
      state.streamRetryTimer = null;
    }
    setDesktopExpanded(false);
    const img = $('desktopImg');
    if (img) {
      // Force WebKit/iOS Safari to abort active multipart/x-mixed-replace socket immediately.
      img.src = BLANK_GIF;
      img.removeAttribute('src');
      img.hidden = true;
    }
  }

  function showDesktopEmpty(text) {
    const empty = $('desktopEmpty');
    const emptyText = $('desktopEmptyText');
    if (emptyText) emptyText.textContent = text || '';
    if (empty) empty.hidden = false;
  }

  function hideDesktopEmpty() {
    const empty = $('desktopEmpty');
    if (empty) empty.hidden = true;
  }

  function setStatusPill(text, online) {
    const pill = $('desktopStatusPill');
    if (pill) {
      pill.textContent = text;
      pill.classList.toggle('online', online === true);
      pill.classList.toggle('offline', online === false);
    }
  }

  function setMode(mode) {
    const isWatch = mode === 'watch';
    state.open = isWatch;

    const chatBtn = $('modeChatBtn');
    const watchBtn = $('modeWatchBtn');
    if (chatBtn) {
      chatBtn.classList.toggle('active', !isWatch);
      chatBtn.setAttribute('aria-selected', String(!isWatch));
    }
    if (watchBtn) {
      watchBtn.classList.toggle('active', isWatch);
      watchBtn.setAttribute('aria-selected', String(isWatch));
    }

    const app = $('app');
    if (app) app.classList.toggle('watch-open', isWatch);

    const panel = $('watchPanel');
    const talk = $('talk');
    if (panel) panel.hidden = !isWatch;
    if (talk) talk.hidden = isWatch;

    if (isWatch) {
      const dot = $('watchBadgeDot');
      if (dot) dot.hidden = true;
      setTab(state.tab);
    } else {
      stopAllPollers();
      stopDesktopStream();
    }
  }

  function setTab(tab) {
    if (tab !== 'diff' && tab !== 'preview' && tab !== 'desktop') tab = 'diff';
    state.tab = tab;
    savePrefs();

    document.querySelectorAll('.watch-tab').forEach((el) => {
      const active = el.getAttribute('data-tab') === tab;
      el.classList.toggle('active', active);
      el.setAttribute('aria-selected', String(active));
    });

    const panes = {
      diff: $('watchDiffPane'),
      preview: $('watchPreviewPane'),
      desktop: $('watchDesktopPane'),
    };
    Object.keys(panes).forEach((k) => {
      if (panes[k]) panes[k].hidden = k !== tab;
    });

    clearTimer('diffTimer');
    clearTimer('previewTimer');
    clearTimer('desktopTimer');
    if (tab !== 'desktop') stopDesktopStream();

    if (!state.open) return;

    if (tab === 'diff') {
      ensureProjects().then(() => {
        refreshDiff();
        startDiffPolling();
      });
    } else if (tab === 'preview') {
      ensureProjects().then(() => {
        renderPresets();
        loadPreview(false);
        startPreviewPolling();
      });
    } else if (tab === 'desktop') {
      refreshDesktopStatus(true);
      startDesktopPolling();
    }
  }

  async function ensureProjects() {
    if (state.projectsLoaded) return;
    const sel = $('watchRepoSel');
    if (!sel) return;
    try {
      const res = await fetch(api('api/watch/projects'));
      if (!res.ok) return;
      const data = await res.json();
      const projects = Array.isArray(data.projects) ? data.projects : (Array.isArray(data) ? data : []);
      if (Array.isArray(data.presets) && data.presets.length > 0) {
        state.presets = data.presets.filter((x) => x && typeof x.path === 'string' && x.path.startsWith('/'));
      }
      sel.textContent = '';
      projects.forEach((p) => {
        const name = typeof p === 'string' ? p : (p.name || p.id || '');
        if (!name) return;
        const opt = document.createElement('option');
        opt.value = name;
        opt.textContent = name;
        sel.appendChild(opt);
      });
      if (state.repo && projects.some((p) => (typeof p === 'string' ? p : (p.name || p.id)) === state.repo)) {
        sel.value = state.repo;
      } else if (sel.options.length > 0) {
        state.repo = sel.value;
      }
      state.projectsLoaded = true;
    } catch (_) { /* ignore */ }
  }

  function startDiffPolling() {
    clearTimer('diffTimer');
    state.diffTimer = setInterval(() => {
      if (state.open && state.tab === 'diff' && !document.hidden) refreshDiff();
    }, DIFF_POLL_MS);
  }

  async function refreshDiff() {
    const repo = state.repo || ($('watchRepoSel') && $('watchRepoSel').value) || '';
    if (!repo) return;
    const reqSeq = ++state.diffReqSeq;
    try {
      const [actRes, diffRes] = await Promise.all([
        fetch(api('api/watch/activity?repo=' + encodeURIComponent(repo))),
        fetch(api('api/watch/diff?repo=' + encodeURIComponent(repo))),
      ]);
      if (reqSeq !== state.diffReqSeq) return;
      if (actRes.ok) {
        const act = await actRes.json();
        const list = Array.isArray(act.events) ? act.events : (Array.isArray(act) ? act : []);
        if (list.length) {
          list.forEach((ev) => prependEvent(ev));
        }
        renderActivity();
      }
      if (diffRes.ok) {
        const diff = await diffRes.json();
        if (reqSeq !== state.diffReqSeq) return;
        renderDiff(diff);
      }
    } catch (_) { /* ignore */ }
  }

  function renderDiff(data) {
    const branchPill = $('watchBranchPill');
    if (branchPill) branchPill.textContent = (data && data.branch) || '—';

    const dirtyList = $('watchDirtyList');
    const dirtyCount = $('watchDirtyCount');
    if (dirtyList) {
      dirtyList.textContent = '';
      const rawDirty = data && (Array.isArray(data.dirty_files) ? data.dirty_files : data.dirty);
      const dirty = Array.isArray(rawDirty) ? rawDirty : [];
      if (dirtyCount) dirtyCount.textContent = dirty.length ? '(' + dirty.length + ')' : '';
      if (dirty.length === 0) {
        const empty = document.createElement('div');
        empty.className = 'dirty-empty';
        empty.textContent = 'Clean tree';
        dirtyList.appendChild(empty);
      } else {
        dirty.forEach((item) => {
          const chip = document.createElement('div');
          chip.className = 'dirty-chip';
          const code = document.createElement('span');
          code.className = 'dirty-code';
          code.textContent = (item && item.code) || '?';
          const path = document.createElement('span');
          path.className = 'dirty-path';
          path.textContent = (item && item.path) || '';
          chip.appendChild(code);
          chip.appendChild(path);
          dirtyList.appendChild(chip);
        });
      }
    }

    const pre = $('watchDiffPre');
    if (pre) {
      pre.textContent = '';
      const text = (data && data.diff_text) || '';
      if (!text.trim()) {
        const empty = document.createElement('div');
        empty.className = 'diff-empty';
        empty.textContent = 'Working tree is clean.';
        pre.appendChild(empty);
      } else {
        const lines = text.split('\n');
        lines.forEach((line) => {
          const span = document.createElement('span');
          let cls = 'diff-line';
          if (line.startsWith('@@')) cls += ' diff-hunk';
          else if (line.startsWith('+++') || line.startsWith('---') || line.startsWith('diff --git') || line.startsWith('index ')) cls += ' diff-meta';
          else if (line.startsWith('+')) cls += ' diff-add';
          else if (line.startsWith('-')) cls += ' diff-del';
          span.className = cls;
          span.textContent = line + '\n';
          pre.appendChild(span);
        });
      }
    }

    const commitsList = $('watchCommitsList');
    if (commitsList) {
      commitsList.textContent = '';
      const rawCommits = data && (Array.isArray(data.recent_commits) ? data.recent_commits : data.commits);
      const commits = Array.isArray(rawCommits) ? rawCommits : [];
      commits.forEach((c) => {
        const row = document.createElement('div');
        row.className = 'commit-row';
        const hash = document.createElement('span');
        hash.className = 'commit-hash';
        hash.textContent = (c && c.hash) || '';
        const rel = document.createElement('span');
        rel.className = 'commit-rel';
        rel.textContent = (c && c.rel) || '';
        const msg = document.createElement('span');
        msg.className = 'commit-msg';
        msg.textContent = (c && c.msg) || '';
        row.appendChild(hash);
        row.appendChild(rel);
        row.appendChild(msg);
        commitsList.appendChild(row);
      });
    }
  }

  function validatePreviewPath(raw) {
    const errEl = $('watchPreviewErr');
    const s = String(raw || '').trim();
    let err = '';
    if (!s) err = 'Path is required.';
    else if (!s.startsWith('/')) err = 'Path must start with /.';
    else if (s.startsWith('//')) err = 'Path must not start with //.';
    else if (s.includes('//')) err = 'Path must not contain //.';
    else if (s.includes('..')) err = 'Path must not contain ..';
    else if (s.includes('%')) err = 'Path must not contain %.';
    else if (s.includes('\\')) err = 'Path must not contain backslashes.';
    else if (/\s/.test(s)) err = 'Path must not contain whitespace.';
    else if (s.length > 120) err = 'Path is too long.';
    if (errEl) {
      errEl.textContent = err;
      errEl.hidden = !err;
    }
    return err ? null : s;
  }

  function renderPresets() {
    const row = $('watchPresetsRow');
    if (!row) return;
    row.textContent = '';
    const presets = state.presets.length ? state.presets : [];
    if (!presets.length) return;
    presets.forEach((item) => {
      const p = typeof item === 'string' ? item : item.path;
      const label = typeof item === 'string' ? item : (item.name || item.path);
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = 'preset-chip' + (state.previewPath === p ? ' active' : '');
      btn.textContent = label;
      btn.dataset.path = p;
      btn.addEventListener('click', () => {
        const input = $('watchPreviewInput');
        if (input) input.value = p;
        state.previewPath = p;
        savePrefs();
        loadPreview(true);
      });
      row.appendChild(btn);
    });
  }

  function loadPreview(force) {
    const input = $('watchPreviewInput');
    const raw = (input && input.value.trim()) ? input.value : (state.previewPath || '/today/');
    const valid = validatePreviewPath(raw);
    if (!valid) return;
    state.previewPath = valid;
    if (input) input.value = valid;
    savePrefs();

    document.querySelectorAll('#watchPresetsRow .preset-chip').forEach((el) => {
      el.classList.toggle('active', el.dataset.path === valid);
    });

    const frame = $('watchPreviewFrame');
    const open = $('watchPreviewOpen');
    if (open) open.href = valid;

    if (!force && state.previewLoadedFor === valid && frame && frame.src) return;

    if (frame) {
      try {
        const u = new URL(valid, location.origin);
        u.searchParams.set('_lt', String(Date.now()));
        frame.src = u.toString();
      } catch (_) { /* ignore */ }
    }
    state.previewLoadedFor = valid;
    state.previewStamp = null;
  }

  function startPreviewPolling() {
    clearTimer('previewTimer');
    state.previewTimer = setInterval(async () => {
      if (!state.open || state.tab !== 'preview' || document.hidden || !state.autoReload) return;
      const path = state.previewPath;
      if (!path) return;
      try {
        const res = await fetch(api('api/watch/preview-stamp?path=' + encodeURIComponent(path)));
        if (!res.ok) return;
        const data = await res.json();
        const stamp = data && (data.stamp || data.mtime || data.hash);
        if (stamp == null) return;
        if (state.previewStamp == null) {
          state.previewStamp = stamp;
        } else if (stamp !== state.previewStamp) {
          state.previewStamp = stamp;
          loadPreview(true);
        }
      } catch (_) { /* ignore */ }
    }, PREVIEW_POLL_MS);
  }

  function startDesktopPolling() {
    clearTimer('desktopTimer');
    state.desktopTimer = setInterval(() => {
      if (!state.open || state.tab !== 'desktop' || document.hidden) return;
      if (!state.desktopOnline) refreshDesktopStatus(false);
    }, DESKTOP_POLL_MS);
  }

  function applyDesktopStatus(data) {
    const ok = !!(data && data.online);
    state.desktopOnline = ok;

    const monitors = (data && Array.isArray(data.monitors)) ? data.monitors : [];
    const sel = $('desktopMonitorSel');
    if (sel) {
      sel.textContent = '';
      monitors.forEach((m, idx) => {
        const opt = document.createElement('option');
        const id = (m && typeof m === 'object') ? (m.index != null ? m.index : (m.id != null ? m.id : idx)) : idx;
        const label = (m && typeof m === 'object') ? ((m.primary ? 'Primary' : ('Display ' + (idx + 1))) + (m.w && m.h ? (' · ' + m.w + '×' + m.h) : '')) : String(m);
        opt.value = String(id);
        opt.textContent = label;
        sel.appendChild(opt);
      });
      sel.hidden = monitors.length <= 1;
      if (monitors.length > 0) {
        const ids = monitors.map((m, idx) => String((m && typeof m === 'object') ? (m.index != null ? m.index : (m.id != null ? m.id : idx)) : idx));
        if (ids.includes(String(state.monitor))) sel.value = String(state.monitor);
        else { state.monitor = Number(ids[0]); sel.value = ids[0]; }
      }
    }

    const wakeBtn = $('desktopWakeBtn');
    if (wakeBtn) wakeBtn.hidden = state.desktopOnline;

    if (state.desktopOnline) {
      const activeMon = monitors.find((m, idx) => Number(m.index != null ? m.index : idx) === Number(state.monitor)) || monitors[0] || {};
      const w = activeMon.w || data.width || data.w || '';
      const h = activeMon.h || data.height || data.h || '';
      setStatusPill(w && h ? ('Online · ' + w + '×' + h) : 'Online', true);
      if (state.liveWanted) startDesktopStream();
      else showDesktopEmpty('Stream paused');
    } else {
      const errMsg = (data && typeof data.error === 'string' && data.error.trim()) ? data.error.trim() : 'Desktop is offline or asleep.';
      const isAuthErr = /auth/i.test(errMsg);
      setStatusPill(isAuthErr ? 'Auth Error' : 'Offline / Asleep', false);
      stopDesktopStream();
      showDesktopEmpty(errMsg);
    }
  }

  async function refreshDesktopStatus(initial) {
    try {
      const res = await fetch(api('api/watch/desktop/status'));
      if (!res.ok) throw new Error('status');
      const data = await res.json();
      applyDesktopStatus(data);
    } catch (_) {
      applyDesktopStatus({ online: false, error: 'Desktop is offline or asleep.' });
    }
  }

  function startDesktopStream() {
    if (state.streamRetryTimer) {
      clearTimeout(state.streamRetryTimer);
      state.streamRetryTimer = null;
    }
    if (!state.open || state.tab !== 'desktop' || document.hidden) return;
    if (!state.liveWanted) return;
    const img = $('desktopImg');
    if (!img) return;
    if (state.streamActive) {
      state.streamActive = false;
      img.src = BLANK_GIF;
    }
    hideDesktopEmpty();
    img.hidden = false;
    const url = api('api/watch/desktop/mjpeg') +
      '?monitor=' + encodeURIComponent(String(state.monitor)) +
      '&fps=' + encodeURIComponent(String(state.fps)) +
      '&t=' + Date.now();
    img.src = url;
    state.streamActive = true;
  }

  function prependEvent(ev) {
    if (!ev || typeof ev !== 'object') return;
    const key = (ev.id != null ? String(ev.id) : '') + ':' + (ev.ts != null ? String(ev.ts) : '');
    if (key !== ':' && state.events.some((e) => e && ((e.id != null ? String(e.id) : '') + ':' + (e.ts != null ? String(e.ts) : '')) === key)) return;
    state.events.unshift(ev);
    state.events.sort((a, b) => (Number(b && b.ts) || 0) - (Number(a && a.ts) || 0) || (Number(b && b.id) || 0) - (Number(a && a.id) || 0));
    if (state.events.length > MAX_EVENTS) state.events.length = MAX_EVENTS;
  }

  function formatEventTime(ev) {
    if (ev && typeof ev.time === 'string' && ev.time) return ev.time;
    const ts = ev && Number(ev.ts);
    if (ts && Number.isFinite(ts)) {
      try {
        const d = new Date(ts > 1e12 ? ts : ts * 1000);
        return d.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', second: '2-digit' });
      } catch (_) {}
    }
    return '';
  }

  function renderActivity() {
    const list = $('watchActivityList');
    const card = $('watchActivityCard');
    if (!list) return;
    list.textContent = '';
    if (card) card.classList.toggle('is-empty', state.events.length === 0);
    if (state.events.length === 0) {
      const empty = document.createElement('div');
      empty.className = 'activity-empty';
      empty.textContent = 'Idle — delegate a coding task to watch diffs and activity live.';
      list.appendChild(empty);
      return;
    }
    state.events.forEach((ev) => {
      const row = document.createElement('div');
      row.className = 'activity-row';

      const time = document.createElement('span');
      time.className = 'activity-time';
      time.textContent = formatEventTime(ev);

      const badge = document.createElement('span');
      badge.className = 'activity-badge';
      badge.textContent = ev.kind || ev.level || '';

      const title = document.createElement('span');
      title.className = 'activity-title';
      title.textContent = ev.title || ev.msg || '';

      row.appendChild(time);
      row.appendChild(badge);
      row.appendChild(title);

      if (ev.detail) {
        const detail = document.createElement('span');
        detail.className = 'activity-detail';
        detail.textContent = String(ev.detail);
        row.appendChild(detail);
      }
      list.appendChild(row);
    });
  }

  function onEvent(ev) {
    prependEvent(ev);
    if (!state.open) {
      const dot = $('watchBadgeDot');
      if (dot) dot.hidden = false;
    }
    renderActivity();
    if (ev && ev.kind === 'orch_done' && state.open && state.tab === 'diff') {
      refreshDiff();
    }
  }

  function showReplyToast(text) {
    const toast = $('watchReplyToast');
    const txt = $('watchReplyText');
    if (!toast || !txt) return;
    txt.textContent = text || '';
    toast.hidden = !text;
  }

  function onWsInit() {
    state.events = [];
    state.replyTurnId = null;
    state.replyText = '';
    if (state.open && state.tab === 'diff') refreshDiff();
    else renderActivity();
  }

  function onCaption(text) {
    if (!text) {
      const txt = $('watchReplyText');
      if (txt) {
        const cur = txt.textContent || '';
        if (cur.startsWith('"') || cur === 'Starting mic…' || cur === 'Loading screenshot…' || cur.startsWith('Screenshot ready')) {
          showReplyToast('');
        }
      }
      return;
    }
    if (!state.open) return;
    showReplyToast(text);
  }

  function onError(message) {
    if (!state.open) return;
    const msg = (typeof message === 'string' && message.trim()) ? message.trim() : 'Request failed.';
    showReplyToast(msg);
  }

  function onCancelled() {
    const toast = $('watchReplyToast');
    const txt = $('watchReplyText');
    if (toast && !toast.hidden && txt && (txt.textContent === 'Looking at your Desktop screen…' || txt.textContent.startsWith('"'))) {
      showReplyToast('');
    }
  }

  function onVoiceState(st, micActive, muted) {
    const btn = $('desktopMicBtn');
    const lbl = $('desktopMicLabel');
    if (!btn || !lbl) return;
    btn.dataset.state = muted ? 'muted' : (st || 'idle');
    btn.classList.toggle('active', !muted && (!!micActive || st === 'listening' || st === 'speaking' || st === 'thinking'));
    if (muted && micActive) {
      lbl.textContent = 'Muted';
      return;
    }
    const labels = { idle: 'Talk', listening: 'Listen', thinking: 'Think…', speaking: 'Stop' };
    lbl.textContent = labels[st] || 'Talk';
  }

  function onAssistantToken(tid, chunk) {
    if (!state.open) return;
    if (state.replyTurnId !== tid) {
      state.replyTurnId = tid;
      state.replyText = '';
    }
    state.replyText += chunk || '';
    const trimmed = state.replyText.trim();
    if (trimmed) showReplyToast(trimmed);
  }

  function onAssistantDone(tid) {
    if (!state.open) return;
    if (state.replyTurnId === tid && state.replyText.trim()) {
      showReplyToast(state.replyText.trim());
    }
  }

  async function captureFrameDataUrl() {
    const ctrl = typeof AbortController !== 'undefined' ? new AbortController() : null;
    const timer = ctrl ? setTimeout(() => ctrl.abort(), 2500) : null;
    try {
      const url = api('api/watch/desktop/frame') +
        '?monitor=' + encodeURIComponent(String(state.monitor)) +
        '&max_w=1024&q=68';
      const res = await fetch(url, ctrl ? { signal: ctrl.signal } : undefined);
      if (!res.ok) return null;
      const blob = await res.blob();
      return await new Promise((resolve) => {
        const reader = new FileReader();
        reader.onload = () => resolve(typeof reader.result === 'string' ? reader.result : null);
        reader.onerror = () => resolve(null);
        reader.readAsDataURL(blob);
      });
    } catch (_) {
      return null;
    } finally {
      if (timer) clearTimeout(timer);
    }
  }

  function isVoiceEyesOn() {
    return !!state.voiceEyes;
  }

  function getState() {
    return {
      open: state.open,
      tab: state.tab,
      voiceEyes: state.voiceEyes,
      desktopOnline: state.desktopOnline,
    };
  }

  function bindListeners() {
    const chatBtn = $('modeChatBtn');
    const watchBtn = $('modeWatchBtn');
    if (chatBtn) chatBtn.addEventListener('click', () => setMode('chat'));
    if (watchBtn) watchBtn.addEventListener('click', () => setMode('watch'));

    document.querySelectorAll('.watch-tab').forEach((el) => {
      el.addEventListener('click', () => setTab(el.getAttribute('data-tab')));
    });

    const repoSel = $('watchRepoSel');
    if (repoSel) {
      repoSel.addEventListener('change', () => {
        state.repo = repoSel.value;
        savePrefs();
        refreshDiff();
      });
    }

    const refreshBtn = $('watchRefreshDiffBtn');
    if (refreshBtn) refreshBtn.addEventListener('click', () => refreshDiff());

    const previewForm = $('watchPreviewForm');
    if (previewForm) {
      previewForm.addEventListener('submit', (e) => {
        e.preventDefault();
        loadPreview(true);
      });
    }

    const autoBtn = $('watchAutoReloadBtn');
    if (autoBtn) {
      autoBtn.addEventListener('click', () => {
        state.autoReload = !state.autoReload;
        autoBtn.classList.toggle('active', state.autoReload);
        savePrefs();
      });
    }

    const reloadBtn = $('watchReloadPreviewBtn');
    if (reloadBtn) reloadBtn.addEventListener('click', () => loadPreview(true));

    const fpsSel = $('desktopFpsSel');
    if (fpsSel) {
      fpsSel.addEventListener('change', () => {
        const v = Number(fpsSel.value);
        state.fps = [1, 3, 5].includes(v) ? v : 3;
        savePrefs();
        if (state.streamActive) startDesktopStream();
      });
    }

    const monSel = $('desktopMonitorSel');
    if (monSel) {
      monSel.addEventListener('change', () => {
        state.monitor = Number(monSel.value) || 0;
        savePrefs();
        if (state.streamActive) startDesktopStream();
      });
    }

    const liveBtn = $('desktopLiveBtn');
    if (liveBtn) {
      liveBtn.addEventListener('click', () => {
        state.liveWanted = !state.liveWanted;
        syncLiveBtn();
        if (state.liveWanted) {
          if (state.desktopOnline) startDesktopStream();
          else refreshDesktopStatus(false);
        } else {
          stopDesktopStream();
          showDesktopEmpty('Stream paused');
        }
      });
    }

    const micBtn = $('desktopMicBtn');
    if (micBtn) {
      micBtn.addEventListener('click', () => {
        if (typeof state.unlockAudio === 'function') state.unlockAudio();
        if (typeof state.toggleMic === 'function') state.toggleMic();
      });
    }

    const wakeBtn = $('desktopWakeBtn');
    if (wakeBtn) {
      wakeBtn.addEventListener('click', async () => {
        wakeBtn.disabled = true;
        const prev = wakeBtn.textContent;
        wakeBtn.textContent = 'Waking…';
        try {
          const res = await fetch(api('api/watch/desktop/wake-agent'), { method: 'POST' });
          const data = await res.json().catch(() => null);
          if (data && typeof data === 'object') {
            applyDesktopStatus(data);
            if (!data.online && data.error) showReplyToast(String(data.error));
          } else {
            await refreshDesktopStatus(false);
          }
        } catch (_) {
          const msg = 'Wake request failed — Desktop may be offline.';
          applyDesktopStatus({ online: false, error: msg });
          showReplyToast(msg);
        } finally {
          wakeBtn.disabled = false;
          wakeBtn.textContent = prev || 'Wake';
        }
      });
    }

    const voiceBtn = $('desktopVoiceEyesBtn');
    if (voiceBtn) {
      voiceBtn.addEventListener('click', () => {
        state.voiceEyes = !state.voiceEyes;
        voiceBtn.classList.toggle('active', state.voiceEyes);
        if (typeof state.onVoiceEyesChange === 'function') state.onVoiceEyesChange(state.voiceEyes);
      });
    }

    const askBtn = $('desktopAskBtn');
    if (askBtn) {
      askBtn.addEventListener('click', async () => {
        // Unlock iOS Safari audio synchronously inside user click gesture BEFORE awaiting network!
        if (typeof state.unlockAudio === 'function') state.unlockAudio();
        if (typeof state.isWsOpen === 'function' && !state.isWsOpen()) {
          showReplyToast('Live Talk is reconnecting — try again in a moment.');
          return;
        }
        askBtn.disabled = true;
        showReplyToast('Looking at your Desktop screen…');
        try {
          const dataUrl = await captureFrameDataUrl();
          if (!dataUrl) {
            const msg = 'Desktop is offline or unavailable.';
            showReplyToast(msg);
            if (typeof state.showNotice === 'function') state.showNotice(msg);
            return;
          }
          if (typeof state.isWsOpen === 'function' && !state.isWsOpen()) {
            showReplyToast('Live Talk is reconnecting — try again in a moment.');
            return;
          }
          if (typeof state.send === 'function') {
            state.send({
              type: 'text_turn',
              text: 'Look at my Desktop screen and tell me what is on it or what needs attention.',
              image_b64: dataUrl,
            });
          }
          if (typeof state.showNotice === 'function') state.showNotice('Sent Desktop screen to AI');
        } catch (_) {
          const msg = 'Failed to capture Desktop screen.';
          showReplyToast(msg);
          if (typeof state.showNotice === 'function') state.showNotice(msg);
        } finally {
          askBtn.disabled = false;
        }
      });
    }

    const replyOpen = $('watchReplyOpenBtn');
    if (replyOpen) {
      replyOpen.addEventListener('click', () => {
        setDesktopExpanded(false);
        setMode('chat');
      });
    }

    const replyClose = $('watchReplyCloseBtn');
    if (replyClose) {
      replyClose.addEventListener('click', () => showReplyToast(''));
    }

    const expandBtn = $('desktopExpandBtn');
    if (expandBtn) {
      expandBtn.addEventListener('click', () => {
        setDesktopExpanded(!state.desktopExpanded);
      });
    }

    const startBtn = $('desktopStartBtn');
    if (startBtn) {
      startBtn.addEventListener('click', () => {
        state.liveWanted = true;
        syncLiveBtn();
        if (state.desktopOnline) startDesktopStream();
        else refreshDesktopStatus(false);
      });
    }

    const img = $('desktopImg');
    if (img) {
      img.addEventListener('load', () => {
        if (state.streamActive && img.naturalWidth > 1 && img.src && img.src !== BLANK_GIF) {
          state.streamRetries = 0;
        }
      });
      img.addEventListener('error', () => {
        if (!state.streamActive) return;
        if (state.open && state.tab === 'desktop' && state.liveWanted && !document.hidden && state.streamRetries < 3) {
          state.streamRetries += 1;
          state.streamActive = false;
          img.src = BLANK_GIF;
          if (state.streamRetryTimer) clearTimeout(state.streamRetryTimer);
          state.streamRetryTimer = setTimeout(() => {
            state.streamRetryTimer = null;
            if (state.open && state.tab === 'desktop' && state.liveWanted && !document.hidden) {
              startDesktopStream();
            }
          }, 900);
          return;
        }
        state.streamRetries = 0;
        stopDesktopStream();
        state.desktopOnline = false;
        setStatusPill('Offline / Asleep', false);
        const wakeBtn = $('desktopWakeBtn');
        if (wakeBtn) wakeBtn.hidden = false;
        showDesktopEmpty('Stream disconnected. Tap Start Stream or Wake.');
      });
    }

    document.addEventListener('visibilitychange', () => {
      if (document.hidden) {
        stopDesktopStream();
      } else if (state.open && state.tab === 'desktop' && state.liveWanted && state.desktopOnline) {
        startDesktopStream();
      }
    });
  }

  function init(opts) {
    const o = opts || {};
    state.base = o.base || '/';
    state.send = typeof o.send === 'function' ? o.send : null;
    state.isWsOpen = typeof o.isWsOpen === 'function' ? o.isWsOpen : null;
    state.unlockAudio = typeof o.unlockAudio === 'function' ? o.unlockAudio : null;
    state.toggleMic = typeof o.toggleMic === 'function' ? o.toggleMic : null;
    state.onVoiceEyesChange = typeof o.onVoiceEyesChange === 'function' ? o.onVoiceEyesChange : null;
    state.showNotice = typeof o.showNotice === 'function' ? o.showNotice : null;

    loadPrefs();
    syncLiveBtn();

    if (!state.initialized) {
      bindListeners();
      state.initialized = true;
    }

    const autoBtn = $('watchAutoReloadBtn');
    if (autoBtn) autoBtn.classList.toggle('active', state.autoReload);

    const voiceBtn = $('desktopVoiceEyesBtn');
    if (voiceBtn) voiceBtn.classList.toggle('active', state.voiceEyes);

    const fpsSel = $('desktopFpsSel');
    if (fpsSel) fpsSel.value = String(state.fps);

    const previewInput = $('watchPreviewInput');
    if (previewInput && state.previewPath) previewInput.value = state.previewPath;

    if (typeof state.onVoiceEyesChange === 'function') {
      state.onVoiceEyesChange(state.voiceEyes);
    }

    setMode('chat');
  }

  window.LiveWatch = {
    init,
    setMode,
    setTab,
    onEvent,
    onWsInit,
    onVoiceState,
    onAssistantToken,
    onAssistantDone,
    onCaption,
    onError,
    onCancelled,
    isVoiceEyesOn,
    captureFrameDataUrl,
    getState,
  };
})();