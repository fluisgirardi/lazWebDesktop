# Windows port — plan and handoff

Status: **M0 (backend abstraction) done and tested on Linux; M1 (portable
core on Win64) and M2/M3 (Windows backends) done and tested in the Windows
VM on 2026-11-30; M5 (Terminal Services backend) done on Windows Server
2022 on 2026-12-02; M4 to do** (plan written 2026-11-29 on the Linux box;
base commit `272e971`). This document is the brief for whoever continues the work inside
a Windows VM. Read `docs/ARCHITECTURE.md` first: it explains how the Linux
version works and which decisions must not be undone.

Goal (from the user): make WebDesktop work on Windows, i.e. a Lazarus/FPC
server on Windows that serves per-user desktops to the browser, with the same
web client, protocol, login, session policies and logout semantics.

---

## 1. The core problem: Windows has no Xvfb

On Linux each session is an Xvfb: a full, always-rendered, independent screen
created on demand, with its own input, clipboard and size. Windows has
nothing equivalent outside Windows Server/RDS. The options (analysed with the
user earlier; the user specifically asked about `CreateDesktop`):

| Option | What it gives | Limits |
|---|---|---|
| **Real interactive desktop** ("console backend") | Capture the logged-in user's real screen (GDI `BitBlt` or DXGI Desktop Duplication), inject with `SendInput`. Full fidelity. | **One** session only (everyone shares the one real screen, like VNC). Resolution = the monitor. Can't see UAC/secure desktop. |
| **Hidden desktops** (`CreateDesktop` in `WinSta0`) | One desktop object per web session; apps are started on it (`STARTUPINFO.lpDesktop`). Windows on different desktops can't message each other, hooks are per desktop. Works on Windows 10/11 (no Server needed). | Not composed by DWM: screen `BitBlt` is **black**; the image must be **composited window by window with `PrintWindow`**. `SendInput` only reaches the *input* desktop: input must be **posted as window messages** (`WM_MOUSEMOVE`, `WM_KEYDOWN`, `WM_CHAR`…) → focus, `GetKeyState`, mouse capture, drag, menus and non-client actions don't behave like real input. All desktops share the session's monitor size, clipboard and atom table. GPU content (DirectX, Chromium, WinUI/UWP apps) often captures black. EDR/antivirus may flag it ("hidden VNC" malware pattern). |
| **RDS sessions** (Windows Server + RDS CALs) | Real sessions: own DWM, `SendInput`, resolution, clipboard. The faithful Xvfb equivalent. | Server SKU + licences; a session needs a real logon (loopback RDP); needs an agent process inside each session + IPC to the master. Large. Win10/11 allow one interactive session (RDP Wrapper violates the licence — don't). |
| One LCL process drawing for many users (options B/C) | — | Rejected on any OS: LCL has one UI thread and on Windows a thread belongs to exactly one desktop; shared `ShowModal`, `Screen`, `Clipboard`, globals; one crash kills everybody. |

**Plan:** build a backend abstraction, then implement **console backend first**
(fast end-to-end validation of the pipeline on Windows, useful on its own),
then **hidden-desktop backend** (multi-session on Win10/11, the real goal),
keeping RDS as a future backend. Option A ("self-process" session mode, see
ARCHITECTURE §10) fits all of them: the session process is just another app
launched into the session's desktop.

---

## 2. Portability inventory (what breaks on Windows)

Verified by reading the code at `272e971`:

| File | Issue on Windows | Fix |
|---|---|---|
| `src/wd_simd.pas` | **All x86_64 asm (`MemXor_SSE2/AVX2`, `MemSum_SSE2/AVX2`, `SwapRB_SetA_SSE2/AVX2`) hardcodes the System V ABI**: params in `rdi, rsi, rdx`. Win64 passes `rcx, rdx, r8, r9`; also `rsi`, `rdi` and `xmm6–xmm15` are callee-saved on Win64 and these routines clobber `xmm5–xmm7` and `rsi/rdi`. As-is it **crashes or corrupts memory** on Win64. Also `{$linklib c}` + `memcpy external 'c'`. | Preferred: mark those routines (and the procedural types `TMemXorProc`/`TMemSumProc` used to dispatch them) with FPC's **`sysv_abi_default`** calling convention under `{$IFDEF WIN64}` — the compiler then calls them SysV-style and saves what Win64 needs. Verify with `tests/test_simd.pas` at -O1/-O2/-O3. Fallback: a `{$IFDEF WIN64}` prologue/epilogue in each routine (move `rcx→rdi`, `rdx→rsi`, `r8→rdx`, save/restore `rsi`, `rdi`, `xmm6`, `xmm7`). `memcpy`: use `Move` or `external 'msvcrt.dll'`. `DetectAVX2` is fine (no params, saves rbx). `CPUHasNEON` uses `/proc` but is ARM-only. |
| `src/wd_utils.pas` | `uses BaseUnix`; `RandomHex` reads `/dev/urandom`; `RemoveTree` uses `fpLStat/fpUnlink/fpRmdir`. | `RandomHex`: `BCryptGenRandom(nil, @buf, n, BCRYPT_USE_SYSTEM_PREFERRED_RNG {=2})` from `bcrypt.dll` (declare it). `RemoveTree`: `FindFirst/FindNext`; if attr has `FILE_ATTRIBUTE_REPARSE_POINT` ($400) **never recurse** (junction/symlink: `RemoveDir` for dirs, `DeleteFile` for files); clear read-only before deleting. Keep the "never follow links" guarantee — the test for it matters (session apps control the tree). |
| `src/wd_zstd.pas` | `LIBZSTD = 'zstd'` → on Windows the official build is `libzstd.dll`. | `{$IFDEF WINDOWS} LIBZSTD = 'libzstd.dll' {$ENDIF}`. Ship it next to the exe (from github.com/facebook/zstd releases, `zstd-v1.5.x-win64.zip` → `dll/libzstd.dll`). |
| `src/wd_password.pas` | Only via `RandomHex`. Otherwise portable (fpsha256, base64). | Nothing else. Run `tests/test_password.pas` on Windows. |
| `src/wd_auth.pas`, `wd_protocol.pas` | Portable. | — |
| `src/wd_xdisplay.pas`, `wd_capture.pas`, `wd_xtest.pas`, `wd_xrandr.pas` | X11 + Unix only (Xvfb, xlib, XShm/`ipc`, XFixes, XTEST, RandR, `setsid`, `/proc`, `/tmp/.X11-unix`, `kill(-pgid)`, dbus). | Stay Linux-only, behind the backend abstraction (§3). Don't compile them on Windows. |
| `src/wd_session.pas` | Done in M0: only uses `wd_backend`. | — |
| `src/webdesktopserver.pas` | Done in M0 (`Backend` property, cleanup through the backend). syWebSocket / synapse / fphttpserver are portable (sywebsocket has no Unix-only code; repo `github.com/fluisgirardi/sywebsocket`). | **Keep the X properties published on every platform** (ignored on Windows) so `.lfm` files load on both. |
| `webdesktop.lpk` / `webdesktop.pas` | Done in M0 for the X units (`AddToUsesPkgSection=False`). | Add the Windows units the same way. |
| `demo/webdesktopconsole.lpr` | `cthreads` unconditional; `BaseUnix.fpSignal`; default command `xfwm4 … konsole`. | `{$IFDEF UNIX}cthreads,{$ENDIF}`; `SetConsoleCtrlHandler` on Windows; per-OS default command. |
| `demo/umain.pas/.lfm` | Default command `xfwm4 --compositor=off & exec konsole`; "homes" default `~/.local/share/…`. | Per-OS defaults set in `FormCreate`. |
| `tools/gen_client_inc.py` | Python 3, sem shell. | Roda igual no Windows e no Linux: `python tools/gen_client_inc.py`. Acha o `data2inc`/`data2inc.exe` no PATH, em `$DATA2INC` ou em `--data2inc`. `--check` só verifica. `src/wd_clientfiles.inc` é versionado, então só precisa rodar depois de editar `client/`. |
| `client/*` | Portable. Sends X11 keysyms and X11 button numbers. | Keep the protocol; translate on the server (§5). |
| syWebSocket bind | On Linux it lacks `SO_REUSEADDR` (README "Known limitations"). | On Windows **don't** add `SO_REUSEADDR` (there it allows port hijacking); rebinding after TIME_WAIT normally works. Allow the ports in Windows Firewall to test from the host. |

---

## 3. Backend abstraction (milestone M0) — DONE on Linux

Implemented and tested on Linux (2026-11-29). The X11 behaviour is unchanged.

**`src/wd_backend.pas`** (portable) defines:

| Class | Role | Linux implementation |
|---|---|---|
| `TWDDesktopHost` | One session's screen + its processes: `Start`, `Stop`, `Running`, `DisplayName`, `LaunchApp`, `AnyAppRunning`, `Resize`, `CurrentSize`, `CreateFrameSource`, class `CleanupStale`; common props `Width`, `Height`, `MaxWidth`, `MaxHeight`, `IsolateEnvironment`, `HomeDir`, `ExtraEnv`, `LastError`; `ApplyOptions(TWDHostOptions)` for backend-specific settings | `TWDXvfbHost` in `wd_xdisplay.pas` (old name `TWDVirtualDisplay` kept as an alias) |
| `TWDSessionProcess` | A launched process: `Running`, `ExitCode` (owned by the host; the first one is the session's main app → logout when it exits) | `TWDUnixProcess` (wraps `TProcess`, own process group) |
| `TWDFrameSource` | Created/used/freed **only in the capture thread**: `Open(out W, H)`, `Close`, `QuerySize` (every frame), `SetCaptureSize`, `Grab(Dst)` (RGBA top-down, stride W*4, alpha 255), `QueryPointer`, `CursorChanged(out TWDCursorImage)` (RGBA, not premultiplied), `InjectMotion` (coords already clamped), `InjectButton` (X11 numbers), `InjectKey` (X11 keysym), `ReleaseAll`, `FlushInput` | `TWDX11FrameSource` in `wd_capture_x11.pas` |
| `TWDHostOptions` | Record: `Depth`, `DisplayBase`, `XServerCommand`, `XServerArgs` (ignored by non-X backends) | — |
| `TWDBackendKind` | `bkAuto`, `bkXvfb`, `bkWinConsole`, `bkWinHiddenDesktop` | — |
| `WDResolveBackend`, `WDDesktopHostClass(kind)` (nil = not on this platform), `WDBackendName` | Factory. **To add a Windows backend: add its unit under `{$IFDEF WINDOWS}` to the `implementation uses` of `wd_backend` and return its class in `WDDesktopHostClass`.** | `bkAuto` → `bkXvfb` on Unix, `bkWinHiddenDesktop` elsewhere |

Other changes made in M0:
- `wd_capture.pas` is now portable: the tick loop, client list, XOR band,
  zstd, keyframes and cursor/pointer messages, all through `TWDFrameSource`.
  The cursor serial is now a counter of shape changes.
- `wd_session.pas` only knows `TWDDesktopHost`/`TWDSessionProcess`; new
  manager field `Backend`. `AcquireSessionLocked` refuses with an error if the
  backend doesn't exist on the platform.
- `TWebDesktopServer.Backend` (published, default `bkAuto`); `Activate`
  raises if the backend is unavailable; stale cleanup goes through
  `WDDesktopHostClass(Backend).CleanupStale`. The X properties stay published.
- `webdesktop.lpk`: `wd_xdisplay`, `wd_xtest`, `wd_xrandr`, `wd_capture_x11`
  have `AddToUsesPkgSection=False`, so `webdesktop.pas` does not reference
  them. They are compiled only through `wd_backend`'s `{$IFDEF UNIX}` uses.
  On Windows they will simply not be compiled. If lazbuild still tries,
  wrap their bodies in `{$IFDEF UNIX}`.
- Verified after M0 on Linux: package and both demos build. test_simd passes
  at -O1/-O2/-O3, and test_password passes. A two-user end-to-end run
  confirmed separate displays, runtime dirs, D-Bus and `WEBDESKTOP_*`
  variables. It also covered the hello/keyframe size, cursor messages,
  pointer injection, typing that changed ana's screen and not bruno's, the
  `z` resize, and logout on main app exit with the other session surviving.
  Stale cleanup after `kill -9` works too.

Windows backends therefore need: a `TWDDesktopHost` subclass (processes via
CreateProcessW + job object, see M3) and a `TWDFrameSource` subclass (GDI or
PrintWindow capture, SendInput or posted messages). Nothing in `wd_session`,
`wd_capture` or `webdesktopserver` should need to change beyond the
platform-neutral fixes listed in §2.

## 4. Milestones

### M1 — Portable core builds and passes tests on Win64 — DONE (2026-11-30)
- Fix `wd_simd` ABI, `wd_utils`, `wd_zstd`, package conditionals, console demo.
- Accept: `tests/test_simd` PASS at -O1/-O2/-O3, `tests/test_password` PASS
  (same RFC vectors), console demo starts, `GET /` and `POST /api/login`
  work (first lines of `tests/smoke.py`).

What was done (Linux code paths unchanged; **not re-verified on Linux yet**):
- `wd_simd`: macro `WD_SYSV` = `sysv_abi_default;` on Win64, empty elsewhere,
  applied to every MemXor/MemSum variant (scalar too: they share the
  procedural types `TMemXorProc`/`TMemSumProc`) and to the SwapRB asm
  routines, now named `SwapRB_SetA_SSE2_Asm`/`_AVX2_Asm`; the public
  `SwapRB_SetA_SSE2`/`_AVX2` are Pascal wrappers with the default ABI (so
  `tests/test_simd.pas` is unchanged). FPC's x86_64 code generator takes the
  volatile register set from the callee's convention, so rsi/rdi/xmm6-15
  are saved by the caller. `{$linklib c}` is Unix-only; `memcpy` comes from
  `msvcrt.dll` on Windows.
- `wd_utils`: `RandomHex` uses `BCryptGenRandom(BCRYPT_USE_SYSTEM_PREFERRED_RNG)`
  on Windows. `RemoveTree` has a Windows version (wide API): reparse points
  (junctions, symlinks, mount points) are removed, never entered; read-only
  is cleared before deleting; refuses paths of 3 chars or less (`C:\`).
- `wd_zstd`: `libzstd.dll` on Windows (must be next to the exe or on PATH;
  the import is static, so the exe does not start without it).
- `wd_backend`: the `uses`/`case` that only had Unix entries were empty on
  Windows (syntax errors); now `{$IFDEF UNIX}` blocks. `WDDesktopHostClass`
  returns nil for the Windows kinds until their backends exist.
- `webdesktopserver`: `Activate` no longer raises when the backend is
  missing on the platform; it logs a warning (`AVISO: backend ... nao
  disponivel`), serves HTTP/login, and `AcquireSessionLocked` refuses each
  session with a clear error. `CleanupStaleSessions` skips a nil backend.
  `CheckPortFree` never uses `SO_REUSEADDR` on Windows (there it lets the
  bind succeed on a port in use, so the check always passed) and the
  TIME_WAIT hint is Unix-only.
- Demos: `webdesktopconsole.lpr` uses `cthreads`/`BaseUnix`/`fpSignal`
  only on Unix and `SetConsoleCtrlHandler` on Windows (Ctrl+C, close,
  logoff, shutdown); default command per OS (`conhost.exe cmd.exe` on
  Windows). `umain.pas`: Windows command default set in `FormCreate` (the
  `.lfm` keeps the Linux one) and homes under `%LOCALAPPDATA%\webdesktop\homes`.
- `tools/gen_client_inc.py` strips the CR that `data2inc.exe` writes, so the
  generated `.inc` is byte-identical on both OSes.
- Verified on Windows 11 / FPC 3.2.3 fixes x86_64-win64: package and both
  demos build with lazbuild; test_simd OK at -O1/-O2/-O3; test_password all
  PASS; console demo: `GET /` 200, login ana/ana 200 + token, wrong password
  401, a second instance on the same port fails with "Porta 8080 (HTTP)
  indisponivel". `tests/smoke.py` not run (no Python in the VM yet).

### M2 — `bkWinConsole`: stream the real desktop (single session)
- Capture: screen DC → `BitBlt(..., SRCCOPY or CAPTUREBLT)` into a 32-bit
  **top-down** DIB section (`biHeight := -H`) = BGRA → existing
  `SwapRB_SetA`. Later optimisation: DXGI Desktop Duplication (dirty rects,
  cursor shape; needs hand-written D3D11/DXGI COM bindings — not in FPC).
- Cursor: `GetCursorInfo` → when `hCursor` changes, `GetIconInfo` +
  `DrawIconEx(DI_NORMAL)` into a 32-bit DIB; monochrome cursors (no colour
  bitmap) need the AND/XOR mask handled; serial = the `HCURSOR` value.
- Input: `SendInput`. Mouse absolute: `MOUSEEVENTF_MOVE or ABSOLUTE or
  VIRTUALDESK`, coords normalised to 0..65535 over `SM_XVIRTUALSCREEN…`.
  X buttons: 1/2/3 → LEFT/MIDDLE/RIGHT, 4/5 → `MOUSEEVENTF_WHEEL` ±120,
  6/7 → `MOUSEEVENTF_HWHEEL`, 8/9 → `XBUTTON1/2`. Keys: §5.
- **DPI**: the process must be per-monitor DPI aware
  (`SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)`
  or the manifest — LCL project options have it), otherwise the capture is
  scaled and coordinates are wrong.
- UIPI: input cannot reach elevated windows unless the server is elevated.
- Only `spShared` makes sense; refuse other policies with a clear log line.
  Resolution fixed to the monitor (`Resize` returns False; client gets
  `"resize":false` in hello).
- Accept: from the host browser, see and drive the VM desktop; smoke.py
  keyframe arrives with the monitor size.

### M2/M3 — what was done (2026-11-30)

Units (Windows only, compiled through `wd_backend`'s `{$IFDEF WINDOWS}`
uses; bodies wrapped in `{$IFDEF WINDOWS}`, `AddToUsesPkgSection=False`):
- `wd_winapi.pas`: own Win32 declarations (`WD_*` names, `{$PACKRECORDS C}`):
  SendInput, cursor, PrintWindow, CreateDesktop, job objects, title bar,
  menus, DPI awareness, `WDProcessCreationTime`.
- `wd_windesktop.pas`: `TWDWinHostBase` (CreateProcessW with `lpDesktop`,
  `CREATE_SUSPENDED|NEW_CONSOLE|NEW_PROCESS_GROUP|UNICODE_ENVIRONMENT`, one
  job object per session with `KILL_ON_JOB_CLOSE`, Stop = `WM_CLOSE` to the
  windows of job processes + 2 s + `TerminateJobObject`; env whitelist as
  planned plus `HOME`, `WEBDESKTOP_DESKTOP/WIDTH/HEIGHT`; runtime dir
  `%LOCALAPPDATA%\webdesktop\runtime\<pid>-<n>` with an `owner` file = PID +
  creation time, `CleanupStale` removes dirs whose owner is gone),
  `TWDWinConsoleHost`, `TWDWinHiddenHost` (`CreateDesktopW("wd-<pid>-<n>")`,
  `Resize` = canvas size).
- `wd_capture_win.pas`: `TWDWinConsoleSource`, `TWDWinHiddenSource`, keysym
  table (§5), cursor → RGBA (drawn over black and over white: gives alpha
  for colour, alpha and monochrome cursors; XOR pixels become black).
- Portable changes: `TWDDesktopHost.SupportsResize` (hello sends
  `"resize":false`, `z` ignored) and `class MaxInstances` (session manager
  refuses a second console session with a clear error); session size taken
  from the host after `Start` when it can't resize; hello now JSON-escapes
  the display name (`WinSta0\...` broke the client's JSON.parse);
  `LaunchApp` warnings (job assignment failed) are logged.
- Console demo: `WD_BACKEND`, `WD_POLICY`. Test app: `tests/winapp`.

Lessons (hidden desktop):
- `GetWindowRect` includes the invisible resize border of Windows 10/11,
  which `PrintWindow` paints black: blit only
  `DWMWA_EXTENDED_FRAME_BOUNDS`. Hit testing still uses the full rect (the
  invisible border is where resizing starts, as on a real screen).
- **Performance (measured, see README "Performance diagnostics")**:
  `PrintWindow(PW_RENDERFULLCONTENT)` asks DWM for the window surface; in
  the VirtualBox VM (no GPU, DWM in software) it cost 38.7 ms for a 993x519
  window, against 2.6 ms for plain `PrintWindow(hwnd, dc, 0)` (the window
  paints itself). With flag 2 the grab took ~40 ms of the 50 ms frame
  budget with ONE window: that was the slowness seen in the browser (not
  the client: Edge on the same VM decodes and paints a dragged-window
  frame in ~6 ms). Flag 0 alone was tried and rejected by the user (the
  frame comes out in the classic style). Then a hybrid was tried and also
  rejected: GPU-drawn parts of a window come out black with flag 0 (the
  Windows 11 Notepad tab strip), and the "client all black → use DWM"
  check can't see a partly black client. Then `PW_RENDERFULLCONTENT` for
  every window, every frame (~40 ms per window in the VM). **Current
  (2026-12-04): shared surface + DWM frame**, see "Capture alternatives"
  below. For reference, the rejected hybrid: `PaintWindow` took the whole
  window with
  `PW_RENDERFULLCONTENT` only when the frame may have changed (new window,
  size, `WS_ACTIVECAPTION` change via `GetWindowInfo`, `GUI_INMENUMODE`,
  a tracked scroll bar of the window itself, or every 1000 ms) and every
  frame prints only the client area with `PW_CLIENTONLY` into the same
  bitmap (viewport origin = client offset, clipped). If the client area is
  black that way but not through DWM, the window is marked GPU and always
  printed with `PW_RENDERFULLCONTENT` (grab ~12 ms at 1280x720 with one
  LCL window). The frame is DWM's, so `CaptionButtonAt` uses the Windows 11
  layout (close button measured by hit test, see below). Real hardware was
  not measured. Ideas if speed matters later: skip windows that didn't
  change (no API tells that cross-process), or lower MaxFPS while idle.
- Windows 11 Notepad (WinUI, packaged) on the hidden desktop: renders
  correctly with flag 2, typing works after a click in the text. Its
  launcher exits at once (as `SessionCommand` it logs out), and it
  restores the real user's tabs (state in the real profile). It is
  started by the activation service, so it is **not in the session's job
  object**: it survives logout and server death (found two such Notepads
  left from tests). Also single instance: a new launch may open its window
  in an existing Notepad process, on that process's (other) desktop.
- **Capture alternatives tested (2026-12-04, scratch program, VM)**:
  * Windows.Graphics.Capture `CreateForWindow`: works on the real desktop,
    **not** on a hidden one (item size 0x0, `CreateCaptureSession` fails
    with 0x8007139F). Discarded.
  * `DwmGetDxSharedSurface` (undocumented user32 export) +
    `ID3D11Device.OpenSharedResource`: works on a hidden desktop, 0.6-0.8 ms
    per window (vs 59 ms for PrintWindow(2) in the same run), follows
    content changes. The surface is window-sized but holds only what the
    window draws: no DWM frame, and no DirectComposition content (XAML
    islands are visible children with `WS_EX_NOREDIRECTIONBITMAP`,
    class `Microsoft.UI.Content.DesktopChildSiteBridge`); windows with no
    redirection bitmap at all make the call fail.
  * Implemented (`TWDSharedSurfaceReader` in `wd_dxgi`, used by
    `TWDWinHiddenSource.PaintWindow`): per window, mode 1 = client area
    from the shared surface every frame + frame by PrintWindow(2) when it
    may have changed (new, size, activation, menu mode, own scroll bar
    tracked, every 1 s; windows without frame never); mode 2 =
    PrintWindow(2) every frame, chosen when the window or a visible child
    has `WS_EX_NOREDIRECTIONBITMAP` (checked first and every 1 s) or the
    surface call fails. A surface of a different size than the window
    (resizing) uses PrintWindow(2) for that frame only.
    `WEBDESKTOP_CAPTURE=printwindow` forces mode 2. Measured: grab ~5 ms
    with the LCL test app or conhost, ~50 ms while the Notepad is open,
    input to screen 26 ms average (was 45). Verified visually: LCL app
    (Windows 11 frame, typing, menu, maximize), conhost, Notepad tabs.
- Windows 11 answers `HTCAPTION` to `WM_NCHITTEST` over the maximize and
  minimize buttons (only `HTCLOSE` is reported): `CaptionButtonAt`
  measures the close button with the hit test (binary search) and derives
  the others (`GetTitleBarInfo` tells which exist). `SM_CXSIZE` (36) is not
  the real button width (46 at 100%).
- **Console backend: DXGI Desktop Duplication** (`wd_dxgi.pas`). GDI
  `BitBlt` of the 1920x966 screen cost ~37 ms per frame in the VM; DXGI
  ~3.3 ms (same screen, same activity). One `IDXGIOutputDuplication` per
  monitor of the D3D11 device's adapter, a staging texture per monitor,
  `AcquireNextFrame(0)` (no wait: unchanged = no copy), `CopyResource` +
  `Map`, then only the move-destination and dirty rects are copied into a
  BGRA image of the virtual screen. `ACCESS_LOST` (UAC/lock screen, mode
  change) → duplication recreated (tries every 250 ms; no image while the
  secure desktop is up). d3d11.dll is loaded dynamically; any failure
  (no DXGI 1.2, rotated monitor, `DuplicateOutput` error) falls back to
  GDI with a log line. `WEBDESKTOP_CAPTURE=gdi` forces GDI. The COM
  interfaces are declared by hand in vtable order (placeholders for
  unused methods). The cursor still comes from `GetCursorInfo`. Verified
  in the VM (VirtualBox WDDM adapter): image correct, stats above. Not
  verified: multiple monitors, desktop switches (UAC) during capture, GPUs
  of real hardware.
- Keyboard: mixing "post `WM_KEYDOWN`, let `TranslateMessage` make the
  `WM_CHAR`" with "post `WM_CHAR`" reorders characters (TranslateMessage
  queues its `WM_CHAR` behind ours). Now text always goes as an explicit
  `WM_CHAR`; the key down/up is also posted (for `OnKeyDown`, VK_SPACE on
  buttons) when the app's layout has the character with the same
  modifiers, with bit 31 set on the key down so TranslateMessage makes no
  character. Shortcuts (Ctrl/Alt without AltGr) are plain key messages.
- Key state: `AttachThreadInput(capture thread, app thread)` +
  `SetKeyboardState` works (LCL sees Ctrl in `OnKeyDown`, menu shortcuts
  fire), but the app reads it when it *processes* the message: a modifier
  released in the same batch was already up. Modifier releases are applied
  ~100 ms later; a following non-modifier key waits for them.
- Menus: the menu modal loop ignores posted mouse messages but reads posted
  keys. Clicks on the menu bar → `SC_KEYMENU` + arrows; clicks on a popup
  (`#32768`, also context menus) → `MN_GETHMENU`, `MenuItemFromPoint`,
  current item by `MF_HILITE`, arrows + Enter; a click elsewhere → Esc.
  `SysShadow` windows (menu shadows) are skipped (they come out black).
- Activation: `AttachThreadInput` + `BringWindowToTop` + `SetActiveWindow`
  from the capture thread works; clicking a window disabled by a modal
  dialog activates the dialog (`GetLastActivePopup`).
- `SetWindowPos` on other processes' windows uses `SWP_ASYNCWINDOWPOS` (a
  hung app can't block the capture thread); hung windows
  (`IsHungAppWindow`) keep their last image.
- Windows that appear partly outside the canvas (e.g. dialogs centred on
  the real monitor) are moved inside it once; maximized windows are fitted
  to the canvas every frame.

Verified in the VM (Windows 11, FPC 3.2.3 fixes): package, both demos and
`tests/winapp` build. Hidden desktop: hello/keyframe at the requested size,
`z` resize, typing in `conhost.exe cmd.exe` (`dir` + Enter); LCL app:
clicks (button, check box, edit, memo), text with accents/`€`/AltGr `@` in
order, Enter, Ctrl+B menu shortcut (also fast, and no Ctrl leaking into the
next key), wheel, caption drag, maximize/restore buttons, caption double
click, menu by mouse and keyboard, context menu, modal dialog (click on the
owner activates it, Enter closes it), close button → `bye` with
`logout:true`, other session alive. Two users (ana 1024×640, bruno 900×560)
on separate desktops: each typed only in their own. Server killed with
`Stop-Process -Force` → the session processes died (job); next start:
"Sessao orfa limpa". Normal stop → app closed by `WM_CLOSE`, runtime dir
removed. Console backend: hello with the monitor size and `"resize":false`,
keyframes of the real screen, second user refused. **Not tested**: console
backend input (SendInput would have driven the VM user's real desktop),
running as a service, apps other than conhost/LCL, `tests/smoke.py` as is
(a scratch client decoding zstd via ctypes + PNG snapshots was used), the
Linux build after these changes.

Scroll bars (added later the same day): DefWindowProc's scroll tracking
loop reads the real mouse, so a press on a window scroll bar (`HTVSCROLL`/
`HTHSCROLL`) or on a `ScrollBar` control is tracked by the capture thread:
`GetScrollBarInfo` gives the part under the pointer (arrows, page areas,
thumb), `GetScrollInfo` the range; the app gets posted
`WM_VSCROLL`/`WM_HSCROLL` (`SB_LINE*`/`SB_PAGE*` with auto-repeat 400 ms +
every frame, `SB_THUMBTRACK` while dragging with Windows' thumb-to-position
mapping, `SB_THUMBPOSITION` + `SB_ENDSCROLL` on release; for controls the
parent gets them with the control in lParam). Both functions work across
processes. Positions travel in the 16-bit HIWORD (apps that read
`SIF_TRACKPOS` for 32-bit ranges get nothing extra). Verified: TListBox
thumb drag and page click, TScrollBar thumb drag, page click, arrow held.

Drag & drop: **`GetCursorPos` fails (ERROR_ACCESS_DENIED, 0,0) for a thread
on a hidden desktop**, and `SetCursorPos` too: only the input desktop has a
cursor position (checked with a test desktop). Drag & drop *inside an LCL
program* works anyway (the LCL drag manager follows the mouse messages;
verified list box → list box). OLE `DoDragDrop` between different programs
polls the cursor position and the physical button state, so it can't work
with posted messages (by analysis, not tested: no OLE drag source in the
VM). Ways out, both large: (a) inject a DLL into the session's processes
that hooks `GetCursorPos`/`GetPhysicalCursorPos`/`GetCursorInfo`/
`GetAsyncKeyState` and answers from a per-session shared memory with the
virtual pointer (needs 32- and 64-bit DLLs, injection into child
processes, and looks even more like malware to EDR); (b) the RDS backend
(M5), where sessions are real.

Open items / ideas: OLE drag & drop between programs (above); apps that
call `GetCursorPos` for other things (e.g. popup position on Shift+F10,
custom-drawn hover) get 0,0; hover effects (`TrackMouseEvent`/`WM_MOUSELEAVE`); per-frame
`PrintWindow` of every window (cost grows with windows; skip unchanged
ones?); DXGI capture for the console backend; clipboard; GPU content.

### M3 — `bkWinHiddenDesktop`: one hidden desktop per session (the real goal)

**Desktop and processes**
- `CreateDesktopW('wd-<serverpid>-<n>', nil, nil, 0, DESKTOP_ALL_ACCESS-ish, nil)`
  in the server's window station (`WinSta0`). The desktop goes away when
  the last handle is closed and no process uses it.
- **`TProcess` cannot be used**: it has no `lpDesktop` (checked in
  `fpcsrc/packages/fcl-process/src/win/process.inc`). Write a small
  `CreateProcessW` wrapper: `STARTUPINFOW.lpDesktop := 'WinSta0\wd-…'`,
  flags `CREATE_SUSPENDED or CREATE_UNICODE_ENVIRONMENT or
  CREATE_NEW_PROCESS_GROUP`, environment block from the session env,
  `lpCurrentDirectory` = HomeDir; then `AssignProcessToJobObject` and
  `ResumeThread`.
- **One Job Object per session** with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`:
  `Stop` = `TerminateJobObject` (kills the whole tree, like `kill(-pgid)`),
  and if the server dies the job handle closes and **Windows kills the
  session processes by itself** (replaces most of `CleanupStale`; the
  runtime dirs still need the stale-PID cleanup).
- Main app exit (logout): `WaitForSingleObject(hProcess, 0)` /
  `GetExitCodeProcess` (keep the "only the main program counts" rule).
- Command line: Linux examples use `/bin/sh -c "a & exec b"`. On Windows run
  `SessionCommand` with `CreateProcessW` directly (no shell); if it needs a
  shell the user writes `cmd.exe /c …`. Document it in README.
- No explorer/taskbar on these desktops (only one shell per session; don't
  start explorer.exe). Kiosk-style apps are the target.

**Isolation (Windows flavour of `IsolateSessions`)**
- Env whitelist must keep what Windows needs: `SystemRoot`, `windir`,
  `ComSpec`, `PATH`, `PATHEXT`, `SystemDrive`, `ProgramFiles*`,
  `CommonProgramFiles*`, `ProgramData`, `NUMBER_OF_PROCESSORS`,
  `PROCESSOR_*`, `OS`, `USERNAME`, `USERDOMAIN`, `COMPUTERNAME`. Missing
  `SystemRoot` breaks Winsock/COM in the child.
- Per session: `TEMP`/`TMP` → `<runtime>\tmp`; when HomeDir is set,
  `USERPROFILE`, `APPDATA`, `LOCALAPPDATA`, `HOMEDRIVE/HOMEPATH` → under it.
  Caveat: apps using `SHGetKnownFolderPath` ignore these env vars → only
  partial isolation (document it; real isolation = separate OS users,
  `SystemUser`, `CreateProcessWithLogonW`/`CreateProcessAsUser`).
- `WEBDESKTOP_USER/UID/SESSION` as on Linux; also export
  `WEBDESKTOP_WIDTH/HEIGHT` (useful for option A apps, see "Resolution").
- Runtime dir: `%LOCALAPPDATA%\webdesktop\<serverpid>-<n>` (stale cleanup by
  dead PID, `RemoveTree`).
- Single-instance apps: `FindWindow` only searches the caller's desktop (good),
  but `Local\` mutexes/pipes are per *session*, so e.g. Chrome/Edge with the
  same profile hand over to an instance on another desktop. Per-session
  `LOCALAPPDATA` helps only for apps that honour the env var.
- Clipboard and global atoms are shared by all desktops in `WinSta0`
  (isolation gap; a separate window station would fix it but is
  non-interactive and untested — research item).

**Capture (compositor)** — runs in the capture thread
- First thing in the thread: `SetThreadDesktop(hDesk)` (fails if the thread
  already owns a window or hook — don't call anything that creates hidden
  windows, e.g. COM/OLE init, before it). Needed for `WindowFromPoint` etc.
- Each frame: `EnumDesktopWindows(hDesk)` (top→bottom z-order); keep visible,
  non-minimised windows; for each from bottom to top: `GetWindowRect`,
  `PrintWindow(hwnd, memDC, PW_RENDERFULLCONTENT {=2})` into a per-window
  DIB, `BitBlt` into the canvas DIB (W×H of the session), clipped. If flag 2
  gives black, retry with 0. Background: solid colour (configurable).
- Menus (`#32768`), combo drop-downs, tooltips are separate top-level windows
  → they come out of `EnumDesktopWindows` naturally. Layered windows: use
  `AlphaBlend` or ignore alpha at first.
- Cost: `PrintWindow` makes every window repaint into our DC each frame —
  measure; optimise later (skip unchanged windows via `GetUpdateRect`? cache?
  lower fps when idle).
- Cursor: no real cursor on a hidden desktop. Start with: send the standard
  arrow once; improve with `WM_NCHITTEST` result → size arrows / and the
  class cursor (`GetClassLongPtr(GCLP_HCURSOR)`) of the window under the
  pointer (I-beam on edits).

**Input (posted messages)** — the hardest part; treat as research
- Target: `WindowFromPoint` (works on the thread's desktop after
  `SetThreadDesktop` — verify) or walk with
  `ChildWindowFromPointEx(CWP_SKIPINVISIBLE or CWP_SKIPDISABLED or
  CWP_SKIPTRANSPARENT)`. Ask the window `WM_NCHITTEST` (`SendMessageTimeout`).
- Client area: post `WM_MOUSEMOVE/WM_xBUTTONDOWN/UP/WM_MOUSEWHEEL` with
  client coords and `MK_*` flags (track button/modifier state ourselves).
  Emulate mouse capture: after a button down, keep sending to that window
  until button up (also check `GetGUIThreadInfo(tid).hwndCapture`).
- Non-client area: `DefWindowProc`'s move/size loop reads the real mouse,
  so **do it ourselves**: caption drag → `SetWindowPos`; borders → resize
  with `SetWindowPos`; close/max/min buttons → `WM_SYSCOMMAND`
  `SC_CLOSE/SC_MAXIMIZE/SC_RESTORE/SC_MINIMIZE`.
- Activation/focus: `SetForegroundWindow` doesn't work across desktops.
  Track the "active" top-level ourselves (last clicked), bring it up with
  `SetWindowPos(HWND_TOP)`, send `WM_ACTIVATE(WA_CLICKACTIVE)`/`WM_SETFOCUS`
  as needed; keyboard target = `GetGUIThreadInfo(tid).hwndFocus` of it.
  Experiment with LCL win32 apps (they depend on activation for focus).
- Keyboard: posted `WM_KEYDOWN` does **not** update the target thread's key
  state, so `TranslateMessage` produces wrong characters with Shift/AltGr and
  `GetKeyState(VK_CONTROL)` is false for shortcuts. Plan:
  printable keysyms → post `WM_CHAR` (UTF-16, surrogate pairs) plus
  `WM_KEYDOWN/UP` with the matching VK for `OnKeyDown` handlers;
  control keys (arrows, Enter, Tab, BS, Del, Home…, F1–F24) →
  `WM_KEYDOWN/UP` with proper lParam (scan code from `MapVirtualKey`,
  extended bit, repeat 1, transition bits); `WM_SYSKEYDOWN` when Alt is held;
  for Ctrl/Alt shortcuts try `AttachThreadInput(captureTid, targetTid)` +
  `SetKeyboardState` before posting (both threads are on the same desktop).
  Build a small LCL test app (edit, memo, combo, menu, button with
  shortcut, grid, modal dialog) and a checklist of what works.

**Resolution**
- All desktops share the session's monitor metrics (`GetSystemMetrics`,
  maximised windows use the real work area). The compositor's canvas can be
  any W×H (the client's size; `Resize` just changes the canvas), but a
  maximised window will be monitor-sized. Mitigation: re-`SetWindowPos`
  maximised windows to the canvas; option A apps size their main form from
  `WEBDESKTOP_WIDTH/HEIGHT` (later via IPC on resize).

**Where the server runs**
- First target: a normal app started by a logged-in user (VM with
  autologon). As a **Windows service** (session 0) the window station is
  non-interactive; hidden desktops there are untested. Service design for
  later: the service starts a helper in the user's session with
  `WTSQueryUserToken` + `CreateProcessAsUser`.

**Security note for the user**: hidden desktop + `PrintWindow` + posted input
is the same technique as hVNC malware; EDR products may block or alert.
Code-sign the binaries and document it for customers.

- Accept: two browser tabs (ana, bruno) each with their own app on their own
  hidden desktop; typing/clicking in one doesn't affect the other; closing
  the main app logs that user out; killing the server (Task Manager) kills
  all session processes; restarting the server cleans the runtime dirs.

### M4 — Option A: forms at `/screen/<class>` + IPC — DONE on Linux (2026-12-07)
Design and implementation: ARCHITECTURE §10. To do on Windows:
- build `webdesktop_lcl.lpk` and the LCL demo; run `tests/test_ipc.pas`
  (no display needed) and `tests/formtest.py` (needs the master activated
  without a click: `WD_AUTOSTART=1 WD_HTTP=.. WD_WSPORT=..`);
- the session command is `"<ParamStr(0)>"` and the IPC variables travel in
  the host's `ExtraEnv`: check each backend passes `ExtraEnv` to the main
  program (hidden desktop: CreateProcessW env block; RDS: the Task Scheduler
  path — env vars may need another channel there, e.g. a file in the
  session's runtime dir or command-line arguments);
- loopback TCP is reachable from hidden desktops and RDS sessions (same
  machine); with RDS the child runs as another Windows user: fine for
  127.0.0.1, check the firewall doesn't prompt;
- no window manager on hidden desktops either: the kiosk form is borderless
  at (0,0); check dialogs show and get focus.

### M5 — RDS backend (`bkWinTerminalServices`) — DONE (2026-12-02)

Done on Windows Server 2022 (no RD Session Host role, admin mode), FPC
3.2.3 fixes at `C:\fpcupdeluxe\ffix_lfix`. Decisions taken with the user:
**embedded RDP client** (not loopback RDP + agent), **web login = Windows
account** (`TWDWindowsAuthenticator`, no stored passwords).

Design (units `wd_rdpclient`, `wd_tshost`, `wd_winauth`):
- The server hosts the RDP ActiveX control (`MsRdpClient11/10/9
  NotSafeForScripting`, mstscax.dll) per session on its own STA thread,
  with a hand-written OLE container (client site, in-place site/frame,
  `IMsTscAxEvents` sink as an `IDispatch` with the event IID). Properties
  through late binding; `IMsTscNonScriptable.ClearTextPassword` and
  `IMsRdpClientNonScriptable.SendKeys` through hand-declared vtables.
  Connects to `127.0.0.2` (127.0.0.1 = "the console", refused) with
  `AuthenticationLevel=0` (no certificate dialog) and CredSSP.
- Image: `PrintWindow(host, dc, 0)`: the control paints its back buffer,
  ~0 ms at 1024x700. Cursor: `WM_SETCURSOR` sent to the control's input
  window (`IHWindowClass`) on its own thread, then `GetCursor`.
- Mouse: messages posted to `IHWindowClass` (client coords; wheel in
  screen coords, the host is at 0,0).
- Resize: `UpdateSessionDisplaySettings` (even width, 200..8192).
- `SessionCommand`/`LaunchApp`: a Task Scheduler task with the user's
  interactive token (XML + `schtasks.exe /Create /XML`, `/Run`, `/Delete`),
  then the new process of that name in the user's WTS session is opened
  and watched (main app exit = logout).
- `Stop`: `WTSLogoffSession` (or only disconnect with
  `RdpLogoffOnClose=False`). State file `%LOCALAPPDATA%\webdesktop\rdp\
  <pid>-<n>.session`; `CleanupStale` logs off disconnected sessions of
  dead servers.
- `TWDDesktopHost` gained `SessionCommand`, `MainProcess`,
  `SystemUser/SystemDomain/SystemPassword`, `OnLog`; `TWDAuthInfo` gained
  `SystemDomain/SystemPassword` (wiped by the session once handed to the
  host, and by the token store when the token goes away).

Lessons (all measured, keep them):
- Host window: on a `CreateDesktop` desktop `Connect` fails with
  E_OUTOFMEMORY; a hidden (no `WS_VISIBLE`) window connects but paints
  black; off-screen paints only later. **DWM-cloaked** (`DWMWA_CLOAK`) or
  layered alpha 0 render at once: both are used (+ `WS_EX_TRANSPARENT`,
  `WS_EX_NOACTIVATE`), so the window is never seen or clicked.
- Windows Server without the RDSH role **ignores the client's initial
  program** (`SecuredSettings3.StartProgram`), also with
  `TSAppAllowList\fDisabledAllowList=1` (tried and reverted): hence the
  Task Scheduler.
- The Task Scheduler **COM API fails inside the server process** with
  ERROR_NONE_MAPPED for the account (name, DOMAIN\name and SID alike),
  while the identical calls work in a separate process, also from a
  thread and with mstscax loaded: hence `schtasks.exe`. Root cause not
  found (live RDP connection/CredSSP in the process?).
- FPC late binding: property writes through a chain
  (`Def.Principal.UserId := x`) don't reach the object: always via a
  variable. Char literals ('\') are not automatable: `WideString('\')`.
- Keyboard: posted `WM_KEYDOWN` with the scan code in lParam reaches the
  server, but **modifiers don't**: the control keeps its own modifier
  state (posted Shift/Ctrl, also with `SetKeyboardState` on its thread,
  work only at random). `SendKeys` re-syncs the modifiers before every
  call (Shift and O in separate calls = "o", in one call = "O") and drops
  some scan codes (`=` $0D). Final: plain keys as key messages sent
  synchronously on the RDP thread; with a modifier held, `SendKeys` with
  the held modifiers + the key in one call. No Unicode path works
  (`WM_CHAR`, `WM_UNICHAR`, `VK_PACKET`): characters missing from the
  server's layout are dropped.
- `OnLogonError -5` (LOGON_MSG_BUMP_OPTIONS) = connection limit: the
  server shows "pick a user to disconnect" and drops the connection after
  ~30 s; now reported at once. In admin mode the limit was the console + 1.
- The Claude browser pane's synthetic keys carry no modifiers and skip
  some keys (`equal`): test keyboard input with JS `KeyboardEvent`s on
  the canvas instead.

Verified (browser pane + console demo, `WD_BACKEND=win-ts WD_AUTH=windows`):
login with a Windows account (wrong password/unknown user 401, name
normalised), full desktop, clicks (Start menu), typing incl. Shift
symbols, `@` without the browser's Shift, Ctrl+A, Alt+F (menu), bursts of
keys, cursor shape changes (arrow / I-beam), resize 1024x768 → 900x640,
`SessionCommand=notepad.exe` started in the user's session and closing it
= logout + Windows logoff, second account over the limit refused with a
clear message (first unaffected), graceful stop = logoff, server killed →
next start logs off the orphan. **Not verified**: domain accounts, a
remote `RdpServer`, the RD Session Host role (StartProgram, more
sessions), `RdpLogoffOnClose=False` resume, Shift/Ctrl+click, keyboard
layouts other than US, running as a service, the Linux build after these
changes (portable units changed: `wd_backend`, `wd_auth`, `wd_session`,
`webdesktopserver`; `wd_winauth` has a non-Windows stub).

---

## 5. Keysym → Windows translation (needed by M2 and M3)

The client sends X11 keysyms (see `client/webdesktop.js`, `KEYSYMS` /
`BY_CODE` / `keysymOf`). Server side:
- `0x20–0x7E`, `0xA0–0xFF` (Latin-1) and `0x01000000 + U` (Unicode) →
  character U. With `SendInput`: `KEYEVENTF_UNICODE` + `wScan = U` (for
  shortcuts with Ctrl/Alt held, prefer the VK from `VkKeyScanW(U)` instead,
  otherwise apps don't see Ctrl+C). With posted messages: `WM_CHAR`.
- Table for the rest: `XK_BackSpace FF08→VK_BACK`, `Tab FF09→VK_TAB`,
  `Return FF0D→VK_RETURN`, `Escape FF1B→VK_ESCAPE`, `Delete FFFF→VK_DELETE`,
  `Home FF50`, `Left FF51`, `Up FF52`, `Right FF53`, `Down FF54`,
  `Prior FF55→VK_PRIOR`, `Next FF56→VK_NEXT`, `End FF57`, `Insert FF63`,
  `F1 FFBE … F24 FFD5 → VK_F1…`, `Shift_L FFE1/Shift_R FFE2→VK_LSHIFT/RSHIFT`,
  `Control_L FFE3/R FFE4`, `Alt_L FFE9/R FFEA → VK_LMENU/RMENU`,
  `Super_L FFEB/R FFEC → VK_LWIN/RWIN`, `ISO_Level3_Shift FE03 (AltGr) →
  VK_RMENU` (Windows AltGr = Ctrl+Alt), `Caps_Lock FFE5`, `Num_Lock FF7F`,
  `Scroll_Lock FF14`, `Print FF61→VK_SNAPSHOT`, `Pause FF13`, `Menu FF67→VK_APPS`,
  keypad `KP_0 FFB0…KP_9 FFB9 → VK_NUMPAD0…`, `KP_Enter FF8D` (VK_RETURN +
  extended), `KP_Add FFAB`, `KP_Subtract FFAD`, `KP_Multiply FFAA`,
  `KP_Divide FFAF`, `KP_Decimal FFAE`.
- Extended-key flag for: arrows, Home/End/PgUp/PgDn/Ins/Del, right Ctrl/Alt,
  Win keys, KP_Enter, KP_Divide, NumLock, PrintScreen.
- Keep `ReleaseAll` semantics (release everything we pressed when the client
  leaves). Known pre-existing issue (Linux too): Shift handling for non-US
  client layouts.

---

## 6. Setting up the Windows VM

1. Lazarus **64-bit** with FPC 3.2.x fixes (the Linux box uses FPC 3.2.3
   fixes + Lazarus fixes, built with fpcupdeluxe: `~/fpclaz/Ffix_Lfix`). Use
   the same branch on Windows (fpcupdeluxe "fixes" / "fixes") to avoid
   compiler differences.
2. Packages: `git clone git@github.com:fluisgirardi/sywebsocket.git`,
   `laz_synapse` (Online Package Manager, or the synapse sources), then
   `lazbuild --add-package-link <path>\sywebsocket.lpk` (and synapse).
3. `libzstd.dll` (64-bit) next to the built executables.
4. Python 3 + `pip install websocket-client` for `tests/smoke.py`.
5. Firewall: allow inbound TCP 8080/8081 (or test with a browser inside the
   VM: `msedge --headless=new --screenshot=… "http://127.0.0.1:8080/?w=1024&h=768"`).
   In the current VM: Lazarus/FPC fixes at `C:\fpclaz\fpc_fix_laz_fix`
   (`lazarus\lazbuild.exe --pcp=C:\fpclaz\fpc_fix_laz_fix\config_lazarus`,
   `fpc\bin\x86_64-win64\fpc.exe`), syWebSocket at `C:\sywebsocket`,
   laz_synapse from OPM, `libzstd.dll` (x64) in `C:\Windows\System32`.
   Run builds from PowerShell: Git Bash rewrites `-FU`/`-FE` paths.
6. Build:
   - package: `lazbuild webdesktop.lpk`
   - demos: `lazbuild demo\webdesktopconsole.lpi`, `lazbuild demo\webdesktopdemo.lpi`
   - tests: `fpc -Fusrc -FUlib\tests tests\test_simd.pas` (repeat with -O1/-O2/-O3),
     `fpc -Fusrc tests\test_password.pas`
7. Test apps for hidden desktops: prefer classic Win32/GDI programs and our own
   LCL app. **Windows 11 Notepad, Paint, Calculator are packaged WinUI/UWP
   apps** — don't use them as the first test. `cmd.exe` may be redirected to
   Windows Terminal on Win11: use `conhost.exe cmd.exe`. Good candidates:
   `charmap.exe`, `winver.exe`, a tiny LCL test app built in the repo
   (suggested `tests/winapp/`).
8. git: keep line endings as they are (`core.autocrlf=false` or `input`);
   `src/wd_clientfiles.inc` is generated — don't edit by hand.

## 7. Working agreements (from the user)

- Talk to the user in **Portuguese** (Brazil). Code, comments, README and
  these docs in English. Log/UI strings are currently Portuguese.
- **Never remove or change the external-command session mode**; new modes are
  additions.
- Don't commit unless asked. Don't start M4 before the user answers the
  open questions.
- Keep the Linux build working: every change to shared units must compile
  for both; X11-only code stays behind `{$IFDEF UNIX}` / the backend.
- When something can't be verified in the VM (Linux behaviour), say so
  explicitly instead of assuming.
