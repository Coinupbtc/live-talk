window.LiveMedia = (function () {
  'use strict';

  function b64ToArrayBuffer(b64) {
    var bin = atob(b64);
    var len = bin.length;
    var bytes = new Uint8Array(len);
    for (var i = 0; i < len; i++) bytes[i] = bin.charCodeAt(i);
    return bytes.buffer;
  }

  function pcmToBase64(int16Arrays) {
    var total = 0;
    for (var i = 0; i < int16Arrays.length; i++) total += int16Arrays[i].length;
    var bytes = new Uint8Array(total * 2);
    var off = 0;
    for (var a = 0; a < int16Arrays.length; a++) {
      var arr = int16Arrays[a];
      for (var j = 0; j < arr.length; j++) {
        var v = arr[j];
        bytes[off++] = v & 0xff;
        bytes[off++] = (v >> 8) & 0xff;
      }
    }
    var CHUNK = 0x8000;
    var parts = [];
    for (var p = 0; p < bytes.length; p += CHUNK) {
      var sub = bytes.subarray(p, Math.min(p + CHUNK, bytes.length));
      parts.push(String.fromCharCode.apply(null, sub));
    }
    return btoa(parts.join(''));
  }

  function createPlayer(callbacks) {
    callbacks = callbacks || {};
    var onPlayStart = callbacks.onPlayStart || function () {};
    var onPlayEnd = callbacks.onPlayEnd || function () {};
    var onError = callbacks.onError || function () {};

    var ctx = null;
    var queue = [];
    var active = null;
    var watchdog = null;
    var draining = false;
    var decoding = false;
    var playGen = 0;
    var minTurnId = 0;
    var cancelledTurnId = -1;

    function ensureCtx() {
      if (!ctx) {
        var AC = window.AudioContext || window.webkitAudioContext;
        if (!AC) return null;
        try { ctx = new AC(); } catch (e) { onError('AudioContext unavailable'); return null; }
      }
      return ctx;
    }

    function unlock() {
      var c = ensureCtx();
      if (!c) return;
      try {
        if (c.state !== 'running') {
          var rp = c.resume();
          if (rp && typeof rp.catch === 'function') rp.catch(function () {});
        }
      } catch (e) {}
      try {
        var b = c.createBuffer(1, 1, 22050);
        var s = c.createBufferSource();
        s.buffer = b;
        s.connect(c.destination);
        s.start(0);
      } catch (e) {}
    }

    function clearWatchdog() {
      if (watchdog) { clearTimeout(watchdog); watchdog = null; }
    }

    function stopActive() {
      clearWatchdog();
      if (active) {
        try { active.onended = null; } catch (e) {}
        try { active.stop(0); } catch (e) {}
        try { active.disconnect(); } catch (e) {}
        active = null;
      }
    }

    function maybeEnd() {
      if (queue.length === 0 && !decoding && !active) {
        onPlayEnd(false);
      }
    }

    function drain() {
      if (draining) return;
      draining = true;
      (function next() {
        if (active) return;
        if (!queue.length) { draining = false; maybeEnd(); return; }
        var item = queue.shift();
        if (item.turnId < minTurnId || item.turnId === cancelledTurnId) { return next(); }
        var c = ensureCtx();
        if (!c) { draining = false; return; }
        if (c.state !== 'running') {
          try {
            var dp = c.resume();
            if (dp && typeof dp.catch === 'function') dp.catch(function () {});
          } catch (e) {}
        }
        var buf;
        try { buf = b64ToArrayBuffer(item.wavB64); } catch (e) { onError('bad audio chunk'); return next(); }
        var gen = playGen;
        decoding = true;
        c.decodeAudioData(buf.slice(0), function (audioBuf) {
          if (gen !== playGen) return;
          decoding = false;
          if (item.turnId < minTurnId || item.turnId === cancelledTurnId) { return next(); }
          var src;
          try {
            src = c.createBufferSource();
            src.buffer = audioBuf;
            src.connect(c.destination);
          } catch (e) { onError('playback failed'); return next(); }
          active = src;
          onPlayStart();
          var dur = (audioBuf.duration || 0) + 1.5;
          watchdog = setTimeout(function () {
            if (gen !== playGen || active !== src) return;
            stopActive();
            next();
          }, dur * 1000);
          src.onended = function () {
            if (gen !== playGen || active !== src) return;
            stopActive();
            next();
          };
          try { src.start(0); } catch (e) {
            stopActive();
            onError('start failed');
            next();
          }
        }, function () {
          if (gen !== playGen) return;
          decoding = false;
          onError('decode failed');
          next();
        });
      })();
    }

    function enqueue(turnId, seq, wavB64) {
      if (turnId < minTurnId || turnId === cancelledTurnId) return;
      var item = { turnId: turnId, seq: seq, wavB64: wavB64 };
      var i = queue.length;
      while (i > 0) {
        var prev = queue[i - 1];
        if (prev.turnId < turnId || (prev.turnId === turnId && prev.seq <= seq)) break;
        i--;
      }
      queue.splice(i, 0, item);
      drain();
    }

    function stopAll(cancelTurnId) {
      playGen += 1;
      if (typeof cancelTurnId === 'number') {
        cancelledTurnId = cancelTurnId;
        minTurnId = Math.max(minTurnId, cancelTurnId + 1);
      }
      queue.length = 0;
      var wasActive = !!active;
      stopActive();
      draining = false;
      decoding = false;
      if (wasActive) onPlayEnd(true);
    }

    function resetSession() {
      playGen += 1;
      minTurnId = 0;
      cancelledTurnId = -1;
      queue.length = 0;
      stopActive();
      draining = false;
      decoding = false;
    }

    function isBusy() {
      return !!active || decoding || queue.length > 0;
    }

    return { unlock: unlock, enqueue: enqueue, stopAll: stopAll, resetSession: resetSession, isBusy: isBusy };
  }

  function createMic(callbacks) {
    callbacks = callbacks || {};
    var onLevel = callbacks.onLevel || function () {};
    var onPartial = callbacks.onPartial || function () {};
    var onTurn = callbacks.onTurn || function () {};
    var onBargeIn = callbacks.onBargeIn || function () {};
    var onError = callbacks.onError || function () {};
    var onDead = callbacks.onDead || function () {};

    var cfg = { pauseMs: 850, muted: false, bargeIn: true, liveCaptions: true, aiActive: false };
    var stream = null, ctx = null, source = null, proc = null, sink = null;
    var running = false;
    var startToken = 0;
    var targetRate = 16000;
    var inRate = 48000;

    var noiseSamples = [];
    var floor = 0.006;
    var calibrated = false;
    var calibStartMs = 0;
    var CALIB_MS = 350;
    var CALIB_MIN_SAMPLES = 3;

    var speaking = false;
    var speechStart = 0;
    var lastVoice = 0;
    var speechMs = 0;
    var voicedMs = 0;
    var chunks = [];
    var preRoll = [];
    var preRollMs = 300;
    var lastPartialAt = 0;
    var bargeFrames = 0;
    var bargeStart = 0;
    var MAX_UTTERANCE_MS = 30000;

    var frameCount = 0;
    var maxRawPeak = 0;
    var watchdogTimer = null;
    var watchdogTimer2 = null;

    function resampleTo16k(float32, srcRate) {
      if (srcRate === targetRate) {
        var out = new Int16Array(float32.length);
        for (var i = 0; i < float32.length; i++) {
          var s = Math.max(-1, Math.min(1, float32[i]));
          out[i] = s < 0 ? s * 0x8000 : s * 0x7fff;
        }
        return out;
      }
      var ratio = srcRate / targetRate;
      var outLen = Math.floor(float32.length / ratio);
      var out2 = new Int16Array(outLen);
      for (var j = 0; j < outLen; j++) {
        var pos = j * ratio;
        var idx = Math.floor(pos);
        var frac = pos - idx;
        var a = float32[idx] || 0;
        var b = float32[idx + 1] || a;
        var v = a + (b - a) * frac;
        v = Math.max(-1, Math.min(1, v));
        out2[j] = v < 0 ? v * 0x8000 : v * 0x7fff;
      }
      return out2;
    }

    function rmsOf(float32) {
      var sum = 0;
      for (var i = 0; i < float32.length; i++) sum += float32[i] * float32[i];
      return Math.sqrt(sum / float32.length);
    }

    function percentile(arr, p) {
      if (!arr.length) return 0;
      var sorted = arr.slice().sort(function (a, b) { return a - b; });
      var idx = Math.floor((sorted.length - 1) * p);
      return sorted[idx];
    }

    function resetSpeech() {
      speaking = false;
      speechStart = 0;
      lastVoice = 0;
      speechMs = 0;
      voicedMs = 0;
      chunks = [];
      lastPartialAt = 0;
    }

    function pushPreRoll(pcm, frameMs) {
      preRoll.push({ pcm: pcm, ms: frameMs });
      var preMs = 0;
      for (var i = 0; i < preRoll.length; i++) preMs += preRoll[i].ms;
      while (preMs > preRollMs && preRoll.length > 1) {
        preMs -= preRoll.shift().ms;
      }
    }

    function handleFrame(float32) {
      var now = performance.now();
      var rms = rmsOf(float32);
      if (rms > maxRawPeak) maxRawPeak = rms;
      var frameMs = (float32.length / inRate) * 1000;
      var pcm = resampleTo16k(float32, inRate);

      if (!calibrated) {
        noiseSamples.push(rms);
        pushPreRoll(pcm, frameMs);
        if (now - calibStartMs >= CALIB_MS && noiseSamples.length >= CALIB_MIN_SAMPLES) {
          floor = Math.max(0.004, Math.min(0.015, percentile(noiseSamples, 0.15)));
          calibrated = true;
        }
        if (!calibrated) {
          onLevel(rms, false, 0);
          return;
        }
      }

      if (cfg.muted) {
        onLevel(0, false, 0);
        if (speaking) resetSpeech();
        return;
      }

      if (cfg.aiActive) {
        if (cfg.bargeIn) {
          pushPreRoll(pcm, frameMs);
          var bThresh = Math.max(floor * 3.0, 0.035);
          if (rms > bThresh) {
            if (!bargeFrames) bargeStart = now;
            bargeFrames++;
            var sustained = now - bargeStart;
            if (sustained >= 220) {
              bargeFrames = 0;
              onBargeIn();
              speaking = true;
              speechStart = now;
              lastVoice = now;
              speechMs = 0;
              voicedMs = 0;
              chunks = [];
              for (var pk = 0; pk < preRoll.length; pk++) {
                chunks.push(preRoll[pk].pcm);
                speechMs += preRoll[pk].ms;
                voicedMs += preRoll[pk].ms;
              }
              preRoll = [];
              lastPartialAt = now;
              onLevel(rms, true, 0);
              return;
            }
          } else {
            bargeFrames = 0;
          }
        }
        onLevel(0, false, 0);
        if (speaking) resetSpeech();
        return;
      }

      var voiceThresh = Math.max(floor * 2.2, 0.012);
      var holdThresh = Math.max(floor * 1.6, 0.008);
      var isVoice = speaking ? (rms > holdThresh) : (rms > voiceThresh);

      if (!speaking) {
        pushPreRoll(pcm, frameMs);
        if (isVoice) {
          speaking = true;
          speechStart = now;
          lastVoice = now;
          speechMs = frameMs;
          voicedMs = frameMs;
          chunks = [];
          for (var k = 0; k < preRoll.length; k++) chunks.push(preRoll[k].pcm);
          preRoll = [];
          lastPartialAt = now;
          onLevel(rms, true, 0);
        } else {
          floor = rms < floor ? floor * 0.94 + rms * 0.06 : floor * 0.995 + rms * 0.005;
          floor = Math.max(0.004, Math.min(0.032, floor));
          onLevel(rms, false, 0);
        }
        return;
      }

      chunks.push(pcm);
      speechMs += frameMs;
      if (isVoice) {
        voicedMs += frameMs;
        lastVoice = now;
      }

      var silenceMs = now - lastVoice;
      var progress = Math.min(1, silenceMs / cfg.pauseMs);
      onLevel(rms, true, progress);

      if (cfg.liveCaptions && now - lastPartialAt >= 1200) {
        lastPartialAt = now;
        var maxChunks = Math.ceil(6000 / frameMs);
        var slice = chunks.length > maxChunks ? chunks.slice(chunks.length - maxChunks) : chunks;
        try { onPartial(pcmToBase64(slice)); } catch (e) {}
      }

      if (speechMs >= MAX_UTTERANCE_MS) {
        floor = Math.min(0.032, Math.max(floor * 1.35, rms * 0.85));
        try { onTurn(pcmToBase64(chunks)); } catch (e) {}
        resetSpeech();
        return;
      }

      if (silenceMs >= cfg.pauseMs) {
        if (voicedMs >= 220) {
          try { onTurn(pcmToBase64(chunks)); } catch (e) {}
        }
        resetSpeech();
      }
    }

    function clearWatchdogs() {
      if (watchdogTimer) { clearTimeout(watchdogTimer); watchdogTimer = null; }
      if (watchdogTimer2) { clearTimeout(watchdogTimer2); watchdogTimer2 = null; }
    }

    function start(opts) {
      if (running) return Promise.resolve();
      opts = opts || {};
      if (opts.pauseMs) cfg.pauseMs = opts.pauseMs;
      if (typeof opts.muted === 'boolean') cfg.muted = opts.muted;
      if (typeof opts.bargeIn === 'boolean') cfg.bargeIn = opts.bargeIn;
      if (typeof opts.liveCaptions === 'boolean') cfg.liveCaptions = opts.liveCaptions;
      if (typeof opts.aiActive === 'boolean') cfg.aiActive = opts.aiActive;

      if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
        onError('Microphone requires HTTPS or a supported browser');
        return Promise.reject(new Error('getUserMedia unavailable'));
      }

      var token = ++startToken;

      var AC = window.AudioContext || window.webkitAudioContext;
      var localCtx = null;
      var localStream = null;
      if (AC) {
        try {
          localCtx = new AC();
          if (localCtx.state !== 'running') {
            localCtx.resume().catch(function () {});
          }
        } catch (e) { localCtx = null; }
      }
      if (!AC || !localCtx) {
        onError('AudioContext unavailable');
        return Promise.reject(new Error('AudioContext unavailable'));
      }

      return navigator.mediaDevices.getUserMedia({
        audio: {
          echoCancellation: true,
          noiseSuppression: true,
          autoGainControl: true,
          channelCount: 1
        }
      }).then(function (s) {
        localStream = s;
        if (token !== startToken) {
          try { s.getTracks().forEach(function (t) { t.stop(); }); } catch (e) {}
          try { if (localCtx && localCtx.state !== 'closed') localCtx.close(); } catch (e) {}
          return Promise.reject(new Error('cancelled'));
        }
        try { if (ctx && ctx.state !== 'closed') ctx.close(); } catch (e) {}
        ctx = localCtx;
        var resumeP = (ctx.state !== 'running')
          ? Promise.race([
              ctx.resume().catch(function () {}),
              new Promise(function (res) { setTimeout(res, 1200); })
            ])
          : Promise.resolve();
        return resumeP.then(function () {
          if (token !== startToken) {
            try { s.getTracks().forEach(function (t) { t.stop(); }); } catch (e) {}
            try { if (localCtx && localCtx.state !== 'closed') localCtx.close(); } catch (e) {}
            return Promise.reject(new Error('cancelled'));
          }
          stream = s;
          inRate = ctx.sampleRate || 48000;
          source = ctx.createMediaStreamSource(stream);
          proc = ctx.createScriptProcessor(4096, 1, 1);
          proc.onaudioprocess = function (ev) {
            if (!running) return;
            frameCount++;
            var input = ev.inputBuffer.getChannelData(0);
            handleFrame(input);
          };
          sink = ctx.createGain();
          sink.gain.value = 0.00001;
          source.connect(proc);
          proc.connect(sink);
          sink.connect(ctx.destination);
          running = true;
          frameCount = 0;
          maxRawPeak = 0;
          calibrated = false;
          calibStartMs = performance.now();
          noiseSamples = [];
          resetSpeech();
          preRoll = [];
          bargeFrames = 0;
          ctx.onstatechange = function () {
            if (running && ctx && ctx.state !== 'running') {
              try { ctx.resume().catch(function () {}); } catch (e) {}
            }
          };
          try {
            stream.getAudioTracks().forEach(function (t) {
              t.onended = function () {
                if (!running || token !== startToken) return;
                stop();
                onDead();
                onError('Microphone paused by iOS — tap Mic again.');
              };
            });
          } catch (e) {}
          clearWatchdogs();
          watchdogTimer = setTimeout(function () {
            watchdogTimer = null;
            if (!running) return;
            var prevFrames = frameCount;
            if (prevFrames < 10 || (prevFrames >= 12 && maxRawPeak === 0)) {
              try { if (ctx && ctx.state !== 'running') ctx.resume().catch(function () {}); } catch (e) {}
              watchdogTimer2 = setTimeout(function () {
                watchdogTimer2 = null;
                if (!running) return;
                if (frameCount === prevFrames || frameCount === 0 || (frameCount >= 12 && maxRawPeak === 0)) {
                  stop();
                  onDead();
                  onError('Mic not receiving audio — tap Mic again or check Safari microphone permission.');
                }
              }, 1500);
            }
          }, 2500);
        });
      }).catch(function (err) {
        if (localStream && localStream !== stream) {
          try { localStream.getTracks().forEach(function (t) { t.stop(); }); } catch (e) {}
        } else if (localStream && token === startToken && !running) {
          try { localStream.getTracks().forEach(function (t) { t.stop(); }); } catch (e) {}
          stream = null;
        }
        try { if (localCtx && localCtx.state !== 'closed') localCtx.close(); } catch (e) {}
        if (token === startToken && !running) {
          ctx = null;
        }
        if (err && err.message !== 'cancelled') {
          onError((err && err.message) || 'mic permission denied');
        }
        throw err;
      });
    }

    function stop() {
      startToken++;
      running = false;
      clearWatchdogs();
      try { if (ctx) ctx.onstatechange = null; } catch (e) {}
      try { if (stream) stream.getTracks().forEach(function (t) { t.onended = null; }); } catch (e) {}
      try { if (proc) { proc.onaudioprocess = null; proc.disconnect(); } } catch (e) {}
      try { if (source) source.disconnect(); } catch (e) {}
      try { if (sink) sink.disconnect(); } catch (e) {}
      try { if (stream) stream.getTracks().forEach(function (t) { t.stop(); }); } catch (e) {}
      try { if (ctx && ctx.state !== 'closed') ctx.close(); } catch (e) {}
      proc = null; source = null; sink = null; stream = null; ctx = null;
      maxRawPeak = 0;
      resetSpeech();
      preRoll = [];
      bargeFrames = 0;
    }

    function finishTurn() {
      if (running && speaking && chunks.length && voicedMs >= 200) {
        try { onTurn(pcmToBase64(chunks)); } catch (e) {}
      }
      if (speaking) resetSpeech();
    }

    function isRunning() {
      return running;
    }

    function setConfig(next) {
      if (!next) return;
      if (typeof next.pauseMs === 'number') cfg.pauseMs = next.pauseMs;
      if (typeof next.muted === 'boolean') cfg.muted = next.muted;
      if (typeof next.bargeIn === 'boolean') cfg.bargeIn = next.bargeIn;
      if (typeof next.liveCaptions === 'boolean') cfg.liveCaptions = next.liveCaptions;
      if (typeof next.aiActive === 'boolean') cfg.aiActive = next.aiActive;
    }

    return { start: start, stop: stop, setConfig: setConfig, finishTurn: finishTurn, isRunning: isRunning };
  }

  function createVision(videoEl, callbacks) {
    callbacks = callbacks || {};
    var onChange = callbacks.onChange || function () {};
    var onError = callbacks.onError || function () {};

    var canScreen = !!(navigator.mediaDevices &&
      navigator.mediaDevices.getDisplayMedia &&
      !/iPhone|iPad|iPod/i.test(navigator.userAgent));

    var stream = null;
    var mode = null;
    var facingMode = 'environment';
    var active = false;

    function cleanup() {
      if (stream) {
        try { stream.getTracks().forEach(function (t) { t.stop(); }); } catch (e) {}
        stream = null;
      }
      if (videoEl) {
        try { videoEl.srcObject = null; } catch (e) {}
      }
    }

    function attach(s, m) {
      stream = s;
      mode = m;
      active = true;
      if (videoEl) {
        videoEl.srcObject = s;
        videoEl.muted = true;
        videoEl.playsInline = true;
        try { videoEl.play(); } catch (e) {}
      }
      try {
        s.getVideoTracks().forEach(function (t) {
          t.onended = function () { stop(); };
        });
      } catch (e) {}
      onChange({ active: true, mode: mode, canFlip: mode === 'camera' });
    }

    function startCamera() {
      return navigator.mediaDevices.getUserMedia({
        video: { facingMode: facingMode },
        audio: false
      }).then(function (s) { attach(s, 'camera'); });
    }

    function start(m) {
      m = m || 'camera';
      cleanup();
      active = false;
      if (m === 'screen' && canScreen) {
        return navigator.mediaDevices.getDisplayMedia({
          video: { frameRate: 2 },
          audio: false
        }).then(function (s) { attach(s, 'screen'); })
          .catch(function () {
            onError('Screen share cancelled.');
            onChange({ active: false, mode: null, canFlip: false });
          });
      }
      return startCamera().catch(function (err) {
        onError((err && err.message) || 'camera unavailable');
        onChange({ active: false, mode: null, canFlip: false });
        throw err;
      });
    }

    function flip() {
      if (mode !== 'camera') return Promise.resolve();
      facingMode = facingMode === 'environment' ? 'user' : 'environment';
      cleanup();
      active = false;
      return startCamera();
    }

    function captureJpeg(maxWidth, quality) {
      maxWidth = maxWidth || 1024;
      quality = typeof quality === 'number' ? quality : 0.72;
      if (!videoEl || !videoEl.videoWidth) return null;
      var vw = videoEl.videoWidth;
      var vh = videoEl.videoHeight;
      var scale = vw > maxWidth ? maxWidth / vw : 1;
      var cw = Math.round(vw * scale);
      var ch = Math.round(vh * scale);
      var canvas = document.createElement('canvas');
      canvas.width = cw;
      canvas.height = ch;
      var g = canvas.getContext('2d');
      if (!g) return null;
      try { g.drawImage(videoEl, 0, 0, cw, ch); } catch (e) { return null; }
      try { return canvas.toDataURL('image/jpeg', quality); } catch (e) { return null; }
    }

    function stop() {
      cleanup();
      var was = active;
      active = false;
      mode = null;
      if (was) onChange({ active: false, mode: null, canFlip: false });
    }

    return { start: start, flip: flip, captureJpeg: captureJpeg, stop: stop, canScreen: canScreen };
  }

  function fileToJpegDataUrl(file, maxWidth, quality, maxChars) {
    maxWidth = maxWidth || 1280;
    quality = typeof quality === 'number' ? quality : 0.80;
    maxChars = maxChars || 750000;
    return new Promise(function (resolve, reject) {
      if (!file) {
        reject(new Error('No file provided'));
        return;
      }
      if (typeof file.size === 'number' && file.size > 25 * 1024 * 1024) {
        reject(new Error('Image too large (max 25 MB)'));
        return;
      }
      var url = null;
      var img = new Image();
      var done = false;
      function cleanup() {
        if (url) {
          try { URL.revokeObjectURL(url); } catch (e) {}
          url = null;
        }
      }
      function fail(msg) {
        if (done) return;
        done = true;
        cleanup();
        reject(new Error(msg || 'Could not read image'));
      }
      img.onload = function () {
        if (done) return;
        try {
          var w = img.naturalWidth || img.width || 0;
          var h = img.naturalHeight || img.height || 0;
          if (!w || !h) { fail('Could not read image'); return; }
          var widths = [maxWidth, Math.min(maxWidth, 1024), Math.min(maxWidth, 800), Math.min(maxWidth, 640)];
          var quals = [quality, Math.min(quality, 0.68), Math.min(quality, 0.54), 0.42];
          var dataUrl = null;
          for (var wi = 0; wi < widths.length; wi++) {
            var targetW = widths[wi];
            var scale = 1;
            if (w > targetW) scale = targetW / w;
            if (h * scale > targetW) scale = targetW / h;
            var cw = Math.max(1, Math.round(w * scale));
            var ch = Math.max(1, Math.round(h * scale));
            var canvas = document.createElement('canvas');
            canvas.width = cw;
            canvas.height = ch;
            var g = canvas.getContext('2d');
            if (!g) { fail('Canvas unavailable'); return; }
            g.fillStyle = '#ffffff';
            g.fillRect(0, 0, cw, ch);
            g.drawImage(img, 0, 0, cw, ch);
            for (var qi = 0; qi < quals.length; qi++) {
              dataUrl = canvas.toDataURL('image/jpeg', quals[qi]);
              if (dataUrl && dataUrl.length <= maxChars) {
                done = true;
                cleanup();
                resolve(dataUrl);
                return;
              }
            }
          }
          fail('Image too large after compression — try cropping or a smaller screenshot');
        } catch (e) {
          fail('Could not process image');
        }
      };
      img.onerror = function () {
        fail('Could not read image');
      };
      try {
        if (typeof URL !== 'undefined' && URL.createObjectURL) {
          url = URL.createObjectURL(file);
          img.src = url;
        } else if (typeof FileReader !== 'undefined') {
          var reader = new FileReader();
          reader.onload = function () { img.src = reader.result; };
          reader.onerror = function () { fail('Could not read image'); };
          reader.readAsDataURL(file);
        } else {
          fail('Could not read image');
        }
      } catch (e) {
        fail('Could not read image');
      }
    });
  }

  return {
    createPlayer: createPlayer,
    createMic: createMic,
    createVision: createVision,
    fileToJpegDataUrl: fileToJpegDataUrl,
    canScreen: !!(navigator.mediaDevices &&
      navigator.mediaDevices.getDisplayMedia &&
      !/iPhone|iPad|iPod/i.test(navigator.userAgent))
  };
})();