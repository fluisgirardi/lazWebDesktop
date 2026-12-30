unit wd_sessionapp;

{ Forms served at /screen/<class> ("self-process" sessions, option A in
  docs/ARCHITECTURE.md §10) — the parts that need no LCL.

  The same executable plays two roles:
  - master: hosts TWebDesktopServer. Opening http://host/screen/TFormOrders
    creates a session of its own, and the server starts THIS executable
    inside that session's desktop with the class name and an IPC address in
    its environment;
  - session process: WDIsSessionProcess = True. It creates only that form
    (see wd_lclsession.WDRunSessionForm in the webdesktop_lcl package) and
    talks to the master through WDSession (calls + events, see wd_ipc).

  Only classes registered with WDRegisterSessionForm can be opened (anything
  else is 404), so register them in both roles, e.g. in the form unit's
  initialization section.

  Debugging a session process (TWebDesktopServer.DebugSessions): the master
  puts WEBDESKTOP_DEBUG_WAIT=<seconds> in its environment and logs its pid;
  this unit's initialization then waits (before any form or data module is
  created) until a debugger attaches, e.g. a second Lazarus window with
  Run > Attach to program, or the time runs out. On Linux it also allows any
  process of the same user to attach (PR_SET_PTRACER): with
  kernel.yama.ptrace_scope = 1 only the parent (the master) could. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, fpjson, wd_ipc
  {$IFDEF LINUX}, BaseUnix, Syscall{$ENDIF};

const
  // environment of a session process (set by the master)
  WD_ENV_FORM    = 'WEBDESKTOP_FORM';
  WD_ENV_IPC     = 'WEBDESKTOP_IPC';      // 127.0.0.1:<port>
  WD_ENV_IPC_KEY = 'WEBDESKTOP_IPC_KEY';
  WD_ENV_WIDTH   = 'WEBDESKTOP_WIDTH';
  WD_ENV_HEIGHT  = 'WEBDESKTOP_HEIGHT';
  { language of the browser that opened the session (BCP 47, e.g. pt-BR;
    unset when unknown); set in every session, desktop or form }
  WD_ENV_LANG    = 'WEBDESKTOP_LANG';
  { seconds to wait for a debugger at startup (debug mode of the master) }
  WD_ENV_DEBUG_WAIT = 'WEBDESKTOP_DEBUG_WAIT';
  WD_ENV_REMOTE_IP  = 'WEBDESKTOP_REMOTE_IP';  // browser address that logged in

type
  { The running session, seen from the session process. }
  TWDSessionClient = class
  private
    FIpc: TWDIpcClient;
    FError: String;
    function GetOnEvent: TWDIpcEvent;
    procedure SetOnEvent(AValue: TWDIpcEvent);
    function GetOnResize: TWDIpcResizeEvent;
    procedure SetOnResize(AValue: TWDIpcResizeEvent);
    function GetOnDisconnect: TNotifyEvent;
    procedure SetOnDisconnect(AValue: TNotifyEvent);
    function GetWidth: Integer;
    function GetHeight: Integer;
  public
    constructor Create;
    destructor Destroy; override;
    { Connects to the master (done once by WDRunSessionForm). }
    function Connect: Boolean;
    function Connected: Boolean;
    { Calls a method registered on the master with RegisterMethod.
      AParams is freed; the result belongs to the caller (nil = null).
      Raises EWDRemoteError (error raised by the handler, timeout, no
      connection). Blocks the calling thread until the answer arrives. }
    function Call(const AMethod: String; AParams: TJSONData = nil;
      ATimeoutMs: Integer = WD_IPC_DEFAULT_TIMEOUT): TJSONData;
    { User of the session. After a successful Connect it is the user the
      master authenticated, received over the keyed IPC handshake
      (IdentityVerified = True). Otherwise (not connected yet, connect
      failed, older master) it falls back to WEBDESKTOP_USER/_UID of the
      environment, which anyone starting the process can set: then
      IdentityVerified = False and it must not be used to log in without a
      password. }
    function UserName: String;
    function UserId: String;
    { Address of the browser that logged in. Over the keyed IPC when
      IdentityVerified; otherwise the WEBDESKTOP_REMOTE_IP variable (which
      anyone starting the process can set: do not trust it then). }
    function RemoteIP: String;
    function IdentityVerified: Boolean;
    function SessionId: String;
    function FormClassName: String;
    { Language of the browser that opened the session (BCP 47, e.g. pt-BR;
      '' = unknown), e.g. to choose the .po of LCLTranslator. }
    function Language: String;
    property LastError: String read FError;
    { Current desktop size (follows the browser window). }
    property Width: Integer read GetWidth;
    property Height: Integer read GetHeight;
    { Main thread; AData is freed after the handler returns. }
    property OnEvent: TWDIpcEvent read GetOnEvent write SetOnEvent;
    property OnResize: TWDIpcResizeEvent read GetOnResize write SetOnResize;
    property OnDisconnect: TNotifyEvent read GetOnDisconnect write SetOnDisconnect;
  end;

{ Registers a form class that may be opened at /screen/<ClassName>. AClass is
  a TFormClass (kept as TClass so this unit doesn't need the LCL). }
procedure WDRegisterSessionForm(AClass: TClass);
{ Case-insensitive; nil when not registered. }
function WDFindSessionForm(const AClassName: String): TClass;
function WDSessionFormCount: Integer;

{ True in a process started by the master to show a /screen/<class> form. }
function WDIsSessionProcess: Boolean;
{ The session (only meaningful when WDIsSessionProcess). }
function WDSession: TWDSessionClient;

{ True while a debugger is attached to this process (Linux: TracerPid in
  /proc/self/status; Windows: IsDebuggerPresent; other systems: False). }
function WDDebuggerAttached: Boolean;
{ Allows a debugger that is not the parent to attach (Linux, Yama), then
  waits up to ATimeoutSec for one. True if attached. Called automatically
  by the initialization of this unit when WEBDESKTOP_DEBUG_WAIT is set. }
function WDWaitForDebugger(ATimeoutSec: Integer): Boolean;

implementation

{$IFDEF LINUX}
const
  PR_SET_PTRACER = $59616D61;           // 'Yama'
  PR_SET_PTRACER_ANY = -1;            // (unsigned long)-1
{$ENDIF}
{$IFDEF WINDOWS}
// not via the Windows unit: it would hide SysUtils.GetEnvironmentVariable
function IsDebuggerPresent: LongBool; stdcall; external 'kernel32' name 'IsDebuggerPresent';
{$ENDIF}

function WDDebuggerAttached: Boolean;
{$IF DEFINED(LINUX)}
var
  F: TextFile;
  L: String;
begin
  Result := False;
  AssignFile(F, '/proc/self/status');
  {$I-}Reset(F);{$I+}
  if IOResult <> 0 then Exit;
  try
    while not EOF(F) do begin
      ReadLn(F, L);
      if Copy(L, 1, 10) = 'TracerPid:' then
        Exit(StrToIntDef(Trim(Copy(L, 11, MaxInt)), 0) <> 0);
    end;
  finally
    CloseFile(F);
  end;
end;
{$ELSEIF DEFINED(WINDOWS)}
begin
  Result := IsDebuggerPresent;
end;
{$ELSE}
begin
  Result := False;
end;
{$ENDIF}

function WDWaitForDebugger(ATimeoutSec: Integer): Boolean;
var
  T0: QWord;
begin
  {$IFDEF LINUX}
  do_syscall(syscall_nr_prctl, PR_SET_PTRACER, PR_SET_PTRACER_ANY);
  {$ENDIF}
  Result := WDDebuggerAttached;
  if Result or (ATimeoutSec <= 0) then Exit;
  {$IF DEFINED(LINUX) or DEFINED(WINDOWS)}
  WriteLn(StdErr, Format('webdesktop: processo %d aguardando o depurador por ate %d s',
    [GetProcessID, ATimeoutSec]));
  T0 := GetTickCount64;
  while not WDDebuggerAttached do begin
    if GetTickCount64 - T0 >= QWord(ATimeoutSec) * 1000 then begin
      WriteLn(StdErr, Format('webdesktop: processo %d seguindo sem depurador', [GetProcessID]));
      Exit(False);
    end;
    Sleep(100);
  end;
  Result := True;
  {$ENDIF}
end;

var
  GForms: TStringList = nil;
  GSession: TWDSessionClient = nil;

procedure WDRegisterSessionForm(AClass: TClass);
begin
  if AClass = nil then Exit;
  if GForms = nil then begin
    GForms := TStringList.Create;
    GForms.Sorted := True;
    GForms.CaseSensitive := False;
    GForms.Duplicates := dupIgnore;
  end;
  GForms.AddObject(AClass.ClassName, TObject(AClass));
end;

function WDFindSessionForm(const AClassName: String): TClass;
var
  i: Integer;
begin
  Result := nil;
  if (GForms = nil) or (AClassName = '') then Exit;
  i := GForms.IndexOf(AClassName);
  if i >= 0 then Result := TClass(GForms.Objects[i]);
end;

function WDSessionFormCount: Integer;
begin
  if GForms = nil then Result := 0 else Result := GForms.Count;
end;

function WDIsSessionProcess: Boolean;
begin
  Result := (GetEnvironmentVariable(WD_ENV_FORM) <> '') and
            (GetEnvironmentVariable(WD_ENV_IPC) <> '');
end;

function WDSession: TWDSessionClient;
begin
  if GSession = nil then GSession := TWDSessionClient.Create;
  Result := GSession;
end;

{ TWDSessionClient }

constructor TWDSessionClient.Create;
begin
  inherited Create;
  FIpc := TWDIpcClient.Create;
end;

destructor TWDSessionClient.Destroy;
begin
  FIpc.Free;
  inherited Destroy;
end;

function TWDSessionClient.Connect: Boolean;
var
  Addr, Host: String;
  P, Port: Integer;
begin
  Result := FIpc.Connected;
  if Result then Exit;
  Addr := GetEnvironmentVariable(WD_ENV_IPC);
  P := LastDelimiter(':', Addr);
  Host := Copy(Addr, 1, P - 1);
  Port := StrToIntDef(Copy(Addr, P + 1, 10), 0);
  if (Host = '') or (Port <= 0) then begin
    FError := 'Endereco IPC invalido: "' + Addr + '"';
    Exit;
  end;
  Result := FIpc.Connect(Host, Port, SessionId,
    GetEnvironmentVariable(WD_ENV_IPC_KEY), FError);
end;

function TWDSessionClient.Connected: Boolean;
begin
  Result := FIpc.Connected;
end;

function TWDSessionClient.Call(const AMethod: String; AParams: TJSONData;
  ATimeoutMs: Integer): TJSONData;
begin
  Result := FIpc.Call(AMethod, AParams, ATimeoutMs);
end;

function TWDSessionClient.UserName: String;
begin
  if FIpc.IdentityVerified then
    Result := FIpc.UserName
  else
    Result := GetEnvironmentVariable('WEBDESKTOP_USER');
end;

function TWDSessionClient.RemoteIP: String;
begin
  if FIpc.IdentityVerified then
    Result := FIpc.RemoteIP
  else
    Result := GetEnvironmentVariable(WD_ENV_REMOTE_IP);
end;

function TWDSessionClient.UserId: String;
begin
  if FIpc.IdentityVerified then
    Result := FIpc.UserId
  else
    Result := GetEnvironmentVariable('WEBDESKTOP_UID');
end;

function TWDSessionClient.IdentityVerified: Boolean;
begin
  Result := FIpc.IdentityVerified;
end;

function TWDSessionClient.SessionId: String;
begin
  Result := GetEnvironmentVariable('WEBDESKTOP_SESSION');
end;

function TWDSessionClient.FormClassName: String;
begin
  Result := GetEnvironmentVariable(WD_ENV_FORM);
end;

function TWDSessionClient.GetWidth: Integer;
begin
  Result := FIpc.Width;
  if Result <= 0 then Result := StrToIntDef(GetEnvironmentVariable(WD_ENV_WIDTH), 0);
end;

function TWDSessionClient.Language: String;
begin
  Result := GetEnvironmentVariable(WD_ENV_LANG);
end;

function TWDSessionClient.GetHeight: Integer;
begin
  Result := FIpc.Height;
  if Result <= 0 then Result := StrToIntDef(GetEnvironmentVariable(WD_ENV_HEIGHT), 0);
end;

function TWDSessionClient.GetOnEvent: TWDIpcEvent;
begin
  Result := FIpc.OnEvent;
end;

procedure TWDSessionClient.SetOnEvent(AValue: TWDIpcEvent);
begin
  FIpc.OnEvent := AValue;
end;

function TWDSessionClient.GetOnResize: TWDIpcResizeEvent;
begin
  Result := FIpc.OnResize;
end;

procedure TWDSessionClient.SetOnResize(AValue: TWDIpcResizeEvent);
begin
  FIpc.OnResize := AValue;
end;

function TWDSessionClient.GetOnDisconnect: TNotifyEvent;
begin
  Result := FIpc.OnDisconnect;
end;

procedure TWDSessionClient.SetOnDisconnect(AValue: TNotifyEvent);
begin
  FIpc.OnDisconnect := AValue;
end;

initialization
  // before the program creates any form or data module: breakpoints set in
  // the IDE right after attaching are hit
  if WDIsSessionProcess and (StrToIntDef(GetEnvironmentVariable(WD_ENV_DEBUG_WAIT), 0) > 0) then
    WDWaitForDebugger(StrToIntDef(GetEnvironmentVariable(WD_ENV_DEBUG_WAIT), 0));

finalization
  FreeAndNil(GSession);
  FreeAndNil(GForms);
end.
