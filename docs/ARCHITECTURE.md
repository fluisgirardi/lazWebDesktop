# WebDesktop — architecture and design notes

This is the "how it works and why" document. Since M0 the X11 code sits
behind the `wd_backend` abstraction; since M1 (2026-11-30) the portable
units also build and pass their tests on Win64, and two Windows desktop
backends exist (`wd_windesktop`, `wd_capture_win`; see
`docs/WINDOWS_PORT.md`, "M2/M3 — what was done"). It complements `README.md`
(user-facing) and `docs/WINDOWS_PORT.md` (the Windows port plan). Everything
here describes the **Linux/X11 implementation as of commit `272e971`**
("Clean text passwords removed"), which is complete and tested.

## 1. What the component does

`TWebDesktopServer` (a non-visual `TComponent`) serves an HTML/JS client over
HTTP and a binary stream over WebSocket. Each logged-in user gets a **session**:
a private virtual screen (an `Xvfb` instance) with a program running inside
it (`SessionCommand`). The screen is captured, delta-encoded, compressed with
zstd and pushed to the browser, which decodes it onto a `<canvas>`. Keyboard
and mouse go the other way and are injected with XTEST.

```
 browser (client/)                       server process (Lazarus app or console)
 ┌──────────────────┐   HTTP :8080        ┌──────────────────────────────────────┐
 │ index.html       │ ───────────────────▶│ fphttpserver: /, /webdesktop.js,     │
 │ webdesktop.js    │   /api/login →token │ /api/login, /api/config, /api/sessions│
 │ fzstd.js (decomp)│                     │                                      │
 │ <canvas>         │   WebSocket :8081   │ syWebSocket server                   │
 │                  │◀═══════════════════▶│  → TWDSessionManager                 │
 └──────────────────┘ frames ▼  input ▲   │      → TWDSession (one per desktop)  │
                                          │          ├ TWDVirtualDisplay (Xvfb,  │
                                          │          │   dbus, apps, cookie)     │
                                          │          └ TWDCaptureThread (XShm →  │
                                          │              XOR → zstd; XTEST input)│
                                          └──────────────────────────────────────┘
```

## 2. Units

| Unit | Platform | Role |
|---|---|---|
| `webdesktopserver.pas` | portable* | Component: properties, HTTP routes, login rate limit, WebSocket transport (`TWDSyTransport`), housekeeping timer thread, events marshalled to the main thread with `TThread.Queue` |
| `wd_session.pas` | portable* | `TWDSession` + `TWDSessionManager`: policies, resolution modes, connection table, logout, idle timeout |
| `wd_auth.pas` | portable | `TWDCustomAuthenticator`, `TWDUserListAuthenticator`, `TWDTokenStore` |
| `wd_password.pas` | portable | PBKDF2-HMAC-SHA256, Django format |
| `wd_protocol.pas` | portable | Wire format, input message parser (protocol documented in its header) |
| `wd_simd.pas` | portable (x86_64 SysV asm) | XOR / byte-sum / R↔B swap, SSE2 + AVX2 with runtime dispatch; on Win64 the asm is called as `sysv_abi_default` (macro `WD_SYSV`) |
| `wd_zstd.pas` | portable | libzstd bindings (`libzstd.dll` on Windows), reusable `TWDZstdCompressor` |
| `wd_utils.pas` | portable | `RandomHex` (/dev/urandom or BCryptGenRandom), `SecureEquals`, `RemoveTree` (never follows symlinks / reparse points), `SafeFileName` |
| `wd_backend.pas` | portable | Abstract `TWDDesktopHost` / `TWDSessionProcess` / `TWDFrameSource`, backend factory (see WINDOWS_PORT §3) |
| `wd_xdisplay.pas` | **X11/Unix** | `TWDXvfbHost` (alias `TWDVirtualDisplay`): Xvfb, cookie, env isolation, dbus, HOME, RandR control connection, stale cleanup, global X error handler |
| `wd_capture.pas` | portable | `TWDCaptureThread`: pacing, clients, XOR band, zstd, keyframes, cursor/pointer messages |
| `wd_capture_x11.pas` | **X11** | `TWDX11FrameSource`: XShm grab, XFixes cursor, XTEST input, spare-keycode remapping |
| `wd_windesktop.pas` | **Windows** | `TWDWinConsoleHost` / `TWDWinHiddenHost`: CreateProcessW on the session desktop, job object per session, env isolation, runtime dir + stale cleanup |
| `wd_capture_win.pas` | **Windows** | `TWDWinConsoleSource` (BitBlt + SendInput), `TWDWinHiddenSource` (PrintWindow compositor + posted input, see WINDOWS_PORT "M2/M3 — what was done") |
| `wd_winapi.pas` | **Windows** | Win32 declarations for the two above |
| `wd_dxgi.pas` | **Windows** | DXGI Desktop Duplication capture for the console backend (falls back to GDI) |
| `wd_tshost.pas` | **Windows** | `TWDTSHost` (bkWinTerminalServices): a real RDS session per user as their Windows account, programs via the Task Scheduler, logoff/stale cleanup; `TWDTSSource` (PrintWindow of the RDP client, keys as scan codes) — see WINDOWS_PORT "M5" |
| `wd_rdpclient.pas` | **Windows** | `TWDRdpClient`: the mstscax ActiveX control on its own STA thread, hand-written OLE container, cloaked host window |
| `wd_winauth.pas` | portable (stub off Windows) | `TWDWindowsAuthenticator`: login with Windows accounts (`LogonUserW`), fills `SystemUser/SystemDomain/SystemPassword` |
| `wd_xtest.pas`, `wd_xrandr.pas` | **X11** | Minimal bindings |
| `wd_clientfiles.inc` | generated | `client/*` embedded as byte arrays (`tools/gen_client_inc.sh`, uses FPC's `data2inc`) |
| `wd_register.pas` | portable | IDE registration |

\* "portable*" = no OS calls of its own; still publishes the Xvfb-specific
properties (ignored by other backends).

## 3. Threads and locking

- **Main thread**: component activation/deactivation, all syWebSocket events
  (syWebSocket delivers via `TThread.Queue`; console apps must call
  `CheckSynchronize` in a loop), user events (`OnLog`, `OnSessionEvent`).
- **HTTP server thread** (fphttpserver, threaded): `/api/*`. Login hashing
  runs here, outside any lock, gated to `WDPasswordMaxConcurrent` (4).
- **Housekeeper thread**: every 500 ms calls `TWDSessionManager.Housekeep`
  (token purge, dead X server, main app exited → logout, idle timeout).
- **Starter thread** per session: `TWDSession.RunStart` (starting Xvfb can
  take ~1 s; must not block the main thread).
- **Capture thread** per session: owns its own Xlib connection exclusively.
- Lock rules (`wd_session` header): manager `FLock` protects lists;
  sessions are shut down *outside* `FLock`, then removed and freed; capture
  never takes `FLock`.

## 4. Session lifecycle

1. Browser `POST /api/login` (user, password) → authenticator → token
   (random, expiring, stored in `TWDTokenStore`). Per-IP failure limit:
   5 failures → blocked 30 s.
2. Browser opens the WebSocket and sends `a <token> [w h]` as its first
   message. `w h` = desired resolution (URL `?w=&h=` or window client size).
3. `AcquireSessionLocked` picks/creates the session per `SessionPolicy`
   (`spShared`, `spPerUser` — reconnect resumes —, `spPerConnection`),
   respecting `MaxSessions`.
4. New session → starter thread: `TWDVirtualDisplay.Start` then
   `LaunchApp(SessionCommand)` (kept as `FMainApp`) → capture thread starts →
   clients get `{"t":"hello",...}` then a keyframe.
5. Stream: capture thread ticks at `MaxFPS` (default 20) only while clients
   are attached.
6. End: `Housekeep` closes the session when Xvfb dies or the main app exits
   (**logout**: tokens used by the session are revoked, client gets
   `{"t":"bye","logout":true}` and returns to the login screen), or when idle
   for `DisconnectTimeoutSec` (no logout). Admin `CloseSession` also logs out.

### Session isolation (Linux)

`IsolateSessions` (default True):
- environment whitelist (`ENV_KEEP`: PATH, LANG, LANGUAGE, USER, LOGNAME,
  SHELL, TZ, XDG_DATA_DIRS, XDG_CONFIG_DIRS, HOSTNAME, HOME, LC_*), plus
  DISPLAY, XAUTHORITY, XDG_SESSION_TYPE=x11;
- per-session runtime dir `$XDG_RUNTIME_DIR/webdesktop-<serverpid>-<display>`
  (0700) holding the Xauthority, logs and `run/` (= the apps'
  `XDG_RUNTIME_DIR`);
- a private `dbus-daemon --session` (otherwise single-instance apps like
  browsers/Dolphin open their window on *another user's* desktop);
- `HOME` = `UserHomeBase/SafeFileName(user)` created from `/etc/skel`, or
  `TWDUserItem.HomeDir`;
- `WEBDESKTOP_USER`, `WEBDESKTOP_UID`, `WEBDESKTOP_SESSION` exported.
- Everything still runs as the same OS user (`SystemUser` is a TODO).

Session processes run in their own process group (`setsid` in
`OnForkEvent`), so `Stop` kills the whole tree with `kill(-pgid)`.

`CleanupStale` (called at `Activate`): runtime dirs whose owner PID is dead
→ kill processes whose cmdline/environ references the dir → `RemoveTree`.
Needed because a server killed with -9 (or stopped in the debugger) leaves
Xvfb/dbus/apps running.

## 5. Capture and encoding

Per tick (`TWDCaptureThread.Tick`):
1. `CheckGeometry` (XGetGeometry on root) → on size change recreate the XShm
   image and mark every client for a keyframe.
2. `CaptureFrame`: `XShmGetImage` into shared memory, copy to `FCur` (RGBA,
   top-down, stride = width*4), swap R/B if the visual is BGRX.
3. `FDelta := FCur XOR FLast` (`MemXorAuto`), find first/last non-zero row
   (`MemSumAuto`) → the changed **row band**.
4. Band → `WD_MSG_XORDELTA` (zstd), whole frame → `WD_MSG_KEYFRAME` for
   clients that are new or asked (`r`). Cursor shape (XFixes) →
   `WD_MSG_CURSOR` when its serial changes; pointer-only moves →
   `WD_MSG_POINTER`.
5. Swap `FCur`/`FLast`.

The client (`client/webdesktop.js`) keeps the previous RGBA buffer, XORs the
delta into it and `putImageData`s the band.

Steps 3–5 and the client/keyframe logic live in `wd_capture` (portable).
Steps 1–2, the cursor and input are behind `TWDFrameSource`
(`wd_capture_x11` on Linux). This is the seam for the Windows port.

### Input

Client sends X11 **keysyms** (`k <keysym> <0|1>`), X11 button numbers
(`b`, 1/2/3, 4/5 wheel, 8/9 back/forward) and absolute coords (`m x y`).
`KeycodeFor` maps keysym → keycode; keysyms missing from the layout
(accented chars etc.) are temporarily bound to spare empty keycodes
(round-robin, `XChangeKeyboardMapping`). Pressed keys/buttons are tracked
and released when the client leaves (`ikReleaseAll`).

On Windows the browser side stays the same; the server must translate X11
keysyms to VK codes / Unicode (see the port plan).

## 6. Resolution

`ResolutionMode`: `rmFixed`, `rmClientLogin`, `rmClientDynamic` (default).
- Xvfb's RandR can only shrink/grow **up to the size it was started with**,
  so in dynamic mode Xvfb starts at `MaxWidth×MaxHeight` (default
  3840×2160, ~32 MB) and is immediately resized to the requested size.
- RandR modes created by a client are destroyed when that client
  disconnects → `TWDVirtualDisplay` keeps a persistent control connection
  (`FCtlDpy`) used only for `Resize`. (`xrandr --newmode` from a shell
  therefore does not stick; this is why it is done in-process.)
- `WDResizeScreen` (`wd_xrandr`): validate range → reuse/create mode →
  `XRRAddOutputMode` → disable CRTC → `XRRSetScreenSize` (mm at 96 dpi) →
  `XRRSetCrtcConfig`; BadMatch is ignored.
- Client debounces window resize 300 ms and sends `z w h`.
- Limits `WD_MIN_WIDTH/HEIGHT` = 320×200.

## 7. X error handling (important lesson)

The default Xlib error handler **terminates the process** on any X error, and
GDK's (in an LCL GTK2 app) aborts. `wd_xdisplay` installs a chained global
handler on the first connection: errors on our registered connections are
recorded (`WDTakeLastXError(dpy)`), others go to the previous handler. Hence
"activate after `Application.Initialize`" (GTK installs its own first).
Not handled yet: X **IO** errors (an Xvfb that dies mid-call can still kill
the server process) — known TODO.

## 8. Passwords

`wd_password`: PBKDF2-HMAC-SHA256 (RFC 8018), 600 000 iterations
(~330 ms), Django format `pbkdf2_sha256$<iter>$<22-char salt>$<base64 32B>`,
interchangeable with Django/Python `hashlib.pbkdf2_hmac`. Implementation
reuses inner/outer SHA-256 states via record copy (`fpsha256`), so each
iteration costs 2 compressions. Constant-time comparison. Unknown users,
disabled users and invalid stored values all call `WDDummyVerify` so timing
does not reveal anything. **Only this format is accepted** (plain text and
the old `sha256:` format were removed on purpose). `AutoUpgradePasswords`
rehashes on login when `WDPasswordIterations` was raised
(`OnPasswordUpgrade` lets the app persist it).

## 9. Decisions made with the user (do not undo)

- The **external-command session mode** (`SessionCommand`) must remain as an
  option forever ("ele será uma opção que deverá existir").
- Only PBKDF2 hashes are accepted; no plain-text passwords.
- Code comments and README are in **English**; log messages and UI strings
  are still **Portuguese** (translation offered, not requested).
- Don't commit unless the user asks (the user commits themselves).

## 10. Pending design: "graphical app serving windows per session" (option A)

Discussed but not started. Goal: a Lazarus GUI program whose forms appear in
each user's session after login. Conclusion: one LCL process cannot drive
several displays (the widgetset is a per-process singleton; on Windows each
thread belongs to exactly one desktop and LCL has one UI thread), so:

**Option A (recommended, agreed direction):** the server relaunches **its
own executable** inside each session (`ParamStr(0) --webdesktop-session …`).
The `.lpr` checks `WDIsSessionProcess` and creates the per-user forms;
otherwise it is the master that hosts `TWebDesktopServer`.

```pascal
begin
  Application.Initialize;
  if WDIsSessionProcess then
    Application.CreateForm(TMainForm, MainForm)     // uses WDSession.UserName/UserId
  else
    Application.CreateForm(TServerForm, ServerForm); // hosts TWebDesktopServer
  Application.Run;  // in a session: closing the main form = logout
end.
```

Planned API: `SessionMode = (smExternalCommand {today, unchanged},
smSelfProcess)`; unit `wd_sessionapp` (`WDIsSessionProcess`,
`WDSession.UserName/UserId/SessionId/IsAdmin`, optional kiosk form sized to
the session); optional master↔session IPC (`SendToSession`, `Broadcast`,
`OnSessionMessage` / `WDSession.Send`, `OnMessage` on the LCL main thread).
Rejected: B (one process, many displays), C (offscreen rendering = a new
widgetset), D (fork "zygote": later optimisation, Linux only).

Open questions the user has **not answered yet**:
1. Master process: LCL app with an admin form, or a service?
2. Master↔session IPC needed now?
3. Session UI: single kiosk fullscreen form, or several windows with a WM?
4. (Was "is Windows a requirement?" — now answered: **yes**, the port starts.)

## 11. How things were tested on Linux

- `tests/test_simd.pas` (SIMD vs scalar, at -O1/-O2/-O3) and
  `tests/test_password.pas` (RFC vectors, formats, timing, threads).
- `tests/smoke.py`: HTTP + login + WebSocket + hello + keyframe + resize.
- Multi-user: two logins (ana, bruno) in separate browser contexts, checking
  distinct displays, runtime dirs, D-Bus ids, HOMEs, no leaked env vars, and
  that typing in one session does not change the other's pixels.
- Logout on app exit: start `xclock` as the main app, kill it → `bye` with
  `logout:true`, token revoked, other session alive. Use `pgrep -x`
  (not `-f`, it matches the test's own command line).
- Browser checks via headless Chrome (node is not installed on this box).
- Gotcha: after a click, wait a little before typing in tests, or the first
  keystrokes arrive before the focus change.
