(function () {
  'use strict';

  const BASE = location.pathname.endsWith('/') ? location.pathname : location.pathname.replace(/[^/]*$/, '');
  const WS_URL = (location.protocol === 'https:' ? 'wss:' : 'ws:') + '//' + location.host + BASE + 'ws/live';
  const IS_IOS = /iPhone|iPad|iPod/i.test(navigator.userAgent);
  const PREF_KEY = 'livetalk_v2';

  const $ = (id) => document.getElementById(id);

  const el = {
    app: $('app'), wsDot: $('wsDot'), stateLabel: $('stateLabel'), activeCharBadge: $('activeCharBadge'),
    sttBadge: $('sttBadge'), visionBadge: $('visionBadge'), latencyBadge: $('latencyBadge'),
    menuBtn: $('menuBtn'), reconnectBanner: $('reconnectBanner'), bannerText: $('bannerText'), reconnectBtn: $('reconnectBtn'),
    orb: $('orb'), orbLabel: $('orbLabel'), orbSub: $('orbSub'), prog: $('prog'), halo: $('halo'),
    level: $('level'), hearing: $('hearing'), visionPreviewWrap: $('visionPreviewWrap'), visionVideo: $('visionVideo'),
    visionPhoto: $('visionPhoto'), photoInput: $('photoInput'), photoBtn: $('photoBtn'),
    visionModeLabel: $('visionModeLabel'), flipCamBtn: $('flipCamBtn'), snapVisionBtn: $('snapVisionBtn'), stopVisionBtn: $('stopVisionBtn'),
    favRow: $('favRow'), muteBtn: $('muteBtn'), visionBtn: $('visionBtn'), bargeBtn: $('bargeBtn'), stopBtn: $('stopBtn'),
    tasksStrip: $('tasksStrip'), talk: $('talk'), empty: $('empty'), composerForm: $('composerForm'), quickInput: $('quickInput'),
    sheet: $('sheet'), closeSheet: $('closeSheet'), closeSheetTop: $('closeSheetTop'), castRow: $('castRow'),
    voiceSel: $('voiceSel'), speed: $('speed'), speedVal: $('speedVal'), pause: $('pause'), pauseVal: $('pauseVal'),
    bargeToggle: $('bargeToggle'), captionsToggle: $('captionsToggle'), autoVisionToggle: $('autoVisionToggle'),
    diagBox: $('diagBox'), resetBtn: $('resetBtn')
  };

  const S = {
    char: 'assistant', voice: '', speed: 1.0, pauseMs: 850,
    bargeIn: !IS_IOS, liveCaptions: true, autoVision: true,
    cast: [], engines: { active: 'cpu', stt: 'CPU STT' },
    tasks: [], history: [], actions: [],
    micActive: false, muted: false, visionActive: false, visionMode: null,
    stagedPhoto: null,
    currentTurnId: null, turnStreaming: false, lastSttMs: 0,
    pausedByHide: false, state: 'idle', wsOpen: false, reconnectAttempt: 0,
    reconnectTimer: null, pingTimer: null, lastEsc: 0, turnBubbles: {}, turnTools: {}
  };

  function loadPrefs() {
    try {
      const raw = localStorage.getItem(PREF_KEY);
      if (!raw) return;
      const p = JSON.parse(raw);
      if (typeof p.char === 'string') S.char = p.char;
      if (typeof p.voice === 'string') S.voice = p.voice;
      if (typeof p.speed === 'number') S.speed = p.speed;
      if (typeof p.pauseMs === 'number') S.pauseMs = p.pauseMs;
      if (typeof p.bargeIn === 'boolean') S.bargeIn = p.bargeIn;
      if (typeof p.liveCaptions === 'boolean') S.liveCaptions = p.liveCaptions;
      if (typeof p.autoVision === 'boolean') S.autoVision = p.autoVision;
    } catch (e) {}
  }

  function savePrefs() {
    try {
      localStorage.setItem(PREF_KEY, JSON.stringify({
        char: S.char, voice: S.voice, speed: S.speed, pauseMs: S.pauseMs,
        bargeIn: S.bargeIn, liveCaptions: S.liveCaptions, autoVision: S.autoVision
      }));
    } catch (e) {}
  }

  function mk(tag, cls, text) {
    const n = document.createElement(tag);
    if (cls) n.className = cls;
    if (text != null) n.textContent = text;
    return n;
  }

  function safeUrl(u) {
    return typeof u === 'string' && /^https?:\/\//i.test(u) ? u : null;
  }

  function nearBottom() {
    return el.talk.scrollHeight - el.talk.scrollTop - el.talk.clientHeight < 120;
  }

  function scrollTalk(force) {
    if (force || nearBottom()) {
      try { el.talk.scrollTo({ top: el.talk.scrollHeight, behavior: 'smooth' }); } catch (e) { el.talk.scrollTop = el.talk.scrollHeight; }
    }
  }

  function hideEmpty() {
    if (el.empty && el.empty.parentNode) el.empty.parentNode.removeChild(el.empty);
  }

  function appendBubble(role, text, opts) {
    opts = opts || {};
    hideEmpty();
    const wrap = mk('div', 'msg ' + role);
    if (opts.turnId != null) wrap.dataset.turnId = String(opts.turnId);
    if (opts.hasVision) wrap.appendChild(mk('span', 'vision-tag', 'Vision'));
    const span = mk('span', 'msg-text', text || '');
    wrap.appendChild(span);
    el.talk.appendChild(wrap);
    scrollTalk(opts.force);
    return { wrap, span };
  }

  function ensureBotBubble(turnId) {
    if (S.turnBubbles[turnId]) return S.turnBubbles[turnId];
    const b = appendBubble('bot', '', { turnId: turnId });
    const caret = mk('span', 'streaming-caret');
    b.wrap.appendChild(caret);
    b.caret = caret;
    S.turnBubbles[turnId] = b;
    return b;
  }

  function ensureToolContainer(turnId) {
    if (S.turnTools[turnId]) return S.turnTools[turnId];
    const c = mk('div', 'tool-container');
    c.dataset.turnId = String(turnId);
    el.talk.appendChild(c);
    S.turnTools[turnId] = c;
    return c;
  }

  function renderSources(detailsParent, sources) {
    const det = mk('details', 'sources');
    det.appendChild(mk('summary', null, sources.length + ' sources'));
    const list = mk('div', 'source-list');
    sources.forEach((s) => {
      const url = safeUrl(s && s.url);
      const title = (s && (s.title || s.url)) || 'source';
      if (url) {
        const a = mk('a', 'source-link', title);
        a.href = url;
        a.target = '_blank';
        a.rel = 'noopener noreferrer';
        list.appendChild(a);
      } else {
        list.appendChild(mk('span', 'source-link', title));
      }
    });
    det.appendChild(list);
    detailsParent.appendChild(det);
  }

  const TOOL_NAMES = {
    remember_fact: 'Save Memory & Note',
    delegate_orch: 'Delegate to Assistant',
    desktop_control: 'Desktop Control',
    web_search: 'Web Search',
    memory_recall: 'Memory Recall',
    system_status: 'System Status'
  };

  function renderActionCard(action) {
    if (!action || !action.id) return null;
    if (el.empty && el.empty.parentNode) el.empty.remove();
    let card = el.talk.querySelector('.action-card[data-action-id="' + action.id + '"]');
    const status = action.status || 'pending';
    const tname = action.tool_name || action.tool || '';
    const label = TOOL_NAMES[tname] || tname || 'Action';
    if (!card) {
      card = mk('div', 'action-card ' + status);
      card.dataset.actionId = action.id;
      const head = mk('div', 'action-head');
      head.appendChild(mk('span', 'action-tool', label));
      head.appendChild(mk('span', 'action-status', status === 'pending' ? 'Needs confirmation' : status));
      card.appendChild(head);
      card.appendChild(mk('div', 'action-summary', action.summary || ''));
      const btns = mk('div', 'action-btns');
      const ok = mk('button', 'action-btn confirm action-ok', 'Confirm');
      const no = mk('button', 'action-btn reject action-no', 'Cancel');
      ok.type = 'button'; no.type = 'button';
      ok.addEventListener('click', () => sendConfirm(action.id, true, card));
      no.addEventListener('click', () => sendConfirm(action.id, false, card));
      btns.appendChild(ok); btns.appendChild(no);
      card.appendChild(btns);
      card.appendChild(mk('div', 'action-result', action.result_text || ''));
      el.talk.appendChild(card);
      scrollTalk(true);
    }
    card.className = 'action-card ' + status;
    const stEl = card.querySelector('.action-status');
    if (stEl) stEl.textContent = status === 'pending' ? 'Needs confirmation' : (status === 'executing' ? 'Working…' : status);
    const resEl = card.querySelector('.action-result');
    if (resEl) resEl.textContent = action.result_text || '';
    card.querySelectorAll('button').forEach((b) => { b.disabled = status !== 'pending'; });
    return card;
  }

  function sendConfirm(id, approve, cardEl) {
    player.unlock();
    if (cardEl) {
      cardEl.querySelectorAll('button').forEach((b) => { b.disabled = true; });
      const stEl = cardEl.querySelector('.action-status');
      if (stEl) stEl.textContent = approve ? 'Working…' : 'Cancelling…';
    }
    send({ type: 'confirm_action', id: id, approve: approve, speak: true });
  }

  function updateActionCard(action) {
    renderActionCard(action);
    scrollTalk();
  }

  function renderTasks() {
    el.tasksStrip.textContent = '';
    if (!S.tasks.length) { el.tasksStrip.hidden = true; return; }
    el.tasksStrip.hidden = false;
    S.tasks.forEach((t) => {
      const chip = mk('div', 'task-chip ' + (t.status || 'running'));
      chip.appendChild(mk('span', 'task-name', t.title || t.name || t.id || 'task'));
      if (t.status === 'running') chip.appendChild(mk('span', 'task-pulse', '…'));
      else if (t.summary) chip.appendChild(mk('span', 'task-summary', t.summary));
      const outText = t.output_text || t.output;
      if (outText) {
        const det = mk('details', 'task-details');
        det.appendChild(mk('summary', null, 'output'));
        det.appendChild(mk('pre', 'task-output', outText));
        chip.appendChild(det);
      }
      el.tasksStrip.appendChild(chip);
    });
  }

  function upsertTask(t) {
    const idx = S.tasks.findIndex((x) => x.id === t.id);
    if (idx >= 0) S.tasks[idx] = Object.assign({}, S.tasks[idx], t);
    else S.tasks.push(t);
    renderTasks();
  }

  function renderCast() {
    el.favRow.textContent = '';
    el.castRow.textContent = '';
    const favs = S.cast.filter((c) => c.favorite);
    const favList = favs.length ? favs : S.cast.slice(0, 3);
    favList.forEach((c) => {
      const name = c.name || c.id;
      const fav = mk('button', 'fav-chip' + (c.id === S.char ? ' active' : ''), name);
      fav.type = 'button';
      fav.addEventListener('click', () => switchChar(c.id));
      el.favRow.appendChild(fav);
    });
    S.cast.forEach((c) => {
      const name = c.name || c.id;
      const card = mk('button', 'cast-btn' + (c.id === S.char ? ' active' : ''));
      card.type = 'button';
      card.appendChild(mk('span', 'cast-name', name));
      if (c.tag) card.appendChild(mk('span', 'cast-tag', c.tag));
      card.addEventListener('click', () => switchChar(c.id));
      el.castRow.appendChild(card);
    });
    el.activeCharBadge.textContent = (S.cast.find((c) => c.id === S.char) || {}).name || S.char;
  }

  function switchChar(id) {
    if (!id || id === S.char) return;
    player.stopAll(S.currentTurnId);
    S.char = id;
    savePrefs();
    send({ type: 'set_char', char: id });
    renderCast();
  }

  function renderHistory() {
    el.talk.textContent = '';
    S.turnBubbles = {}; S.turnTools = {};
    if (!S.history || !S.history.length) {
      if (el.empty) el.talk.appendChild(el.empty);
      return;
    }
    S.history.forEach((m) => {
      const txt = m.content != null ? m.content : (m.text || '');
      if (!txt) return;
      if (m.role === 'user') appendBubble('user', txt, { hasVision: !!m.has_vision });
      else appendBubble('bot', txt);
    });
    scrollTalk(true);
  }

  function sttLabelFor(e) {
    if (e === 'rumble-gpu') return 'Rumble GPU';
    if (e === 'remote-stt' || e === 'remote') return 'Remote STT';
    return 'CPU STT';
  }

  function updateSttBadge(engine) {
    const e = engine || S.engines.active || 'local-cpu';
    if (e === 'text') return;
    el.sttBadge.textContent = sttLabelFor(e);
  }

  function updateDiag() {
    const eng = S.engines || {};
    const stt = sttLabelFor(eng.active || 'local-cpu') + (eng.active === 'rumble-gpu' && eng.node ? ' (' + eng.node + ')' : '');
    el.diagBox.textContent = 'Brain: ' + (S.brain || eng.brain || 'deepseek-v4.1-flash') + ' · STT: ' + stt;
  }

  const VOICE_PREFIX = {
    af: 'US Female', am: 'US Male', bf: 'UK Female', bm: 'UK Male',
    ef: 'ES Female', em: 'ES Male', ff: 'FR Female', hf: 'HI Female', hm: 'HI Male',
    if: 'IT Female', im: 'IT Male', jf: 'JA Female', jm: 'JA Male',
    pf: 'PT Female', pm: 'PT Male', zf: 'ZH Female', zm: 'ZH Male'
  };

  function formatVoiceName(id) {
    const parts = String(id || '').split('_');
    if (parts.length < 2) return id;
    const group = VOICE_PREFIX[parts[0].toLowerCase()];
    const rawName = parts.slice(1).join(' ');
    const nice = rawName.charAt(0).toUpperCase() + rawName.slice(1);
    return group ? (nice + ' (' + group + ')') : id;
  }

  function loadVoices() {
    fetch(BASE + 'api/voices').then((r) => r.json()).then((data) => {
      const list = Array.isArray(data) ? data : (data.voices || []);
      el.voiceSel.textContent = '';
      list.forEach((v) => {
        const id = typeof v === 'string' ? v : v.id;
        const name = (typeof v === 'object' && v.name) ? v.name : formatVoiceName(id);
        const opt = mk('option', null, name);
        opt.value = id;
        el.voiceSel.appendChild(opt);
      });
      if (S.voice) el.voiceSel.value = S.voice;
    }).catch(() => {});
  }

  function syncAppState(st) {
    S.state = st;
    el.app.dataset.state = st;
    const labels = { idle: 'Standby', listening: 'Listening', thinking: 'Thinking', speaking: 'Speaking' };
    el.stateLabel.textContent = labels[st] || 'Standby';
    el.orbLabel.textContent = st === 'idle' ? 'START' : (st === 'listening' ? 'LISTEN' : (st === 'thinking' ? 'THINK' : 'SPEAK'));
    el.orbSub.textContent = st === 'idle' ? 'tap to talk' : (st === 'listening' ? 'tap to stop' : 'tap to interrupt');
    mic.setConfig({
      pauseMs: S.pauseMs, muted: S.muted, bargeIn: S.bargeIn,
      liveCaptions: S.liveCaptions && S.engines.active === 'rumble-gpu',
      aiActive: st === 'thinking' || st === 'speaking'
    });
    if (window.LiveWatch && typeof window.LiveWatch.onVoiceState === 'function') {
      window.LiveWatch.onVoiceState(st, S.micActive, S.muted);
    }
  }

  function setWsDot(state) {
    el.wsDot.dataset.ws = state;
    S.wsOpen = state === 'open';
  }

  function showBanner(text, btnText) {
    el.bannerText.textContent = text;
    if (el.reconnectBtn && btnText) el.reconnectBtn.textContent = btnText;
    el.reconnectBanner.hidden = false;
  }

  function hideBanner() {
    el.reconnectBanner.hidden = true;
  }

  let ws = null;

  function send(obj) {
    if (ws && ws.readyState === WebSocket.OPEN) {
      try { ws.send(JSON.stringify(obj)); } catch (e) {}
    }
  }

  function scheduleReconnect() {
    if (S.reconnectTimer) return;
    const delay = Math.min(8000, 1000 * Math.pow(2, S.reconnectAttempt));
    S.reconnectAttempt++;
    S.reconnectTimer = setTimeout(() => { S.reconnectTimer = null; connect(); }, delay);
  }

  function connect() {
    if (ws && (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING)) return;
    setWsDot('connecting');
    try { ws = new WebSocket(WS_URL); } catch (e) { setWsDot('reconnecting'); scheduleReconnect(); return; }
    ws.onopen = () => {
      S.reconnectAttempt = 0;
      setWsDot('open');
      if (!S.pausedByHide) hideBanner();
      send({ type: 'hello', char: S.char, voice: S.voice, speed: S.speed });
      if (S.pingTimer) clearInterval(S.pingTimer);
      S.pingTimer = setInterval(() => send({ type: 'ping' }), 25000);
    };
    ws.onclose = () => {
      setWsDot('reconnecting');
      if (S.pingTimer) { clearInterval(S.pingTimer); S.pingTimer = null; }
      S.turnStreaming = false;
      player.stopAll(S.currentTurnId);
      if (window.LiveWatch && typeof window.LiveWatch.onCancelled === 'function') window.LiveWatch.onCancelled();
      syncAppState(S.micActive ? 'listening' : 'idle');
      if (!S.pausedByHide) showBanner('Connection paused.', 'Reconnect');
      scheduleReconnect();
    };
    ws.onerror = () => { try { ws.close(); } catch (e) {} };
    ws.onmessage = (ev) => {
      let msg;
      try { msg = JSON.parse(ev.data); } catch (e) { return; }
      handleMessage(msg);
    };
  }

  function handleMessage(msg) {
    switch (msg.type) {
      case 'init': {
        player.resetSession();
        S.currentTurnId = 0;
        S.turnStreaming = false;
        S.cast = msg.cast || [];
        if (msg.char) S.char = msg.char;
        if (typeof msg.voice === 'string') S.voice = msg.voice;
        if (msg.brain) S.brain = msg.brain;
        S.engines = msg.engines || S.engines;
        S.history = msg.history || [];
        S.actions = msg.actions || [];
        S.tasks = msg.tasks || [];
        renderCast();
        updateSttBadge();
        updateDiag();
        renderHistory();
        renderTasks();
        S.actions.filter((a) => a.status === 'pending' && (!a.char_id || a.char_id === S.char)).forEach((a) => renderActionCard(a));
        loadVoices();
        if (window.LiveWatch && typeof window.LiveWatch.onWsInit === 'function') {
          window.LiveWatch.onWsInit();
        }
        syncAppState(S.micActive ? 'listening' : 'idle');
        break;
      }
      case 'stt_empty': {
        const em = "Didn't catch that — try again";
        el.hearing.textContent = em;
        el.hearing.classList.remove('is-partial');
        if (window.LiveWatch && typeof window.LiveWatch.onError === 'function') window.LiveWatch.onError(em);
        if (msg.engine && msg.engine !== 'text') { S.engines.active = msg.engine; updateSttBadge(msg.engine); updateDiag(); }
        syncAppState(S.micActive ? 'listening' : 'idle');
        break;
      }
      case 'partial_transcript': {
        const cap = '"' + (msg.text || '') + '…"';
        el.hearing.textContent = cap;
        el.hearing.classList.add('is-partial');
        if (window.LiveWatch && typeof window.LiveWatch.onCaption === 'function') window.LiveWatch.onCaption(cap);
        scrollTalk();
        break;
      }
      case 'user_transcript': {
        el.hearing.textContent = '';
        el.hearing.classList.remove('is-partial');
        if (window.LiveWatch && typeof window.LiveWatch.onCaption === 'function') window.LiveWatch.onCaption('');
        appendBubble('user', msg.text || '', { hasVision: !!msg.has_vision });
        if (typeof msg.stt_ms === 'number') S.lastSttMs = msg.stt_ms;
        if (msg.engine && msg.engine !== 'text') { S.engines.active = msg.engine; updateSttBadge(msg.engine); updateDiag(); }
        S.currentTurnId = msg.turn_id != null ? msg.turn_id : S.currentTurnId;
        syncAppState('thinking');
        break;
      }
      case 'token': {
        const tid = msg.turn_id != null ? msg.turn_id : S.currentTurnId;
        if (tid == null || (S.currentTurnId != null && tid < S.currentTurnId)) break;
        S.currentTurnId = tid;
        const b = ensureBotBubble(tid);
        b.span.textContent += msg.text || '';
        S.turnStreaming = true;
        if (window.LiveWatch && typeof window.LiveWatch.onAssistantToken === 'function') {
          window.LiveWatch.onAssistantToken(tid, msg.text || '');
        }
        scrollTalk();
        break;
      }
      case 'tool_start': {
        const tid = msg.turn_id != null ? msg.turn_id : S.currentTurnId;
        const cont = ensureToolContainer(tid);
        const pill = mk('div', 'tool-pill running', (msg.label || msg.tool || 'tool') + '…');
        pill.dataset.tool = msg.tool || msg.label || '';
        cont.appendChild(pill);
        el.hearing.textContent = (msg.label || msg.tool || 'Working') + '…';
        scrollTalk();
        break;
      }
      case 'tool_done': {
        const tid = msg.turn_id != null ? msg.turn_id : S.currentTurnId;
        const cont = ensureToolContainer(tid);
        let pill = null;
        const pills = cont.querySelectorAll('.tool-pill.running');
        for (let i = 0; i < pills.length; i++) {
          if (!msg.tool || pills[i].dataset.tool === msg.tool) { pill = pills[i]; break; }
        }
        if (!pill) { pill = mk('div', 'tool-pill', ''); cont.appendChild(pill); }
        pill.className = 'tool-pill ' + (msg.ok === false || msg.error ? 'err' : 'done');
        pill.textContent = (msg.label || msg.tool || 'tool') + (msg.summary ? ' · ' + msg.summary : '');
        if (msg.sources && msg.sources.length) renderSources(pill, msg.sources);
        el.hearing.textContent = '';
        scrollTalk();
        break;
      }
      case 'action_pending': {
        if (msg.action) {
          renderActionCard(msg.action);
          if (window.LiveWatch && typeof window.LiveWatch.onError === 'function') {
            window.LiveWatch.onError('Confirm action: ' + (msg.action.summary || 'Tap Chat or say "yes"'));
          }
        }
        break;
      }
      case 'action_updated': {
        if (msg.action && (!msg.action.char_id || msg.action.char_id === S.char)) updateActionCard(msg.action);
        break;
      }
      case 'action_result': {
        if (msg.ok === false && msg.error) el.hearing.textContent = msg.error;
        break;
      }
      case 'task_update': {
        if (msg.task) upsertTask(msg.task);
        break;
      }
      case 'watch_event': {
        if (msg.event && window.LiveWatch) window.LiveWatch.onEvent(msg.event);
        break;
      }
      case 'audio_chunk': {
        player.enqueue(msg.turn_id, msg.seq, msg.wav_b64);
        break;
      }
      case 'turn_done': {
        const tid = msg.turn_id != null ? msg.turn_id : S.currentTurnId;
        if (tid != null && S.currentTurnId != null && tid < S.currentTurnId) break;
        const b = S.turnBubbles[tid];
        if (b && b.caret && b.caret.parentNode) b.caret.parentNode.removeChild(b.caret);
        if (typeof msg.ttft_ms === 'number') {
          const stt = S.lastSttMs ? 'STT ' + Math.round(S.lastSttMs) + 'ms · ' : '';
          el.latencyBadge.textContent = stt + 'LLM ' + Math.round(msg.ttft_ms) + 'ms';
          el.latencyBadge.hidden = false;
        }
        S.turnStreaming = false;
        if (window.LiveWatch && typeof window.LiveWatch.onAssistantDone === 'function') {
          window.LiveWatch.onAssistantDone(tid);
        }
        syncAppState(player.isBusy() ? 'speaking' : (S.micActive ? 'listening' : 'idle'));
        break;
      }
      case 'cancelled': {
        const tid = msg.turn_id != null ? msg.turn_id : S.currentTurnId;
        if (tid != null && S.currentTurnId != null && tid < S.currentTurnId) break;
        player.stopAll(tid);
        const b = S.turnBubbles[tid];
        if (b) {
          if (b.caret && b.caret.parentNode) b.caret.parentNode.removeChild(b.caret);
          if (!b.span.textContent.endsWith('[stopped]')) b.span.textContent += ' [stopped]';
        }
        S.turnStreaming = false;
        if (window.LiveWatch && typeof window.LiveWatch.onCancelled === 'function') window.LiveWatch.onCancelled();
        syncAppState(S.micActive ? 'listening' : 'idle');
        break;
      }
      case 'char_changed': {
        if (msg.char) S.char = msg.char;
        if (typeof msg.voice === 'string') { S.voice = msg.voice; if (el.voiceSel) el.voiceSel.value = S.voice; }
        S.history = msg.history || [];
        S.actions = msg.actions || [];
        savePrefs();
        renderCast();
        renderHistory();
        S.actions.filter((a) => a.status === 'pending' && (!a.char_id || a.char_id === S.char)).forEach((a) => renderActionCard(a));
        break;
      }
      case 'reset_done': {
        player.stopAll(S.currentTurnId);
        S.history = []; S.actions = []; S.turnBubbles = {}; S.turnTools = {};
        el.talk.textContent = '';
        if (el.empty) el.talk.appendChild(el.empty);
        syncAppState(S.micActive ? 'listening' : 'idle');
        break;
      }
      case 'error': {
        const emsg = msg.message || 'Error';
        el.hearing.textContent = emsg;
        if (window.LiveWatch && typeof window.LiveWatch.onError === 'function') window.LiveWatch.onError(emsg);
        syncAppState(S.micActive ? 'listening' : 'idle');
        break;
      }
      default: break;
    }
  }

  const player = window.LiveMedia.createPlayer({
    onPlayStart: () => syncAppState('speaking'),
    onPlayEnd: () => syncAppState(S.turnStreaming ? 'thinking' : (S.micActive ? 'listening' : 'idle')),
    onError: () => {}
  });

  const mic = window.LiveMedia.createMic({
    onLevel: (rms, isVoice, progress) => {
      const bars = el.level.querySelectorAll('i');
      const n = bars.length;
      const lit = Math.min(n, Math.round(rms * 40));
      for (let i = 0; i < n; i++) bars[i].classList.toggle('on', i < lit);
      const circ = 2 * Math.PI * 104;
      el.prog.style.strokeDasharray = String(circ);
      el.prog.style.strokeDashoffset = String(circ * (1 - Math.max(0, Math.min(1, progress))));
      el.muteBtn.classList.toggle('hearing', !!isVoice && S.micActive && !S.muted);
    },
    onPartial: (b64) => send({ type: 'partial_audio', pcm_b64: b64 }),
    onTurn: async (b64) => {
      if (!S.wsOpen) {
        const em = 'Live Talk is reconnecting — try again in a moment.';
        el.hearing.textContent = em;
        if (window.LiveWatch && typeof window.LiveWatch.onError === 'function') window.LiveWatch.onError(em);
        return;
      }
      const hadStaged = !!S.stagedPhoto;
      const img = await captureActiveVision(false);
      if (!S.wsOpen) {
        const em = 'Live Talk is reconnecting — try again in a moment.';
        el.hearing.textContent = em;
        if (window.LiveWatch && typeof window.LiveWatch.onError === 'function') window.LiveWatch.onError(em);
        return;
      }
      if (hadStaged && img) clearStagedPhoto();
      send({ type: 'audio_turn', pcm_b64: b64, image_b64: img || undefined });
    },
    onBargeIn: () => { interruptAll(); },
    onDead: () => {
      S.micActive = false;
      S.muted = false;
      el.muteBtn.classList.remove('hearing');
      syncMuteBtn();
      syncAppState('idle');
    },
    onError: (m) => {
      el.hearing.textContent = m;
      if (window.LiveWatch && typeof window.LiveWatch.onError === 'function') window.LiveWatch.onError(m);
    }
  });

  function setStagedPhoto(dataUrl) {
    if (S.visionActive) vision.stop();
    S.stagedPhoto = dataUrl;
    el.visionPreviewWrap.hidden = false;
    el.visionVideo.hidden = true;
    el.visionPhoto.src = dataUrl;
    el.visionPhoto.hidden = false;
    el.flipCamBtn.hidden = true;
    el.visionModeLabel.textContent = 'Screenshot Ready';
    el.photoBtn.classList.add('active');
    syncVisionBadge();
  }

  function clearStagedPhoto() {
    S.photoSeq = (S.photoSeq || 0) + 1;
    S.stagedPhoto = null;
    if (el.visionPhoto) {
      el.visionPhoto.removeAttribute('src');
      el.visionPhoto.hidden = true;
    }
    if (el.photoBtn) el.photoBtn.classList.remove('active');
    if (!S.visionActive) el.visionPreviewWrap.hidden = true;
    if (el.visionVideo) el.visionVideo.hidden = false;
    if (el.hearing.textContent && (el.hearing.textContent.startsWith('Screenshot ready') || el.hearing.textContent === 'Loading screenshot…')) {
      el.hearing.textContent = '';
    }
    if (window.LiveWatch && typeof window.LiveWatch.onCaption === 'function') window.LiveWatch.onCaption('');
    syncVisionBadge();
  }

  function syncVisionBadge() {
    const tt = !!(window.LiveWatch && window.LiveWatch.isVoiceEyesOn());
    if (S.stagedPhoto) {
      el.visionBadge.textContent = 'Shot';
      el.visionBadge.hidden = false;
    } else if (S.visionActive) {
      el.visionBadge.textContent = S.visionMode === 'screen' ? 'Screen' : 'Vision';
      el.visionBadge.hidden = false;
    } else if (tt) {
      el.visionBadge.textContent = 'Desktop Eyes';
      el.visionBadge.hidden = false;
    } else {
      el.visionBadge.hidden = true;
    }
  }

  async function captureActiveVision(consumePhoto) {
    const consume = consumePhoto !== false;
    try {
      if (S.stagedPhoto) {
        const p = S.stagedPhoto;
        if (consume) clearStagedPhoto();
        return p;
      }
      if (S.visionActive && S.autoVision) return vision.captureJpeg();
      if (window.LiveWatch && window.LiveWatch.isVoiceEyesOn()) {
        return await window.LiveWatch.captureFrameDataUrl();
      }
      return null;
    } catch (e) {
      return null;
    }
  }

  const vision = window.LiveMedia.createVision(el.visionVideo, {
    onChange: (info) => {
      S.visionActive = !!info.active;
      S.visionMode = info.mode;
      if (info.active) {
        clearStagedPhoto();
        el.visionVideo.hidden = false;
        el.visionPhoto.hidden = true;
        el.visionPreviewWrap.hidden = false;
        el.visionModeLabel.textContent = info.mode === 'screen' ? 'Screen Active' : 'Vision Active';
      } else if (S.stagedPhoto) {
        el.visionModeLabel.textContent = 'Screenshot Ready';
      } else {
        el.visionPreviewWrap.hidden = true;
        el.visionModeLabel.textContent = 'Vision Active';
      }
      syncVisionBadge();
      el.flipCamBtn.hidden = !info.canFlip;
      el.visionBtn.classList.toggle('active', !!info.active);
    },
    onError: (m) => { el.hearing.textContent = m; }
  });

  function interruptAll() {
    player.stopAll(S.currentTurnId);
    send({ type: 'cancel' });
    Object.keys(S.turnBubbles).forEach((k) => {
      const b = S.turnBubbles[k];
      if (b && b.caret && b.caret.parentNode) b.caret.parentNode.removeChild(b.caret);
    });
    el.hearing.textContent = '';
    el.hearing.classList.remove('is-partial');
    S.turnStreaming = false;
    syncAppState(S.micActive ? 'listening' : 'idle');
  }

  function syncMuteBtn() {
    if (!S.micActive) {
      el.muteBtn.textContent = 'Mic';
      el.muteBtn.setAttribute('aria-label', 'Start microphone');
      el.muteBtn.classList.remove('muted', 'active', 'hearing');
      return;
    }
    el.muteBtn.textContent = S.muted ? 'Muted' : 'Live';
    el.muteBtn.setAttribute('aria-label', S.muted ? 'Unmute microphone' : 'Mute microphone');
    el.muteBtn.classList.toggle('muted', S.muted);
    el.muteBtn.classList.toggle('active', !S.muted);
  }

  function startMic() {
    player.unlock();
    S.muted = false;
    S.micStartSeq = (S.micStartSeq || 0) + 1;
    const seq = S.micStartSeq;
    syncMuteBtn();
    el.hearing.textContent = 'Starting mic…';
    if (window.LiveWatch && typeof window.LiveWatch.onCaption === 'function') window.LiveWatch.onCaption('Starting mic…');
    mic.start({ pauseMs: S.pauseMs, muted: false, bargeIn: S.bargeIn, liveCaptions: S.liveCaptions && S.engines.active === 'rumble-gpu', aiActive: false })
      .then(() => {
        if (seq !== S.micStartSeq) return;
        S.micActive = true;
        S.pausedByHide = false;
        hideBanner();
        if (el.hearing.textContent === 'Starting mic…') el.hearing.textContent = '';
        if (window.LiveWatch && typeof window.LiveWatch.onCaption === 'function') window.LiveWatch.onCaption('');
        syncMuteBtn();
        syncAppState('listening');
      })
      .catch((err) => {
        if (seq !== S.micStartSeq) return;
        if (el.hearing.textContent === 'Starting mic…') el.hearing.textContent = '';
        if (window.LiveWatch && typeof window.LiveWatch.onCaption === 'function') window.LiveWatch.onCaption('');
        if (err && err.message === 'cancelled' && typeof mic.isRunning === 'function' && mic.isRunning()) return;
        S.micActive = false;
        syncMuteBtn();
        syncAppState('idle');
      });
  }

  function stopMic() {
    S.micStartSeq = (S.micStartSeq || 0) + 1;
    mic.stop();
    S.micActive = false;
    S.muted = false;
    el.muteBtn.classList.remove('hearing');
    if (el.hearing.textContent === 'Starting mic…') el.hearing.textContent = '';
    if (window.LiveWatch && typeof window.LiveWatch.onCaption === 'function') window.LiveWatch.onCaption('');
    syncMuteBtn();
    syncAppState('idle');
  }

  el.orb.addEventListener('click', () => {
    player.unlock();
    if (S.state === 'thinking' || S.state === 'speaking') { interruptAll(); return; }
    if (!S.micActive) startMic(); else stopMic();
  });

  el.muteBtn.addEventListener('click', () => {
    player.unlock();
    if (!S.micActive) {
      startMic();
      return;
    }
    if (!S.muted && typeof mic.finishTurn === 'function') {
      mic.finishTurn();
    }
    S.muted = !S.muted;
    syncMuteBtn();
    mic.setConfig({ muted: S.muted });
    if (window.LiveWatch && typeof window.LiveWatch.onVoiceState === 'function') {
      window.LiveWatch.onVoiceState(S.state, S.micActive, S.muted);
    }
  });

  el.visionBtn.textContent = window.LiveMedia.canScreen ? 'Screen' : 'Camera';
  el.visionBtn.addEventListener('click', () => {
    if (S.visionActive) { vision.stop(); return; }
    vision.start(window.LiveMedia.canScreen ? 'screen' : 'camera').catch(() => {});
  });
  el.flipCamBtn.addEventListener('click', () => { vision.flip().catch(() => {}); });
  el.snapVisionBtn.addEventListener('click', () => {
    player.unlock();
    if (!S.wsOpen) {
      const em = 'Live Talk is reconnecting — try again in a moment.';
      el.hearing.textContent = em;
      if (window.LiveWatch && typeof window.LiveWatch.onError === 'function') window.LiveWatch.onError(em);
      return;
    }
    if (S.stagedPhoto) {
      const img = S.stagedPhoto;
      clearStagedPhoto();
      send({ type: 'text_turn', text: 'What is on this screen? Give me a quick readout.', image_b64: img || undefined });
      return;
    }
    const img = vision.captureJpeg();
    send({ type: 'text_turn', text: 'What are you looking at right now? Give me a quick readout.', image_b64: img || undefined });
  });
  el.stopVisionBtn.addEventListener('click', () => {
    clearStagedPhoto();
    vision.stop();
  });

  function stagePhotoFile(file) {
    if (!file) return;
    S.photoSeq = (S.photoSeq || 0) + 1;
    const seq = S.photoSeq;
    el.hearing.textContent = 'Loading screenshot…';
    if (window.LiveWatch && typeof window.LiveWatch.onCaption === 'function') window.LiveWatch.onCaption('Loading screenshot…');
    window.LiveMedia.fileToJpegDataUrl(file, 1280, 0.80, 750000).then((dataUrl) => {
      if (seq !== S.photoSeq) return;
      setStagedPhoto(dataUrl);
      el.hearing.textContent = 'Screenshot ready — speak, type, or tap Ask Now';
      if (window.LiveWatch && typeof window.LiveWatch.onCaption === 'function') window.LiveWatch.onCaption('Screenshot ready — speak, type, or tap Ask Now');
    }).catch((err) => {
      if (seq !== S.photoSeq) return;
      const em = (err && err.message) || 'Could not read image';
      el.hearing.textContent = em;
      if (window.LiveWatch && typeof window.LiveWatch.onError === 'function') window.LiveWatch.onError(em);
    });
  }

  el.photoBtn.addEventListener('click', () => {
    el.photoInput.value = '';
    el.photoInput.click();
  });

  el.photoInput.addEventListener('change', () => {
    const file = el.photoInput.files && el.photoInput.files[0];
    stagePhotoFile(file);
  });

  document.addEventListener('paste', (ev) => {
    try {
      const items = (ev.clipboardData && ev.clipboardData.items) || [];
      for (let i = 0; i < items.length; i++) {
        const item = items[i];
        if (item && item.type && item.type.startsWith('image/')) {
          const file = item.getAsFile();
          if (!file) continue;
          ev.preventDefault();
          stagePhotoFile(file);
          break;
        }
      }
    } catch (e) {}
  });

  el.bargeBtn.addEventListener('click', () => {
    S.bargeIn = !S.bargeIn;
    el.bargeBtn.classList.toggle('active', S.bargeIn);
    el.bargeToggle.checked = S.bargeIn;
    savePrefs();
    mic.setConfig({ bargeIn: S.bargeIn });
  });

  el.stopBtn.addEventListener('click', () => {
    if (S.state === 'thinking' || S.state === 'speaking') {
      interruptAll();
      return;
    }
    interruptAll();
    if (S.micActive) stopMic();
  });

  el.quickInput.addEventListener('focus', () => el.app.classList.add('typing-focus'));
  el.quickInput.addEventListener('blur', () => el.app.classList.remove('typing-focus'));

  el.composerForm.addEventListener('submit', async (ev) => {
    ev.preventDefault();
    player.unlock();
    const text = (el.quickInput.value || '').trim();
    if (!text) return;
    if (!S.wsOpen) {
      const em = 'Live Talk is reconnecting — try again in a moment.';
      el.hearing.textContent = em;
      if (window.LiveWatch && typeof window.LiveWatch.onError === 'function') window.LiveWatch.onError(em);
      return;
    }
    el.quickInput.value = '';
    const hadStaged = !!S.stagedPhoto;
    const img = await captureActiveVision(false);
    if (!S.wsOpen) {
      el.quickInput.value = text;
      const em = 'Live Talk is reconnecting — try again in a moment.';
      el.hearing.textContent = em;
      if (window.LiveWatch && typeof window.LiveWatch.onError === 'function') window.LiveWatch.onError(em);
      return;
    }
    if (hadStaged && img) clearStagedPhoto();
    send({ type: 'text_turn', text: text, image_b64: img || undefined });
  });

  document.addEventListener('keydown', (ev) => {
    const tag = (ev.target && ev.target.tagName) || '';
    const typing = tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || (ev.target && ev.target.isContentEditable);
    if (ev.key === 'Escape') {
      const now = Date.now();
      if (now - S.lastEsc < 1000) { interruptAll(); stopMic(); S.lastEsc = 0; }
      else S.lastEsc = now;
      return;
    }
    if (ev.code === 'Space' && !typing) {
      if (S.state === 'thinking' || S.state === 'speaking') { ev.preventDefault(); interruptAll(); }
    }
  });

  document.addEventListener('visibilitychange', () => {
    if (document.hidden) {
      if (S.micActive || S.visionActive) {
        if (S.micActive) { mic.stop(); S.micActive = false; syncMuteBtn(); syncAppState('idle'); }
        if (S.visionActive) vision.stop();
        S.pausedByHide = true;
        showBanner('Paused in background — tap Resume', 'Resume');
      }
    } else if (S.pausedByHide) {
      showBanner('Paused in background — tap Resume', 'Resume');
    }
  });

  el.reconnectBtn.addEventListener('click', () => {
    S.pausedByHide = false;
    hideBanner();
    if (!ws || ws.readyState !== WebSocket.OPEN) connect();
    if (!S.micActive) startMic();
  });

  function openSheet() { el.sheet.hidden = false; }
  function closeSheet() { el.sheet.hidden = true; }
  el.menuBtn.addEventListener('click', openSheet);
  el.closeSheet.addEventListener('click', closeSheet);
  el.closeSheetTop.addEventListener('click', closeSheet);
  el.sheet.addEventListener('click', (ev) => { if (ev.target === el.sheet) closeSheet(); });

  el.voiceSel.addEventListener('change', () => {
    S.voice = el.voiceSel.value;
    savePrefs();
    send({ type: 'set_voice', voice: S.voice, speed: S.speed });
  });
  el.speed.addEventListener('input', () => {
    S.speed = parseFloat(el.speed.value) || 1.0;
    el.speedVal.textContent = S.speed.toFixed(2) + '×';
    savePrefs();
    send({ type: 'set_voice', voice: S.voice, speed: S.speed });
  });
  el.pause.addEventListener('input', () => {
    S.pauseMs = parseInt(el.pause.value, 10) || 850;
    el.pauseVal.textContent = S.pauseMs + ' ms';
    savePrefs();
    mic.setConfig({ pauseMs: S.pauseMs });
  });
  el.bargeToggle.addEventListener('change', () => {
    S.bargeIn = el.bargeToggle.checked;
    el.bargeBtn.classList.toggle('active', S.bargeIn);
    savePrefs();
    mic.setConfig({ bargeIn: S.bargeIn });
  });
  el.captionsToggle.addEventListener('change', () => {
    S.liveCaptions = el.captionsToggle.checked;
    savePrefs();
    mic.setConfig({ liveCaptions: S.liveCaptions && S.engines.active === 'rumble-gpu' });
  });
  el.autoVisionToggle.addEventListener('change', () => {
    S.autoVision = el.autoVisionToggle.checked;
    savePrefs();
  });
  el.resetBtn.addEventListener('click', () => {
    send({ type: 'reset' });
    closeSheet();
  });

  function init() {
    loadPrefs();
    el.speed.value = String(S.speed);
    el.speedVal.textContent = S.speed.toFixed(2) + '×';
    el.pause.value = String(S.pauseMs);
    el.pauseVal.textContent = S.pauseMs + ' ms';
    el.bargeToggle.checked = S.bargeIn;
    el.bargeBtn.classList.toggle('active', S.bargeIn);
    el.captionsToggle.checked = S.liveCaptions;
    el.autoVisionToggle.checked = S.autoVision;
    el.visionBtn.textContent = window.LiveMedia.canScreen ? 'Screen' : 'Camera';
    updateSttBadge();
    updateDiag();
    syncMuteBtn();
    syncAppState('idle');
    if (window.LiveWatch) {
      window.LiveWatch.init({
        base: BASE,
        send,
        isWsOpen: () => S.wsOpen,
        unlockAudio: () => player.unlock(),
        toggleMic: () => el.orb.click(),
        onVoiceEyesChange: syncVisionBadge,
        showNotice: (m) => { el.hearing.textContent = m || ''; },
      });
    }
    syncVisionBadge();
    connect();
  }

  init();
})();