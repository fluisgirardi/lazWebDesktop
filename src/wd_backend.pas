unit wd_backend;

{ Platform abstraction for WebDesktop sessions.

  A session needs a private screen with processes running on it
  (TWDDesktopHost) and, inside the capture thread, a way to read its pixels,
  pointer and cursor and to inject input (TWDFrameSource). Everything else
  (session manager, delta encoding, zstd, protocol, clients) is portable and
  only talks to these classes.

  Backends:
    bkXvfb             - Linux/X11: one Xvfb per session (wd_xdisplay +
                         wd_capture_x11)
    bkWinConsole       - Windows: the real interactive desktop, one session
                         (wd_windesktop + wd_capture_win)
    bkWinHiddenDesktop - Windows: one CreateDesktop desktop per session
                         (wd_windesktop + wd_capture_win)
    bkWinTerminalServices - Windows: one real Terminal Services (RDP)
                         session per user, through an RDP client embedded
                         in the server (wd_tshost + wd_rdpclient); needs the
                         user's Windows credentials (SystemUser/Password)
    bkAuto             - the default backend of the platform
  See docs/WINDOWS_PORT.md. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils;

type
  TWDLogProc = procedure(const Msg: String) of object;

  TWDBackendKind = (bkAuto, bkXvfb, bkWinConsole, bkWinHiddenDesktop,
    bkWinTerminalServices);

  { A process started inside a session (owned by its host). }
  TWDSessionProcess = class
  public
    function Running: Boolean; virtual; abstract;
    { Exit code once it is no longer running. }
    function ExitCode: Integer; virtual; abstract;
    { OS process id (0 = unknown / not a process). }
    function ProcessId: Cardinal; virtual;
  end;

  { Cursor shape: RGBA (not premultiplied), Width*Height*4 bytes. }
  TWDCursorImage = record
    Width, Height, HotX, HotY: Integer;
    Pixels: TBytes;
  end;

  TWDDesktopHost = class;

  { Pixel/input access to one session's screen. Created, used and freed by
    the capture thread only (it may hold thread-affine resources such as an
    Xlib connection or a thread desktop). }
  TWDFrameSource = class
  protected
    FLog: TWDLogProc;
    procedure Log(const S: String);
  public
    constructor Create(ALog: TWDLogProc); virtual;
    { Connects and prepares capture at the current size. }
    function Open(out AWidth, AHeight: Integer): Boolean; virtual; abstract;
    procedure Close; virtual; abstract;
    { Current screen size (cheap; called every frame). False = query failed. }
    function QuerySize(out AWidth, AHeight: Integer): Boolean; virtual; abstract;
    { Re-prepares capture after the screen size changed. }
    function SetCaptureSize(AWidth, AHeight: Integer): Boolean; virtual; abstract;
    { Full frame into Dst: RGBA, top-down, stride = width*4, alpha = 255.
      False = frame not available this time (retry on the next tick). }
    function Grab(Dst: PByte): Boolean; virtual; abstract;
    function QueryPointer(out X, Y: Integer): Boolean; virtual; abstract;
    { True when the cursor shape changed since the last call (ACursor filled). }
    function CursorChanged(out ACursor: TWDCursorImage): Boolean; virtual; abstract;
    { Input: X11 button numbers (1 left, 2 middle, 3 right, 4/5 wheel,
      6/7 horizontal wheel, 8/9 back/forward) and X11 keysyms, as sent by the
      web client. Coordinates are already clamped to the screen. }
    procedure InjectMotion(X, Y: Integer); virtual; abstract;
    procedure InjectButton(AButton: Integer; ADown: Boolean); virtual; abstract;
    procedure InjectKey(AKeySym: LongWord; ADown: Boolean); virtual; abstract;
    { Releases every key/button this source pressed (client left). }
    procedure ReleaseAll; virtual; abstract;
    { Called after a batch of injected events. }
    procedure FlushInput; virtual;
  end;

  { Settings that only some backends use (the others ignore them). }
  TWDHostOptions = record
    Depth: Integer;               // Xvfb colour depth
    DisplayBase: Integer;         // first X display number tried
    XServerCommand, XServerArgs: String;
    // Terminal Services backend
    RdpServer: String;            // '' = 127.0.0.2 (this machine)
    RdpPort: Integer;             // 0 = 3389
    RdpLogoffOnClose: Boolean;    // log the Windows session off when it ends
  end;

  { One session's screen and the processes running on it. }
  TWDDesktopHost = class
  protected
    FWidth, FHeight: Integer;
    FMaxWidth, FMaxHeight: Integer;
    FIsolate: Boolean;
    FHomeDir: String;
    FExtraEnv: TStringList;
    FLastError: String;
    FSessionCommand: String;
    FSystemUser, FSystemDomain, FSystemPassword: String;
    FOnLog: TWDLogProc;
    procedure Log(const S: String);
  public
    constructor Create; virtual;
    destructor Destroy; override;
    procedure ApplyOptions(const AOptions: TWDHostOptions); virtual;
    function Start: Boolean; virtual; abstract;
    procedure Stop; virtual; abstract;
    { False once the screen itself died (the session is then closed). }
    function Running: Boolean; virtual; abstract;
    { Human-readable name of the screen (":101", "WinSta0\wd-..."). }
    function DisplayName: String; virtual; abstract;
    { Runs a command inside the session. The host owns the result. }
    function LaunchApp(const ACommandLine: String;
      AExtraEnv: TStrings = nil): TWDSessionProcess; virtual; abstract;
    { True if at least one launched process is still running. }
    function AnyAppRunning: Boolean; virtual; abstract;
    { Hosts that start the session's main program themselves (from
      SessionCommand, set before Start) return it here after Start; the
      session then uses it instead of LaunchApp(SessionCommand). Default nil. }
    function MainProcess: TWDSessionProcess; virtual;
    { Changes the resolution up to MaxWidth x MaxHeight. Thread-safe.
      Default: not supported. }
    function Resize(AWidth, AHeight: Integer): Boolean; virtual;
    { False if the size is fixed (e.g. the real monitor): the client is told
      not to send resize requests. }
    function SupportsResize: Boolean; virtual;
    { How many sessions of this backend may exist at once (0 = no limit). }
    class function MaxInstances: Integer; virtual;
    procedure CurrentSize(out AWidth, AHeight: Integer); virtual;
    { Called from the capture thread. }
    function CreateFrameSource(ALog: TWDLogProc): TWDFrameSource; virtual; abstract;
    { Cleans up leftovers of servers that died without stopping their
      sessions. Returns how many were cleaned. }
    class function CleanupStale(ALog: TStrings = nil): Integer; virtual;

    { Requested size before Start. }
    property Width: Integer read FWidth write FWidth;
    property Height: Integer read FHeight write FHeight;
    { Largest size Resize may set. 0 = Width/Height (no growing). }
    property MaxWidth: Integer read FMaxWidth write FMaxWidth;
    property MaxHeight: Integer read FMaxHeight write FMaxHeight;
    { Clean environment and private per-session resources for the apps. }
    property IsolateEnvironment: Boolean read FIsolate write FIsolate;
    { If set, becomes the apps' home directory. }
    property HomeDir: String read FHomeDir write FHomeDir;
    { Extra variables (NAME=value) for all apps of this session. }
    property ExtraEnv: TStringList read FExtraEnv;
    property LastError: String read FLastError;
    { The session's main program. Set before Start; only hosts with a
      MainProcess use it. }
    property SessionCommand: String read FSessionCommand write FSessionCommand;
    { OS account the session runs as. Only bkWinTerminalServices uses it
      (required there); the password is wiped once the session started. }
    property SystemUser: String read FSystemUser write FSystemUser;
    property SystemDomain: String read FSystemDomain write FSystemDomain;
    property SystemPassword: String read FSystemPassword write FSystemPassword;
    { Log of the host's own events (any thread). }
    property OnLog: TWDLogProc read FOnLog write FOnLog;
  end;

  TWDDesktopHostClass = class of TWDDesktopHost;

{ bkAuto resolved for this platform. }
function WDResolveBackend(AKind: TWDBackendKind): TWDBackendKind;
{ Host class for a backend, nil if it doesn't exist on this platform. }
function WDDesktopHostClass(AKind: TWDBackendKind): TWDDesktopHostClass;
function WDBackendName(AKind: TWDBackendKind): String;
{ Overwrites the string's memory (unique copy) and empties it. }
procedure WDWipeString(var S: String);

implementation

{$IFDEF UNIX}
uses
  wd_xdisplay;
{$ENDIF}
{$IFDEF WINDOWS}
uses
  wd_windesktop, wd_tshost;
{$ENDIF}

const
  BackendNames: array[TWDBackendKind] of String =
    ('auto', 'xvfb', 'win-console', 'win-hidden-desktop', 'win-ts');

procedure WDWipeString(var S: String);
begin
  if S <> '' then begin
    UniqueString(S);
    FillChar(S[1], Length(S), 0);
  end;
  S := '';
end;

function WDResolveBackend(AKind: TWDBackendKind): TWDBackendKind;
begin
  Result := AKind;
  if Result = bkAuto then
    {$IFDEF UNIX}
    Result := bkXvfb;
    {$ELSE}
    Result := bkWinHiddenDesktop;
    {$ENDIF}
end;

function WDDesktopHostClass(AKind: TWDBackendKind): TWDDesktopHostClass;
begin
  Result := nil;
  {$IFDEF UNIX}
  if WDResolveBackend(AKind) = bkXvfb then Result := TWDXvfbHost;
  {$ENDIF}
  {$IFDEF WINDOWS}
  case WDResolveBackend(AKind) of
    bkWinConsole: Result := TWDWinConsoleHost;
    bkWinHiddenDesktop: Result := TWDWinHiddenHost;
    bkWinTerminalServices: Result := TWDTSHost;
  end;
  {$ENDIF}
end;

function WDBackendName(AKind: TWDBackendKind): String;
begin
  Result := BackendNames[AKind];
end;

{ TWDFrameSource }

constructor TWDFrameSource.Create(ALog: TWDLogProc);
begin
  inherited Create;
  FLog := ALog;
end;

procedure TWDFrameSource.Log(const S: String);
begin
  if Assigned(FLog) then FLog(S);
end;

procedure TWDFrameSource.FlushInput;
begin
end;

{ TWDDesktopHost }

constructor TWDDesktopHost.Create;
begin
  inherited Create;
  FWidth := 1280;
  FHeight := 720;
  FIsolate := True;
  FExtraEnv := TStringList.Create;
end;

destructor TWDDesktopHost.Destroy;
begin
  WDWipeString(FSystemPassword);
  FExtraEnv.Free;
  inherited Destroy;
end;

procedure TWDDesktopHost.Log(const S: String);
begin
  if Assigned(FOnLog) then FOnLog(S);
end;

function TWDSessionProcess.ProcessId: Cardinal;
begin
  Result := 0;
end;

function TWDDesktopHost.MainProcess: TWDSessionProcess;
begin
  Result := nil;
end;

procedure TWDDesktopHost.ApplyOptions(const AOptions: TWDHostOptions);
begin
end;

function TWDDesktopHost.Resize(AWidth, AHeight: Integer): Boolean;
begin
  FLastError := 'Resizing not supported';
  Result := False;
end;

function TWDDesktopHost.SupportsResize: Boolean;
begin
  Result := True;
end;

class function TWDDesktopHost.MaxInstances: Integer;
begin
  Result := 0;
end;

procedure TWDDesktopHost.CurrentSize(out AWidth, AHeight: Integer);
begin
  AWidth := FWidth;
  AHeight := FHeight;
end;

class function TWDDesktopHost.CleanupStale(ALog: TStrings): Integer;
begin
  Result := 0;
end;

end.
