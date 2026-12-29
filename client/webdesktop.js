// WebDesktop - protocol v1 client (see wd_protocol.pas)
(() => {
  'use strict';

  const HDR = 32;
  const MSG_KEYFRAME = 1, MSG_XORDELTA = 2, MSG_CURSOR = 3, MSG_POINTER = 4;
  const FLAG_ZSTD = 1;

  const $ = id => document.getElementById(id);

  // ------------------------------------------------------------- i18n
  // The language comes from ?lang=xx or from the browser's preferences;
  // texts missing in it fall back to English. Server messages carry a code
  // (+ args, {0} {1}); an unknown code shows the server's English text.
  const I18N = {
    en: {
      disconnected: 'disconnected', connecting: 'connecting...',
      reconnecting: 'reconnecting...', closed: 'closed',
      fit: 'Fit', fit_title: 'Toggle fit to window / 1:1', fullscreen: 'Full screen',
      pin: 'Pin', pin_title: 'Pin the bar', logout: 'Log out',
      login_title: 'Sign in to the remote desktop', user: 'User', password: 'Password',
      sign_in: 'Sign in', login_failed: 'Login failed',
      starting: 'Starting session...', session_closed: 'Session closed',
      click_restart: '{0} - click to start again',
      server_unavailable: 'Server unavailable',
      connection_lost: 'Connection to the server lost. Reconnecting...',
      // codes sent by the server (wd_protocol.pas, ReasonTexts)
      bad_login: 'Invalid user name or password',
      too_many_attempts: 'Too many attempts. Wait a few seconds.',
      access_denied: 'Access denied',
      session_not_found: 'Session not found',
      login_expired: 'Login expired or invalid',
      screen_unavailable: 'Screen "{0}" is not available',
      session_limit: 'Session limit reached',
      backend_unavailable: 'Backend "{0}" is not available on this platform',
      backend_max_sessions: 'The backend "{0}" allows only {1} session(s) (use SessionPolicy = spShared)',
      start_failed: 'The session could not be started: {0}',
      display_ended: 'The session display ended ({0})',
      app_exited: 'The program ended (exit code {0})',
      idle: 'Session closed after being idle',
      server_stopped: 'Server stopped',
      closed_by_admin: 'Closed by the administrator',
    },
    pt: {
      disconnected: 'desconectado', connecting: 'conectando...',
      reconnecting: 'reconectando...', closed: 'encerrada',
      fit: 'Ajustar', fit_title: 'Alternar ajuste à janela / 1:1', fullscreen: 'Tela cheia',
      pin: 'Fixar', pin_title: 'Fixar barra', logout: 'Sair',
      login_title: 'Entrar no desktop remoto', user: 'Usuário', password: 'Senha',
      sign_in: 'Entrar', login_failed: 'Falha no login',
      starting: 'Iniciando sessão...', session_closed: 'Sessão encerrada',
      click_restart: '{0} - clique para iniciar novamente',
      server_unavailable: 'Servidor indisponível',
      connection_lost: 'Conexão com o servidor perdida. Reconectando...',
      bad_login: 'Usuário ou senha inválidos',
      too_many_attempts: 'Muitas tentativas. Aguarde alguns segundos.',
      access_denied: 'Acesso negado',
      session_not_found: 'Sessão não encontrada',
      login_expired: 'Login expirado ou inválido',
      screen_unavailable: 'Tela "{0}" não disponível',
      session_limit: 'Limite de sessões atingido',
      backend_unavailable: 'Backend "{0}" não disponível nesta plataforma',
      backend_max_sessions: 'O backend "{0}" permite apenas {1} sessão(ões) (use SessionPolicy = spShared)',
      start_failed: 'Não foi possível iniciar a sessão: {0}',
      display_ended: 'O display da sessão terminou ({0})',
      app_exited: 'O programa foi encerrado (código {0})',
      idle: 'Sessão encerrada por inatividade',
      server_stopped: 'Servidor encerrado',
      closed_by_admin: 'Encerrada pelo administrador',
    },
  };
  const qsLang = new URLSearchParams(location.search).get('lang');
  const prefs = (qsLang ? [qsLang] : []).concat(navigator.languages || [navigator.language || 'en']);
  const langTag = prefs.find(l => l && I18N[l.toLowerCase().split('-')[0]]) || 'en';
  const lang = langTag.toLowerCase().split('-')[0];
  // tag sent to the server (WEBDESKTOP_LANG of the session programs)
  const browserLang = ((qsLang || (navigator.languages || [])[0] || navigator.language || '')
    .match(/^[A-Za-z0-9-]{1,35}$/) || [''])[0];
  function fmt(t, args) {
    return t.replace(/\{(\d+)\}/g, (all, i) => (args && args[i] !== undefined) ? args[i] : all);
  }
  function tr(key, args) {
    const t = (I18N[lang] && I18N[lang][key]) || I18N.en[key] || key;
    return fmt(t, args);
  }
  // text of a server message: its code translated, else the server's text
  function serverText(code, args, text, fallbackKey) {
    if (code && (I18N[lang][code] || I18N.en[code])) return tr(code, args);
    return text || tr(fallbackKey);
  }
  document.documentElement.lang = langTag;
  document.querySelectorAll('[data-i18n]').forEach(el => { el.textContent = tr(el.dataset.i18n); });
  document.querySelectorAll('[data-i18n-title]').forEach(el => { el.title = tr(el.dataset.i18nTitle); });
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
  // Erro de conexão aparece por cima da tela remota; não sobrepõe o formulário de login.
  function showConnectionError(text) {
    if ($('login').hidden) showMessage(text);
  }

  $('btnScale').onclick = () => {
    cv.classList.toggle('fit');
    $('btnScale').textContent = cv.classList.contains('fit') ? tr('fit') : '1:1';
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
      if (!r.ok || !j.token) throw new Error(serverText(j.code, [], j.error, 'login_failed'));
      token = j.token;
      sessionStorage.setItem('wd_token', token);
      $('pass').value = '';
      showMessage(tr('starting'));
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
    setStatus(tr('connecting'), '#e0b040');
    ws = new WebSocket(wsUrl());
    ws.binaryType = 'arraybuffer';
    ws.onopen = () => {
      const s = wantedSize();
      // a <token> <w> <h> <form|-> <lang>
      ws.send(`a ${token || '-'} ${s.w} ${s.h} ${formClass || '-'}` +
        (browserLang ? ` ${browserLang}` : ''));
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
      setStatus(tr('reconnecting'), '#d05050');
      showConnectionError(tr('connection_lost'));
      retryTimer = setTimeout(connect, retryDelay);
      retryDelay = Math.min(retryDelay * 2, 8000);
    };
  }

  // Envia um comando (mouse/teclado/...). Se o socket não está aberto, o dado
  // seria descartado em silêncio: mostra o estado de reconexão no status.
  function send(s) {
    if (ws && ws.readyState === WebSocket.OPEN) {
      ws.send(s);
      return true;
    }
    if (!wantClose) setStatus(tr('reconnecting'), '#d05050');
    return false;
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
      case 'error': {
        wantClose = true;
        const text = serverText(m.code, m.args, m.msg, 'session_closed');
        if (m.auth) {
          token = '';
          sessionStorage.removeItem('wd_token');
          showLogin(text);
        } else showMessage(text);
        break;
      }
      case 'bye': {
        wantClose = true;
        setStatus(tr('closed'), '#888');
        const reason = serverText(m.code, m.args, m.reason, 'session_closed');
        if (m.logout && cfg.auth) {
          // main program exited: logout (login revoked on the server)
          token = '';
          sessionStorage.removeItem('wd_token');
          showLogin(reason);
        } else if (m.logout) {
          // no authentication: offer to start a new session
          showMessage(tr('click_restart', [reason]));
          $('msg').onclick = () => { $('msg').onclick = null; showMessage(tr('starting')); connect(); };
        } else showMessage(reason);
        break;
      }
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
      showMessage(tr('server_unavailable'));
      return;
    }
    document.title = cfg.title || document.title;
    if (cfg.auth && !token) showLogin();
    else { showMessage('Conectando...'); connect(); }
    setInterval(pingServer, PING_INTERVAL);
  })();

  // Verifica a cada PING_INTERVAL se o servidor HTTP responde (GET api/ping).
  // Falha ou timeout => servidor indisponível, mostrado no status.
  const PING_INTERVAL = 2000;
  const PING_TIMEOUT = 100;    // menor que o intervalo: pings não se acumulam
  let httpAlive = true;
  async function pingServer() {
    const ctrl = new AbortController();
    const timer = setTimeout(() => ctrl.abort(), PING_TIMEOUT);
    let ok = false;
    try {
      const r = await fetch('api/ping', { cache: 'no-store', signal: ctrl.signal });
      ok = r.ok;
    } catch (e) {
      ok = false;
    } finally {
      clearTimeout(timer);
    }
    if (!ok) {
      httpAlive = false;
      setStatus(tr('server_unavailable'), '#d05050');
      showConnectionError(tr('server_unavailable'));
    } else if (!httpAlive) {
      httpAlive = true;
      // servidor voltou: o status do socket volta a ser decidido pela conexão
      if (!(ws && ws.readyState === WebSocket.OPEN) && !wantClose) {
        setStatus(tr('reconnecting'), '#d05050');
        showConnectionError(tr('connection_lost'));
      }
    }
  }
})();
// teste do workflow client-inc (pode remover)
