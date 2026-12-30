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
| `wd_clientfiles.inc` | generated | `client/*` embedded as byte arrays (`tools/gen_client_inc.py`, uses FPC's `data2inc`) |
| `wd_ipc.pas` | portable | Master↔form-process IPC (§10) |
| `wd_sessionapp.pas` | portable | `/screen/<class>` form registry, `WDSession` for the form process (§10) |
| `lcl/wd_lclsession.pas` | portable (LCL, package `webdesktop_lcl`) | `WDRunSessionForm` (§10) |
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

Linux: the same hook sets `PR_SET_PDEATHSIG` (SIGTERM), so when the server
dies without `Stop` (SIGTERM, -9, a crash) the kernel ends the Xvfb, the
dbus-daemon and the session programs it started. The signal follows the
*thread* that forked, not the process: sessions start in a short-lived
`TWDStarterThread` and apps are launched from HTTP threads, so every fork
goes through `SpawnProcess`, which runs `TProcess.Execute` in one spawner
thread that lives until the unit is finalized. A child whose server died
before the `prctl` exits at once (its parent PID is no longer the server's).
Grandchildren (e.g. a window manager started with `&` by the session
command) don't get the signal; X clients normally exit when their X server
goes, and the next `CleanupStale` catches the rest (not verified with a
desktop session).

`CleanupStale` (called at `Activate`): runtime dirs whose owner PID is dead
→ kill processes whose cmdline/environ references the dir → `RemoveTree`.
On Linux the processes are already gone (above) and it only removes the
dirs; elsewhere (BSD, no `PDEATHSIG`) it still ends the leftovers of a
server killed with -9 (or stopped in the debugger).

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
- Forms of the app: only an **LCL master** exports them, at the endpoint
  **`/screen/<class>`** (no public CLI option), one form per session in its
  own process, with master↔form IPC; dialogs are placed by the developer
  (§10).

## 10. Forms of the application itself: `/screen/<class>` (option A) — DONE on Linux (2026-12-07)

Goal: an LCL application that hosts `TWebDesktopServer` can also export some
of **its own forms**; each one is opened at `http://host/screen/<ClassName>`
and runs in a session of its own. One LCL process cannot drive several
displays (the widgetset is a per-process singleton; on Windows a window never
moves to another session/desktop), so the form is created by **the master's
own executable started inside that session**. Rejected alternatives: B (one
process, many displays), C (offscreen rendering = a new widgetset), master's
forms captured window by window (input/focus, modals and the single UI thread
would be shared by all users), D (fork "zygote": maybe later, Linux only).

Decisions made with the user (2026-12-07):

| Master process | What a session can run |
|---|---|
| **Service / console** (no LCL, e.g. `webdesktopconsole`) | Only external applications (`SessionCommand`, `LaunchInSession`). `/screen/...` is 404 (no forms registered, IPC not started). |
| **LCL application** | External applications **and** the registered forms (`/screen/<class>`). |

- No public command-line option: the URL selects the form; the class name,
  IPC address and secret reach the child through its environment (internal).
- One form per session, kiosk style: borderless, at (0,0), covering the
  session and following the browser window (`$size` event). Dialogs/other
  forms it opens appear in the same session; **the developer** places them
  over the first form (`poMainFormCenter`…) — there is no window manager.
- The form runs in another process, so it reaches the master's memory
  through the IPC (required by the user in the first version).
- Closing the form = the process exits = session closed with logout (same
  rule as `CloseSessionOnAppExit`). If the link to the master drops (session
  closed, master died), the form process terminates itself.

### Pieces

| Unit | Package | Role |
|---|---|---|
| `wd_ipc.pas` | webdesktop | `TWDIpcServer` (master) / `TWDIpcClient` (child): loopback TCP, framing = u32 LE length + JSON object (format in the unit header) |
| `wd_sessionapp.pas` | webdesktop | Form registry (`WDRegisterSessionForm`, `WDFindSessionForm`), `WDIsSessionProcess`, `WDSession` (the child's view: `Call`, `OnEvent`, `OnResize`, `OnDisconnect`, `UserName/UserId/SessionId/FormClassName`, `Width/Height`) |
| `src/lcl/wd_lclsession.pas` | **webdesktop_lcl** (requires LCL) | `WDRunSessionForm`: in the child, connects, creates the form as main form, kiosk sizing, `Application.Terminate` on disconnect |

The core package stays LCL-free (console/service masters don't link LCL).

```pascal
// .lpr of the LCL master
Application.Initialize;
if not WDRunSessionForm then                  // True in a /screen/<class> child
  Application.CreateForm(TFormMain, FormMain);
Application.Run;

// form unit
initialization
  WDRegisterSessionForm(TFormOrders);         // both roles: registry = allow-list

// master: handlers run on the MAIN thread (Synchronize) -> may touch its data
WD.RegisterMethod('orders.list', @RpcList);   // function(const Ctx: TWDIpcContext; P: TJSONData): TJSONData
WD.SendToSession(SessionId, 'orders.changed', Data); // Data is freed
WD.Broadcast('orders.changed');

// child (the exported form)
J := WDSession.Call('orders.list');          // result owned by caller; raises EWDRemoteError
WDSession.OnEvent := @SessionEvent;              // main thread
```

### Flow
1. `GET /screen/<class>`: registered class + IPC running → the client page with
   `<base href="../">` (relative URLs keep working, also behind a proxy
   prefix); else 404.
2. The client sends `a <token> <w> <h> <class>`. `AcquireSessionLocked`
   rejects unknown classes and matches existing sessions by
   (policy, user, **class**): a form never shares a session with a desktop
   session or another form.
3. `TWDSession.Create` registers an IPC peer (session id, user, class,
   random 24-byte key) and puts `WEBDESKTOP_FORM / _IPC / _IPC_KEY / _WIDTH /
   _HEIGHT` in the host's `ExtraEnv`; the command is `exec '<ParamStr(0)>'`
   (Windows: `"<ParamStr(0)>"`).
4. Child: `WDRunSessionForm` → `WDSession.Connect` (hello with session +
   key; master answers `welcome` with the current size) → form created.
5. Resize (`z`) → `Ipc.SetPeerSize` → `$size` event → form `SetBounds`.
6. `Shutdown` → `Ipc.RemovePeer` (closes the connection) → host Stop.

### IPC details / limits
- One connection per session; wrong key / unknown session / duplicate →
  refused. Calls from one child are serialized; handler exceptions return
  only the message; unknown method → error; frame limit 16 MB; default call
  timeout 30 s (blocks the calling thread — the child's UI while waiting).
- Reader loops must use `CanReadEx` (synapse buffers frames internally;
  `CanRead` alone left frames stuck — found by `tests/test_ipc.pas`).
- `TWDIpcServer.Stop` (on Deactivate, after `CloseAll`) pumps
  `CheckSynchronize` while connection threads finish (one may be inside
  `Synchronize`).
- The key is in the child's environment: other processes of the **same OS
  user** can read it (`/proc/<pid>/environ`) — same limitation as the rest
  of the isolation (see "Session isolation").
- Identity: the `welcome` carries `user`/`uid` of the peer (the user the
  master authenticated). `WDSession.UserName/UserId` return them once
  connected, with `WDSession.IdentityVerified = True`; before that, or with
  an older master, they fall back to `WEBDESKTOP_USER/_UID` of the
  environment with `IdentityVerified = False`. Only a verified identity may
  be used to log the user into the application without a password.
- Open (not needed yet): calls from the master to the child; IPC for
  external-command sessions; per-user permission per class (today: any
  logged-in user may open any registered class — check in the
  authenticator/`OnHTTPRequest` if needed).

### PLC connections of the form processes (PascalSCADA)

Every `/screen/<class>` process creates the drivers of its forms, and open
handles cannot be shared across processes, so without care each session would
open its own connection to every PLC. PascalSCADA solves it with **driver
redundancy** (2026-12-09, `docs/site/en/driver-redundancy.md` in PascalSCADA):
the drivers of the same group elect one master per machine and the others
follow it — tags get the master's values, writes go through it, the follower's
port never opens the device. Nothing changes in lazWebDesktop; the
application:

- sets `Redundancy.Mode = rmAuto` on its drivers;
- in the `.lpr`, before creating any form, makes the session processes pure
  followers (they die on logout, so they must never own the connection):

  ```pascal
  Application.Initialize;
  if WDIsSessionProcess then
    RedundancyModeOverride:=rmFollowerOnly;   // unit redundancytypes
  if not WDRunSessionForm then
    Application.CreateForm(TFormMain, FormMain);
  ```

The master process owns the connections. The same OS user is assumed today
(see "Session isolation"); if sessions ever run as other users, give the
drivers a `Redundancy.SharedSecret`. On Windows the election mutex is per
logon session (`Local\`), but followers connect through the global pipe, so
followers in other sessions work. Per-user write permission is still the HMI's
user management, not the redundancy.

Working example: `demo_scada/` (`webdesktopscada`). A data module (`udmplc`)
holds the S7CommPlus port, driver and tags and is created by every process,
before `WDRunSessionForm`; the master shows the tag and the driver state, and
`/screen/TFormPLCValues` only shows tag values. `WD_DEMO_PLC=host[:port]` points it
at another PLC. Checked 2026-12-09 with a fake PLC (no S7 answer) on
127.0.0.1: two sessions (ana, bruno) open the form as followers, every PLC
connection in 15 s came from the master process, and the sessions exit by
themselves a few seconds after the master is killed.

## 10a. Debugging the form processes (2026-12-18)

The Lazarus debugger follows one process only, so a form process is
debugged by attaching a second IDE window. `TWebDesktopServer.DebugSessions`
(dsNone/dsAdmins/dsAll) + `DebugWaitSeconds`: the session gets
`WEBDESKTOP_DEBUG_WAIT=<s>`; the initialization of `wd_sessionapp` (before
any form or data module) calls `WDWaitForDebugger`: Linux
`prctl(PR_SET_PTRACER, ANY)` (Yama ptrace_scope 1 lets only the parent, the
master, attach) and polls `TracerPid` in /proc/self/status; Windows polls
`IsDebuggerPresent`; then it goes on (also on timeout). The master logs
"DEPURACAO: ... processo <pid>" (`TWDSessionProcess.ProcessId`). Tested on
Linux with `gdb -p` (not the parent) stopping at a breakpoint in
`TFormOrders.FormCreate`. Rejected alternative: creating the first admin
form inside the master (needs LCL gtk2 on a second X display; dialogs,
hints and popups would go to the master's display).

## 10b. Client languages (2026-12-09)

- The client (`client/webdesktop.js`, table `I18N`, en + pt) picks the
  language from `?lang=` or `navigator.languages`, fills the elements marked
  `data-i18n` / `data-i18n-title` in `index.html`, and falls back to English.
- Server → browser messages carry `code` + `args` (placeholders `{0}`, `{1}`)
  and the English text (`msg` / `reason`; HTTP API: `{"error","code"}`). The
  codes and English texts are the table `ReasonTexts` in `wd_protocol.pas`;
  the client has the same keys. User's rule: **a message whose language the
  server doesn't know goes in English** (the client shows that text when it
  doesn't know the code). `TWDReason` / `WDReason` / `WDCustomReason`;
  `TWDSession.Shutdown` takes a `TWDReason`.
- Backend error details (`LastError` of the hosts, the RDP client and
  RandR; the arg of `start_failed`, also the session `DisplayName`) are in
  **English** (2026-12-14) and are not translated by the client. OS texts
  inside them (SysErrorMessage, Xvfb stderr) come in the system language.
  Log-only texts (DXGI, capture, orphan cleanup) and the server log stay in
  Portuguese.
- The client sends its language in `a <token> <w> <h> <form|-> <lang>`; the
  session gets `WEBDESKTOP_LANG` (`WD_ENV_LANG`, `WDSession.Language`). Old
  clients (`a <token> w h [form]`) still work.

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
- `tests/test_ipc.pas` (wd_ipc alone, no display): handshake, calls on the
  main thread, errors, events, Stop/RemovePeer with a connected client.
  Build: `fpc -Fusrc -Fu<laz_synapse source dir> tests/test_ipc.pas`.
- `tests/formtest.py` (/screen/<class> end to end, saves PNG screenshots):
  run the LCL demo as master on its own display —
  `Xvfb :150 &`, `DISPLAY=:150 WD_AUTOSTART=1 WD_HTTP=18380 WD_WSPORT=18381
  demo/webdesktopdemo`, then `WD_HTTP=18380 WD_WSPORT=18381 python3
  tests/formtest.py <outdir>`. Checks 404s, separate sessions for ana and
  bruno, an order typed by ana reaching bruno's form via the master's
  memory + broadcast, resize, "Fechar" = logout. Killing the master: the
  form processes exit by themselves (IPC lost) and the next Activate cleans
  the orphaned Xvfb.
