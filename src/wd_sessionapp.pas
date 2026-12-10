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
  initialization section. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, fpjson, wd_ipc;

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
    function UserName: String;
    function UserId: String;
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

implementation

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
  Result := GetEnvironmentVariable('WEBDESKTOP_USER');
end;

function TWDSessionClient.UserId: String;
begin
  Result := GetEnvironmentVariable('WEBDESKTOP_UID');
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

finalization
  FreeAndNil(GSession);
  FreeAndNil(GForms);
end.
