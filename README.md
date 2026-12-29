# WebDesktop (Lazarus/FreePascal)

A component that creates **virtual X11 desktops** (Xvfb) at a resolution set on
the component and streams them to the **web browser** (HTTP + WebSocket), with
login and session management — in the spirit of RDP/XRdp, but with a 100% web
client. Unlike GTK Broadway, it works with **any X11 application** (LCL gtk2/qt5,
GTK, Qt, a window manager or a full desktop environment), because it captures
the X server, not the toolkit.

## Requirements

- Runtime: `Xvfb`, `libXtst`, `libXfixes`, `libXrandr`, `libzstd` (Linux x86_64).
- Lazarus packages: `syWebSocket`, `laz_synapse`, `FCL`.
- Windows 10/11 / Server (x86_64): three backends (`Backend` property), see
  [Windows](#windows) below and [`docs/WINDOWS_PORT.md`](docs/WINDOWS_PORT.md).
  Needs `libzstd.dll` (64-bit, from the zstd releases) next to the
  executable or on `PATH`.
  Internals: [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).

## Layout

| File | Role |
|---|---|
| `src/webdesktopserver.pas` | `TWebDesktopServer`: HTTP, WebSocket, login, housekeeping, events |
| `src/wd_session.pas` | sessions and `TWDSessionManager` (policies, idle handling, connections) |
| `src/wd_auth.pas` | `TWDCustomAuthenticator`, `TWDUserListAuthenticator`, tokens |
| `src/wd_password.pas` | slow password hashing (PBKDF2-HMAC-SHA256, Django format) |
| `src/wd_backend.pas` | platform abstraction: desktop host, session processes, frame source; `Backend` factory |
| `src/wd_xdisplay.pas` | Xvfb backend: Xvfb + its own MIT-MAGIC-COOKIE + session processes |
| `src/wd_capture.pas` | capture thread (portable): XOR, changed band, zstd, keyframes, cursor/pointer |
| `src/wd_capture_x11.pas` | X11 frame source: XShm capture, cursor (XFixes), input (XTEST) |
| `src/wd_xrandr.pas` | minimal RandR 1.2 bindings and display resizing |
| `src/wd_windesktop.pas` | Windows hosts: hidden desktop / real desktop, processes in a job object, environment |
| `src/wd_capture_win.pas` | Windows frame sources: window compositor (`PrintWindow`) + posted input; real screen (DXGI or `BitBlt`) + `SendInput` |
| `src/wd_dxgi.pas` | DXGI Desktop Duplication capture (hand-written D3D11/DXGI COM declarations) for the console backend |
| `src/wd_tshost.pas` | Terminal Services backend: host (RDP session as the user's Windows account, programs via the Task Scheduler, logoff, stale cleanup) and frame source |
| `src/wd_rdpclient.pas` | Embedded RDP client: the `mstscax` ActiveX control on its own STA thread (hand-written OLE container) |
| `src/wd_winauth.pas` | `TWDWindowsAuthenticator`: login with Windows accounts (`LogonUserW`) |
| `src/wd_winapi.pas` | Win32 declarations used by the two units above |
| `src/wd_protocol.pas` | protocol v1 (documented in the unit header) |
| `src/wd_ipc.pas` | master ↔ form-process IPC (calls + events, JSON over loopback TCP) |
| `src/wd_sessionapp.pas` | `/screen/<class>`: form registry and `WDSession` for the form process |
| `src/lcl/wd_lclsession.pas` | package `webdesktop_lcl` (LCL): `WDRunSessionForm` |
| `src/wd_simd.pas` | XOR/sum/R↔B swap with SSE2/AVX2 (derived from `cross_simd.pas`) |
| `client/` | web client; embedded via `tools/gen_client_inc.py` → `src/wd_clientfiles.inc` |
| `demo/` | `webdesktopdemo` (LCL) and `webdesktopconsole` (service/console) |
| `tests/test_simd.pas` | checks the SIMD routines against the scalar reference |
| `tests/test_ipc.pas` | IPC unit test (no display) |
| `tests/formtest.py` | `/screen/<class>` end-to-end test |
| `tests/test_password.pas` | PBKDF2 test vectors, hash format, rejected formats, rehash |
| `tests/winapp/` | small LCL app (edit, memo, button, menu with Ctrl shortcut) to check input on Windows |

## Usage

```pascal
Users := TWDUserListAuthenticator.Create(Self);
Users.AddUser('fabio', TWDUserListAuthenticator.HashPassword('secret'), True);

WD := TWebDesktopServer.Create(Self);
WD.Authenticator  := Users;
WD.Width := 1366;  WD.Height := 768;
WD.SessionCommand := 'xfwm4 & exec /opt/myapp/myapp';
WD.SessionPolicy  := spPerUser;   // spShared | spPerUser | spPerConnection
WD.Active := True;                // http://host:8080/
```

In **console/service** applications, call `CheckSynchronize` in a loop
(syWebSocket delivers events via `TThread.Queue`) — see
`demo/webdesktopconsole.lpr` (it stops cleanly on SIGINT/SIGTERM on Linux and
on Ctrl+C / console close on Windows). Always activate/deactivate from the main thread
(and, in LCL apps, after `Application.Initialize`).

After editing `client/`, run `tools/gen_client_inc.py` (or set `ClientDir` to
serve the files from disk during development). On Windows run it from Git
Bash, passing FPC's `data2inc.exe` as the argument.

## Forms of the application (`/screen/<class>`)

An **LCL application** that hosts the server can also publish some of its own
forms: `http://host:8080/screen/TFormOrders` opens, after login, a session of
its own showing only that form (borderless, filling the browser window).
Service/console servers publish only external applications.

```pascal
// form unit: only registered classes can be opened (others are 404)
initialization
  WDRegisterSessionForm(TFormOrders);          // uses wd_sessionapp

// .lpr (package webdesktop_lcl)
Application.Initialize;
if not WDRunSessionForm then                    // started by the server for /screen/...?
  Application.CreateForm(TFormMain, FormMain);  // no: this is the server
Application.Run;
```

The form runs **in another process** (the server starts its own executable
inside the session), so it doesn't share variables or objects with the
server's forms. To use data in the server's memory, use the IPC:

```pascal
// server: handlers run on the main thread
WD.RegisterMethod('orders.list', @RpcList);
  // function RpcList(const AContext: TWDIpcContext; AParams: TJSONData): TJSONData;
  // AContext: SessionId, UserName, UserId, FormClass, IsAdmin
WD.Broadcast('orders.changed');                   // or SendToSession(SessionId, ...)

// form
J := WDSession.Call('orders.list');           // the result is yours to free
WDSession.OnEvent := @SessionEvent;              // events from the server
```

Closing the form ends the session (logout). Dialogs and other forms it opens
appear in the same session: place them over the main form
(`Position := poMainFormCenter`), as there is no window manager to move them.
See `demo/uorders.pas` and `docs/ARCHITECTURE.md` §10.

### Debugging the form processes

Each `/screen/<class>` form runs in a process of its own, so the debugger of
the master doesn't stop in it. With `DebugSessions := dsAdmins` (or
`dsAll`) the form process waits for a debugger before creating anything
(up to `DebugWaitSeconds`, default 120) and the server log shows its pid:

```
DEPURACAO: sessao b2ef... (TFormOrders, usuario admin): processo 3973806 aguardando o depurador ...
```

Open the project in a second Lazarus window, set the breakpoints and use
*Run > Attach to program* with that pid (or `gdb -p <pid>`). On Linux the
process allows any debugger of the same user to attach (`PR_SET_PTRACER`),
which `kernel.yama.ptrace_scope = 1` would otherwise refuse. The demos turn
it on with `WD_DEBUG_SESSIONS=admins|all`. Keep `dsNone` in production.

## Languages of the web client

The page follows the browser's language (`navigator.languages`; `?lang=pt`
forces one). It ships English and Portuguese; any other language gets
English. To add one, add a table to `I18N` in `client/webdesktop.js` and run
`python tools/gen_client_inc.py`.

Messages from the server (login errors, session refused, session ended) carry
a code that the client translates, plus the text in English, which is shown
when the client doesn't know the code:

```
{"t":"bye","code":"app_exited","args":["0"],"reason":"The program ended (exit code 0)","logout":true}
```

`CloseSession(Id, 'text')` sends your text as is (no code); with no text the
client shows its own "Session closed". Details that come from the backends
(why a session failed to start, e.g. "Timed out waiting for the virtual X
server") are in English and not translated by the client; operating system
messages inside them (SysErrorMessage, X server output) come in the system's
language. The server log stays in Portuguese.

The browser's language also reaches the session programs as
`WEBDESKTOP_LANG` (e.g. `pt-BR`, unset if unknown); in an exported form,
`WDSession.Language` returns it, e.g. to choose the `.po` of
`LCLTranslator`.

## Resolution

`ResolutionMode` decides who chooses the desktop resolution:

| Mode | Behavior |
|---|---|
| `rmClientDynamic` (default) | The browser reports it at login and the desktop **follows the window as it is resized** (RandR, 300 ms debounce). Entering fullscreen resizes too. |
| `rmClientLogin` | The browser reports it at login; it stays fixed afterwards. |
| `rmFixed` | The server's `Width`/`Height`. |

The browser sends `?w=1366&h=768` (or `?width=&height=`) from the URL — which
also pins the resolution for that tab — or, without them, the size of the
window's visible area (`clientWidth`/`clientHeight`, in CSS pixels). A
`Width`/`Height` set for the user (`TWDUserItem`/`TWDAuthInfo`) always pins it.
Reconnecting to an existing session adjusts it to the new window's size.

Limits: `MaxWidth`×`MaxHeight` (default 3840×2160) and a minimum of 320×200. In
dynamic mode Xvfb allocates the framebuffer at the maximum size (~32 MB per
session at 3840×2160); lower `MaxWidth`/`MaxHeight` if memory matters. Open
windows don't resize by themselves (as on a real monitor); maximized windows
follow if there is a window manager.

## Multiple users and session isolation

With `SessionPolicy = spPerUser` each user gets their own Xvfb (reconnecting
resumes the same desktop). To try it, register several users (in the LCL demo,
one per line as `user:password[:uid][:admin]`; in the console demo,
`WD_USERS="ana:1:1001,bruno:2:1002"`) and sign in with each one in a different
tab/private window — the token is kept in `sessionStorage`, which is per tab.

What each session gets of its own:

| Resource | How |
|---|---|
| Screen, keyboard, mouse, X clipboard | Its own Xvfb and MIT-MAGIC cookie |
| Environment | `IsolateSessions` (default `True`): only the server's `PATH`, `LANG`, `LC_*`, `USER`, `SHELL`…; no `SSH_AUTH_SOCK`, `DBUS_*`, `SESSION_MANAGER`, `WAYLAND_DISPLAY` |
| `XDG_RUNTIME_DIR` | `<session runtime>/run` (0700), deleted when the session ends |
| Session D-Bus | Its own `dbus-daemon`: "single instance" apps (browsers, Dolphin, Nautilus…) don't open windows on another user's desktop |
| `HOME` | `UserHomeBase/<user>` (created from `/etc/skel`) or `TWDUserItem.HomeDir`; empty = the process's real HOME |
| Web user identity | `WEBDESKTOP_USER` (login), `WEBDESKTOP_UID` (`TWDAuthInfo.UserId` / `TWDUserItem.UserId`; empty = login), `WEBDESKTOP_SESSION` |

Limitation: all processes still run as the **same OS user** — a user who opens
a terminal can read the other users' files. Permission isolation requires
running the session as a different OS user (`SystemUser`; done only by the
Windows Terminal Services backend, TODO elsewhere).

**Program exit = logout.** With `CloseSessionOnAppExit` (default `True`), when
the main program (`SessionCommand`) exits, the whole session is shut down (the
window manager and any apps opened later die with it), the token used is
revoked and the browser returns to the login screen. Only the main program
counts: apps started via `LaunchInSession` don't keep the session alive.
Closing via `CloseSession` (admin) also logs out; an expired idle session does
not.

If the server process dies without deactivating (kill -9, crash, "stop" in the
debugger), the next `Activate` terminates the orphaned Xvfb/dbus/app processes
and deletes their runtime directories.

## User/session management (extension points)

- **Authentication**: override `TWDCustomAuthenticator.DoAuthenticate` (PAM,
  LDAP, database…) or use `OnAuthenticate`. For passwords kept in your own
  store, use `WDHashPassword`/`WDVerifyPassword` from `wd_password`. `TWDAuthInfo` carries per-user
  settings (resolution, command, admin, user id, home).
- **SSO/external login**: `IssueToken(Info)` issues a token without a password.
- **Admin**: `GET /api/sessions` and `POST /api/sessions/close` (token of an
  `IsAdmin` user); in code: `Sessions`, `CloseSession`, `LaunchInSession`.
- **Extra routes**: `OnHTTPRequest`.
- **Forms of the application**: `/screen/<class>` + `RegisterMethod`,
  `SendToSession`, `Broadcast` (see above).
- **Prepared (TODO)**: `TWDAuthInfo.SystemUser` (run the session as another OS
  user), `TWDConnection.CanControl` (view-only), `WD_MSG_POINTER` (remote
  pointer for spectators).

## Security

**Passwords** are stored as slow salted hashes: PBKDF2-HMAC-SHA256 with
600,000 iterations (OWASP recommendation, ~300 ms per check), in the Django
format `pbkdf2_sha256$<iterations>$<salt>$<hash>` — hashes can be shared with
Django/Python. Generate them with `TWDUserListAuthenticator.HashPassword` or
`echo 'password' | demo/webdesktopconsole --hash`. Details:

- the hash runs outside any lock and at most 4 at a time
  (`WDPasswordMaxConcurrent`), so a burst of logins can't take all the CPU;
- an unknown user costs the same time as a wrong password (no user-name
  enumeration by timing);
- only this format is accepted: plain-text passwords (or other hash formats)
  in `TWDUserItem.Password` never match;
- if you raise `WDPasswordIterations`, older hashes keep working and, with
  `AutoUpgradePasswords` (default), are replaced by a stronger hash on the
  next login; `OnPasswordUpgrade` lets you persist it.

Also: per-IP login attempt limit, random tokens with expiry, Xvfb with
`-nolisten tcp` and its own cookie. **There is no TLS**: on a network, publish
it behind an HTTPS/WSS reverse proxy and set `WebSocketURL`
(e.g. `wss://host/wd-ws`).

## Windows

`Backend` chooses how sessions are made (`bkAuto` = `bkWinHiddenDesktop` on
Windows, `bkXvfb` on Linux):

| Backend | What it does | Limits |
|---|---|---|
| `bkWinHiddenDesktop` (default) | One hidden desktop (`CreateDesktop`) per session, in the server's window station. The image is composed window by window with `PrintWindow`; input is posted to the windows as messages. Resolution free (follows the browser like on Linux). | See below. |
| `bkWinConsole` | Streams the **real** desktop of the logged-in user (all monitors, `SendInput`). Captured with DXGI Desktop Duplication (only what changed is copied; falls back to GDI `BitBlt` where DXGI is unavailable; `WEBDESKTOP_CAPTURE=gdi` forces GDI). Full fidelity. | Only **one** session (use `SessionPolicy = spShared`; a second session is refused). Resolution = the monitors. No UAC/lock screen. Elevated windows ignore input unless the server is elevated. |
| `bkWinTerminalServices` | One **real Windows session per user** (Remote Desktop Services), logged on with the user's **own Windows account** through an RDP client embedded in the server (the `mstscax` ActiveX control, no external program). Real desktop, permissions and profile; resolution follows the browser. See [Terminal Services](#terminal-services-bkwinterminalservices). | Needs the Windows password at login (`TWDWindowsAuthenticator`), Remote Desktop enabled, and a server running elevated to start `SessionCommand`. Windows Server without the RD Session Host role: 2 sessions at once (counting the console). |

`SessionCommand` runs **without a shell** (`CreateProcessW`); for shell syntax
use `cmd.exe /c ...`. On Windows 11 `cmd.exe` opens in Windows Terminal,
which doesn't work on a hidden desktop: use `conhost.exe cmd.exe`. Every
process of a session runs in a job object: ending the session (or the server
dying, even killed from Task Manager) terminates all of them. On a normal
stop the windows first get `WM_CLOSE` (2 s) before the job is terminated.

Isolation (`IsolateSessions`): environment whitelist (`SystemRoot`, `PATH`,
`ProgramFiles`… — nothing else from the server), `TEMP`/`TMP` per session;
with a home directory, `USERPROFILE`, `APPDATA`, `LOCALAPPDATA`,
`HOMEDRIVE`/`HOMEPATH` point into it. Programs that ask the shell for known
folders ignore those variables. Also exported: `WEBDESKTOP_DESKTOP`,
`WEBDESKTOP_WIDTH`, `WEBDESKTOP_HEIGHT`. As on Linux, everything runs as the
same OS user. Clipboard and global atoms are shared by all desktops.

Hidden desktop limits (it is not a real screen):
- Capture per window: the content comes from the window's DWM surface
  (`DwmGetDxSharedSurface`, < 1 ms), the Windows 10/11 frame from
  `PrintWindow(PW_RENDERFULLCONTENT)` only when it may have changed.
  Windows with DirectComposition content (WinUI/XAML islands, e.g. the
  Windows 11 Notepad tabs) and windows without that surface are printed
  through DWM every frame: correct, but tens of ms per window without a GPU.
  `WEBDESKTOP_CAPTURE=printwindow` forces the slow way for every window.
  `DwmGetDxSharedSurface` is undocumented: if a Windows update removes it,
  the capture falls back to `PrintWindow` by itself.
- Packaged apps are started by Windows' activation service, not by the
  session: they **escape the session's job object** and keep running after
  logout (on a desktop that no longer exists). Avoid them in sessions, or
  close them from the app.
- Packaged apps (Windows 11 Notepad, Calculator...): their launcher
  (`notepad.exe`) hands over to the real app and exits at once, so as
  `SessionCommand` it ends the session (logout); start them from a shell
  or another program of the session. They keep their state in the real
  user profile (they ignore the session's `LOCALAPPDATA`): every session
  sees, e.g., the same restored Notepad tabs.
- There is no taskbar or explorer: windows can't be minimized (the button
  is ignored). Maximized windows are fitted to the browser's size.
- Tested with an LCL app (`tests/winapp`) and `conhost.exe cmd.exe`: window
  move/resize by the title bar/borders, close/maximize/restore buttons and
  title bar double click, clicks, double clicks, wheel, typing (accents,
  `€`, AltGr), Ctrl shortcuts, menus (menu bar, context menus — mouse clicks
  on menus are replayed as keys — and from the keyboard), modal dialogs,
  scroll bars (thumb drag, page clicks, arrows with auto-repeat — tracked
  by the server, since Windows' own tracking loop reads the real mouse),
  drag & drop inside an LCL program (LCL drag manager).
  Not working: OLE drag & drop between **different** programs (files, text
  from one app to another): `DoDragDrop` reads the cursor position and the
  physical button state, and `GetCursorPos` fails on a hidden desktop (no
  desktop but the input one has a cursor). Hover effects that rely on
  `TrackMouseEvent` don't fire either.
- The technique (hidden desktop + `PrintWindow` + posted input) is also
  used by "hidden VNC" malware: antivirus/EDR products may flag it.
  Sign the executables.

The server should run as a normal program of a logged-in user (for a
machine without anyone logged in: autologon). As a Windows service
(session 0) it is untested.

### Terminal Services (`bkWinTerminalServices`)

Each web user gets a real Windows session (like an RDP user), as their own
Windows account — real isolation, unlike the other Windows backends:

```pascal
WinUsers := TWDWindowsAuthenticator.Create(Self);   // unit wd_winauth
WinUsers.AllowedGroup := 'Remote Desktop Users';    // optional
WD.Authenticator := WinUsers;
WD.Backend := bkWinTerminalServices;
WD.SessionCommand := '';            // '' = the user's full Windows desktop
WD.Active := True;
```

Console demo: `WD_BACKEND=win-ts WD_AUTH=windows webdesktopconsole`
(`WD_AUTH_GROUP`, `WD_RDP_SERVER`, `WD_RDP_LOGOFF=0`).

- **Login**: `TWDWindowsAuthenticator` checks user/password with Windows
  (`user`, `DOMAIN\user` or `user@domain`; `DefaultDomain`). The web user
  name becomes the account's canonical name, `UserId` its SID, `IsAdmin`
  = member of `AdminGroup` (default `Administrators`). The password is kept
  only in memory, in the login token, to log the RDP session on (also
  after an idle session was closed); it is wiped when the token goes away.
- **Machine setup**: Remote Desktop enabled (`fDenyTSConnections=0`), the
  users allowed to log on remotely (Administrators or Remote Desktop
  Users). The server connects to `RdpServer` (default `127.0.0.2`: this
  machine; `127.0.0.1` is refused by the RDP client) with NLA; certificate
  warnings are skipped.
- **Program**: without `SessionCommand` the user gets the whole Windows
  desktop; signing out of Windows ends the web session (logout). With a
  `SessionCommand`, it is started inside the user's session through the
  Task Scheduler (`schtasks`, interactive token) — Windows Server without
  the RD Session Host role ignores the RDP "initial program" — and, as on
  the other backends, when it exits the session ends (logout). This needs
  the server to run **elevated** (Administrator) and a local `RdpServer`.
  The explorer shell runs too. `LaunchInSession` works the same way.
  `WEBDESKTOP_*` variables, `IsolateSessions` and `HomeDir` don't apply
  (real Windows profile).
- **End**: the Windows session is logged off (`RdpLogoffOnClose`, default
  `True`) or only disconnected (the user's next login resumes it). If the
  server dies, the next `Activate` logs off the sessions it left.
- **Resolution**: follows the browser (display control channel; the width
  is rounded to even, 200..8192).
- **Keyboard**: keys are sent as scan codes and the session uses the
  server's keyboard layout; characters are mapped to that layout (Shift and
  AltGr are added/removed as needed). Characters that layout can't type
  (e.g. `ç` on a US layout) are dropped and logged: the RDP control has no
  Unicode input.
- **Limits**: one Windows session per Windows account (two web sessions
  of the same account share it). Without the RD Session Host role (and its
  licences) Windows Server allows 2 sessions at once, counting the console:
  a login over the limit fails with a clear message. No clipboard, audio or
  drive redirection (turned off). Mouse clicks while only a modifier is
  held (Shift+click, Ctrl+click) are not verified.

## Performance diagnostics

Set the environment variable `WEBDESKTOP_STATS=<seconds>` in the server
process: every capture thread then logs ticks/s, frames with changes/s, the
average time of each stage (grab, XOR, zstd, send) and KB/s. Measured in a
VirtualBox VM (Windows 11, no 3D acceleration), hidden desktop 1280x720:
grab ~5 ms per frame with an LCL app or conhost (was ~40 ms printing
every window through DWM), ~50 ms with the Windows 11 Notepad open (DWM
every frame, see above), everything else < 1 ms per frame; input to screen
~26 ms on average at 20 fps. Console backend, 1920x966: grab ~3.3 ms
with DXGI against ~37 ms with GDI. In Edge on the same VM the client
spends ~6 ms per frame while a window is dragged and ~11 ms per full
keyframe. `MaxFPS` (default 20) sets the input
to screen delay: ~45 ms on average at 20 fps, ~33 ms at 60 fps, at the cost
of capturing every tick even when nothing changes (~9 ms of CPU per tick
per session in that VM). The console demo takes `WD_FPS`.

## Known limitations

- syWebSocket: separate port from HTTP, binds without `SO_REUSEADDR`
  (on Linux, re-activating right after use may fail for ~60 s — `Activate`
  detects it and reports it; the fix is `FSock.EnableReuse(True)` before
  `Bind` in `TsyWebSocketServer.Execute`, Linux only: on Windows
  `SO_REUSEADDR` would allow another process to bind the same port), blocking sends (a slow client delays the
  others in the same session), input goes through the main thread.
- Delta by whole row band (no tiles); no audio or clipboard yet.
