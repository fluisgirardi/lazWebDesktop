// WebDesktop - protocol v1 client (see wd_protocol.pas)
(() => {
  'use strict';

  const HDR = 32;
  const MSG_KEYFRAME = 1, MSG_XORDELTA = 2, MSG_CURSOR = 3, MSG_POINTER = 4;
  const FLAG_ZSTD = 1;

  const $ = id => document.getElementById(id);
  const cv = $('cv');
  const ctx = cv.getContext('2d', { alpha: false });

  let cfg = null;
  let ws = null;
  let token = sessionStorage.getItem('wd_token') || '';
  let img = null, img32 = null;      // accumulated frame (ImageData + u32 view)
  let width = 0, height = 0;
  let lastSeq = -1, synced = false;
  let dirtyTop = Infinity, dirtyBottom = -1, rafPending = false;
  let retryDelay = 500, retryTimer = 0, pingTimer = 0;
  let wantClose = false;

  // ------------------------------------------------------- resolution
  // ?w=1366&h=768 (or width/height) pins the requested resolution; without them
  // the size of the window's visible area at login time is used and, if the
  // server allows it (resolution=dynamic), it follows window resizes.
  const qs = new URLSearchParams(location.search);
  const urlW = parseInt(qs.get('w') || qs.get('width'), 10);
  const urlH = parseInt(qs.get('h') || qs.get('height'), 10);
  const urlSize = urlW > 0 && urlH > 0 ? { w: urlW, h: urlH } : null;
  let sessionResize = false, resizeTimer = 0, sessionUser = '';
  // /screen/<class>: a form of the server application in a session of its own
  const formMatch = /\/screen\/([A-Za-z_][A-Za-z0-9_]*)$/.exec(location.pathname);
  const formClass = formMatch ? formMatch[1] : '';
  function wantedSize() {
    if (urlSize) return urlSize;
    const el = document.documentElement;
    return { w: el.clientWidth, h: el.clientHeight };
  }
  window.addEventListener('resize', () => {
    if (urlSize || !sessionResize) return;
    clearTimeout(resizeTimer);
    resizeTimer = setTimeout(() => {
      const s = wantedSize();
      if (s.w !== width || s.h !== height) send(`z ${s.w} ${s.h}`);
    }, 300);
  });

  // ---------------------------------------------------------------- UI
  function setStatus(text, color) {
    $('status').textContent = text;
    $('status').style.setProperty('--c', color);
  }
  function showLogin(err) {
    $('overlay').hidden = false;
    $('msg').hidden = true;
    $('login').hidden = false;
    $('loginErr').textContent = err || '';
    $('user').focus();
  }
  function showMessage(text) {
    $('overlay').hidden = false;
    $('login').hidden = true;
    $('msg').hidden = false;
    $('msg').textContent = text;
  }
  function hideOverlay() {
    $('overlay').hidden = true;
    cv.focus();
  }

  $('btnScale').onclick = () => {
    cv.classList.toggle('fit');
    $('btnScale').textContent = cv.classList.contains('fit') ? 'Ajustar' : '1:1';
    cv.focus();
  };
  $('btnFull').onclick = () => {
    if (document.fullscreenElement) document.exitFullscreen();
    else document.documentElement.requestFullscreen();
    cv.focus();
  };
  $('btnPin').onclick = () => { $('bar').classList.toggle('pinned'); cv.focus(); };
  $('btnLogout').onclick = async () => {
    try { await fetch('api/logout', { method: 'POST', body: new URLSearchParams({ token }) }); } catch (e) {}
    token = '';
    sessionStorage.removeItem('wd_token');
    wantClose = true;
    if (ws) ws.close();
    showLogin();
  };

  $('login').onsubmit = async ev => {
    ev.preventDefault();
    $('loginErr').textContent = '';
    try {
      const r = await fetch('api/login', {
        method: 'POST',
        body: new URLSearchParams({ user: $('user').value, password: $('pass').value }),
      });
      const j = await r.json();
      if (!r.ok || !j.token) throw new Error(j.error || 'Falha no login');
      token = j.token;
      sessionStorage.setItem('wd_token', token);
      $('pass').value = '';
      showMessage('Iniciando sessao...');
      connect();
    } catch (e) {
      $('loginErr').textContent = e.message;
    }
  };

  // ------------------------------------------------------- connection
  function wsUrl() {
    if (cfg.wsUrl) return cfg.wsUrl;
    const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
    return `${proto}//${location.hostname}:${cfg.wsPort}/`;
  }

  function connect() {
    clearTimeout(retryTimer);
    wantClose = false;
    synced = false;
    setStatus('conectando...', '#e0b040');
    ws = new WebSocket(wsUrl());
    ws.binaryType = 'arraybuffer';
    ws.onopen = () => {
      const s = wantedSize();
      ws.send(`a ${token || '-'} ${s.w} ${s.h}` + (formClass ? ` ${formClass}` : ''));
      clearInterval(pingTimer);
      pingTimer = setInterval(() => send('p'), 20000);
    };
    ws.onmessage = ev => {
      if (typeof ev.data === 'string') onControl(JSON.parse(ev.data));
      else onBinary(ev.data);
    };
    ws.onclose = () => {
      clearInterval(pingTimer);
      releaseAllKeys(false);
      ws = null;
      if (wantClose) return;
      setStatus('reconectando...', '#d05050');
      retryTimer = setTimeout(connect, retryDelay);
      retryDelay = Math.min(retryDelay * 2, 8000);
    };
  }

  function send(s) {
    if (ws && ws.readyState === WebSocket.OPEN) ws.send(s);
  }

  function onControl(m) {
    switch (m.t) {
      case 'hello':
        retryDelay = 500;
        sessionResize = !!m.resize;
        sessionUser = m.user;
        setStatus(`${m.user} @ ${m.w}x${m.h}`, '#4caf50');
        $('btnLogout').hidden = !cfg.auth;
        hideOverlay();
        break;
      case 'error':
        wantClose = true;
        if (m.auth) {
          token = '';
          sessionStorage.removeItem('wd_token');
          showLogin(m.msg);
        } else showMessage(m.msg);
        break;
      case 'bye':
        wantClose = true;
        setStatus('encerrada', '#888');
        if (m.logout && cfg.auth) {
          // main program exited: logout (login revoked on the server)
          token = '';
          sessionStorage.removeItem('wd_token');
          showLogin(m.reason || 'Sessao encerrada');
        } else if (m.logout) {
          // no authentication: offer to start a new session
          showMessage((m.reason || 'Sessao encerrada') + ' - clique para iniciar novamente');
          $('msg').onclick = () => { $('msg').onclick = null; showMessage('Iniciando sessao...'); connect(); };
        } else showMessage(m.reason || 'Sessao encerrada');
        break;
    }
  }

  // ----------------------------------------------------------- frames
  function ensureSize(w, h) {
    if (w === width && h === height && img) return;
    width = w; height = h;
    if (sessionUser) setStatus(`${sessionUser} @ ${w}x${h}`, '#4caf50');
    cv.width = w; cv.height = h;
    img = ctx.createImageData(w, h);
    img32 = new Uint32Array(img.data.buffer);
  }

  function payload(buf, flags) {
    const raw = new Uint8Array(buf, HDR);
    const out = (flags & FLAG_ZSTD) ? fzstd.decompress(raw) : raw;
    // Uint32Array requires 4-byte alignment
    return (out.byteOffset & 3) ? out.slice() : out;
  }

  function onBinary(buf) {
    const dv = new DataView(buf);
    const type = dv.getUint8(0), flags = dv.getUint8(1);
    const w = dv.getUint16(4, true), h = dv.getUint16(6, true);
    const rx = dv.getUint16(8, true), ry = dv.getUint16(10, true);
    const rw = dv.getUint16(12, true), rh = dv.getUint16(14, true);
    const seq = dv.getUint32(24, true);

    switch (type) {
      case MSG_KEYFRAME: {
        ensureSize(w, h);
        const p = payload(buf, flags);
        img.data.set(p, (ry * w + rx) * 4);
        lastSeq = seq;
        synced = true;
        markDirty(ry, ry + rh - 1);
        break;
      }
      case MSG_XORDELTA: {
        if (!synced || w !== width || h !== height || seq !== ((lastSeq + 1) >>> 0)) {
          // we lost a frame: ask for a keyframe and ignore until then
          if (synced) send('r');
          synced = false;
          return;
        }
        const p = payload(buf, flags);
        const src = new Uint32Array(p.buffer, p.byteOffset, p.byteLength >>> 2);
        const dst = img32;
        let o = ry * w + rx;          // rx = 0 and rw = w in v1: contiguous band
        for (let i = 0, n = src.length; i < n; i++, o++) dst[o] ^= src[i];
        lastSeq = seq;
        markDirty(ry, ry + rh - 1);
        break;
      }
      case MSG_CURSOR:
        setCursor(new Uint8ClampedArray(buf, HDR, w * h * 4), w, h, rx, ry);
        break;
      case MSG_POINTER:
        break; // reserved: draw the remote pointer in view-only mode
    }
  }

  function markDirty(top, bottom) {
    dirtyTop = Math.min(dirtyTop, top);
    dirtyBottom = Math.max(dirtyBottom, bottom);
    if (!rafPending) {
      rafPending = true;
      requestAnimationFrame(paint);
    }
  }

  function paint() {
    rafPending = false;
    if (!img || dirtyBottom < dirtyTop) return;
    ctx.putImageData(img, 0, 0, 0, dirtyTop, width, dirtyBottom - dirtyTop + 1);
    dirtyTop = Infinity;
    dirtyBottom = -1;
  }

  function setCursor(rgba, w, h, hx, hy) {
    if (!w || !h) { cv.style.cursor = 'none'; return; }
    const c = document.createElement('canvas');
    c.width = w; c.height = h;
    c.getContext('2d').putImageData(new ImageData(new Uint8ClampedArray(rgba), w, h), 0, 0);
    cv.style.cursor = `url(${c.toDataURL()}) ${hx} ${hy}, default`;
  }

  // ------------------------------------------------------------ input
  function toRemote(e) {
    const r = cv.getBoundingClientRect();
    const x = Math.floor((e.clientX - r.left) * cv.width / r.width);
    const y = Math.floor((e.clientY - r.top) * cv.height / r.height);
    return [Math.max(0, Math.min(cv.width - 1, x)), Math.max(0, Math.min(cv.height - 1, y))];
  }

  let pendingMove = null;
  cv.addEventListener('mousemove', e => {
    const first = !pendingMove;
    pendingMove = toRemote(e);
    if (first) requestAnimationFrame(() => {
      if (pendingMove) send(`m ${pendingMove[0]} ${pendingMove[1]}`);
      pendingMove = null;
    });
  });

  const BTN = [1, 2, 3, 8, 9];      // DOM button -> X11 button
  cv.addEventListener('mousedown', e => {
    cv.focus();
    const [x, y] = toRemote(e);
    send(`m ${x} ${y}`);
    send(`b ${BTN[e.button] || 1} 1`);
    e.preventDefault();
  });
  cv.addEventListener('mouseup', e => {
    const [x, y] = toRemote(e);
    send(`m ${x} ${y}`);
    send(`b ${BTN[e.button] || 1} 0`);
    e.preventDefault();
  });
  cv.addEventListener('contextmenu', e => e.preventDefault());

  let wheelAcc = 0;
  cv.addEventListener('wheel', e => {
    e.preventDefault();
    const step = e.deltaMode === 1 ? 3 : (e.deltaMode === 2 ? 1 : 100);
    wheelAcc += e.deltaY;
    while (Math.abs(wheelAcc) >= step) {
      const b = wheelAcc > 0 ? 5 : 4;
      send(`b ${b} 1`); send(`b ${b} 0`);
      wheelAcc -= Math.sign(wheelAcc) * step;
    }
  }, { passive: false });

  // KeyboardEvent.key -> X11 keysym
  const KEYSYMS = {
    Backspace: 0xff08, Tab: 0xff09, Enter: 0xff0d, Escape: 0xff1b, Delete: 0xffff,
    Home: 0xff50, ArrowLeft: 0xff51, ArrowUp: 0xff52, ArrowRight: 0xff53,
    ArrowDown: 0xff54, PageUp: 0xff55, PageDown: 0xff56, End: 0xff57,
    Insert: 0xff63, Pause: 0xff13, ScrollLock: 0xff14, PrintScreen: 0xff61,
    ContextMenu: 0xff67, NumLock: 0xff7f, CapsLock: 0xffe5, AltGraph: 0xfe03,
    F1: 0xffbe, F2: 0xffbf, F3: 0xffc0, F4: 0xffc1, F5: 0xffc2, F6: 0xffc3,
    F7: 0xffc4, F8: 0xffc5, F9: 0xffc6, F10: 0xffc7, F11: 0xffc8, F12: 0xffc9,
  };
  const BY_CODE = {
    ShiftLeft: 0xffe1, ShiftRight: 0xffe2, ControlLeft: 0xffe3, ControlRight: 0xffe4,
    AltLeft: 0xffe9, AltRight: 0xffea, MetaLeft: 0xffeb, MetaRight: 0xffec,
  };

  function keysymOf(e) {
    if (BY_CODE[e.code] && e.key !== 'AltGraph') return BY_CODE[e.code];
    if (KEYSYMS[e.key]) return KEYSYMS[e.key];
    if ([...e.key].length === 1) {
      const cp = e.key.codePointAt(0);
      return cp < 0x100 ? cp : (0x01000000 | cp);
    }
    return 0; // Dead, Unidentified, ...
  }

  const down = new Map();           // e.code -> keysym sent on keydown
  cv.addEventListener('keydown', e => {
    const ks = keysymOf(e);
    if (ks) {
      down.set(e.code, ks);
      send(`k ${ks} 1`);
    }
    e.preventDefault();
  });
  cv.addEventListener('keyup', e => {
    const ks = down.get(e.code) || keysymOf(e);
    down.delete(e.code);
    if (ks) send(`k ${ks} 0`);
    e.preventDefault();
  });
  function releaseAllKeys(notify = true) {
    if (notify) for (const ks of down.values()) send(`k ${ks} 0`);
    down.clear();
  }
  cv.addEventListener('blur', () => releaseAllKeys());

  // ------------------------------------------------------------ start
  (async () => {
    try {
      cfg = await (await fetch('api/config')).json();
    } catch (e) {
      showMessage('Servidor indisponivel');
      return;
    }
    document.title = cfg.title || document.title;
    if (cfg.auth && !token) showLogin();
    else { showMessage('Conectando...'); connect(); }
  })();
})();
