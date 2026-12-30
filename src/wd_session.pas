unit wd_session;

{ WebDesktop sessions and session manager.

  Each session = 1 desktop host (wd_backend: an Xvfb on Linux) + session
  processes + 1 capture/input thread + N WebSocket clients watching.

  Concurrency rules:
  - FLock (manager) protects the session list and the connection table.
    Whoever uses a TWDSession taken from the list does so while holding
    FLock, so housekeeping doesn't free the session in the middle of use.
  - The session is shut down (Shutdown) OUTSIDE FLock and only then removed
    from the list and freed.
  - Capture never takes FLock (no lock-order inversion). }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, wd_auth, wd_backend, wd_capture, wd_protocol, wd_ipc;

type
  TWDSessionState = (ssStarting, ssRunning, ssFailed, ssClosed);

  { Session creation policy:
    spShared        - a single desktop shared by everyone
    spPerUser       - one desktop per user; reconnecting resumes the session
    spPerConnection - a new desktop for every connection }
  TWDSessionPolicy = (spShared, spPerUser, spPerConnection);

  { Who sets the desktop resolution:
    rmFixed         - the server's (or the user's) Width/Height
    rmClientLogin   - the browser reports it at login (URL ?w=&h= or window
                      size); it stays fixed afterwards
    rmClientDynamic - like rmClientLogin, and also follows the browser
                      window as it is resized (RandR)
    A Width/Height set for the user (TWDAuthInfo) always pins it. }
  TWDResolutionMode = (rmFixed, rmClientLogin, rmClientDynamic);

  { Debug mode of the /screen/<class> session processes: they wait for a
    debugger at startup (see wd_sessionapp, WDWaitForDebugger).
    dsNone   - off (production)
    dsAdmins - only sessions opened by an admin user
    dsAll    - every form session }
  TWDDebugSessions = (dsNone, dsAdmins, dsAll);

  TWDSessionEventKind = (sekStarted, sekFailed, sekClosed, sekClientAttached,
                         sekClientDetached);

  TWDSessionInfo = record
    Id: String;
    UserName: String;
    UserId: String;
    FormClass: String;     // /screen/<class> session; '' = desktop session
    DisplayName: String;
    Width, Height: Integer;
    State: TWDSessionState;
    Clients: Integer;
    CreatedAt: TDateTime;
    IdleSeconds: Integer;
  end;
  TWDSessionInfoArray = array of TWDSessionInfo;

  { Transport abstraction (implemented by TWebDesktopServer). }
  TWDTransport = class
  public
    procedure SendBinary(Client: TObject; const Data: TBytes); virtual; abstract;
    procedure SendText(Client: TObject; const S: String); virtual; abstract;
    procedure CloseClient(Client: TObject); virtual; abstract;
  end;

  TWDSessionEvent = procedure(Kind: TWDSessionEventKind;
    const Info: TWDSessionInfo) of object;

  TWDSessionManager = class;

  { TWDSession }

  TWDSession = class
  private
    FManager: TWDSessionManager;
    FId: String;
    FAuth: TWDAuthInfo;
    FState: TWDSessionState;
    FCreatedAt: TDateTime;
    FIdleSince: QWord;
    FWidth, FHeight: Integer;
    FFixedSize: Boolean;   // resolution does not follow the client
    FCommand: String;
    FFormClass: String;  // /screen/<class>: runs this executable showing that form
    FDebugWait: Integer; // >0: the form process waits this long for a debugger
    FDisplay: TWDDesktopHost;
    FCapture: TWDCaptureThread;
    FStarter: TThread;
    FClients: TList;     // attached to the capture
    FPending: TList;     // waiting for the session to start
    FLock: TRTLCriticalSection;
    FFailReason: String;
    FClosing: Boolean;   // protected by the manager's FLock
    FLogoutOnClose: Boolean; // decided by Housekeep
    FMainApp: TWDSessionProcess; // SessionCommand (owned by FDisplay)
    FTokens: TStringList; // tokens that attached clients (revoked on logout)
    procedure RunStart;  // runs on the FStarter thread
    procedure SendHello(Client: TObject);
    procedure CaptureSend(Client: TObject; const Data: TBytes);
    procedure CaptureLog(const Msg: String);
  public
    constructor Create(AManager: TWDSessionManager; const AAuth: TWDAuthInfo;
      AReqWidth: Integer = 0; AReqHeight: Integer = 0; const AFormClass: String = '';
      const ALang: String = '');
    destructor Destroy; override;
    procedure StartAsync;
    procedure AttachClient(Client: TObject);
    procedure DetachClient(Client: TObject);
    procedure HandleInput(Client: TObject; const Ev: TWDInputEvent);
    { ALogout: the client goes back to the login screen and the tokens used in
      this session are revoked (reloading the page doesn't recreate the session). }
    procedure Shutdown(const AReason: TWDReason; ALogout: Boolean = False);
    { True when the main program (SessionCommand) has exited. }
    function MainAppExited(out AExitCode: Integer): Boolean;
    function ClientCount: Integer;
    function Info: TWDSessionInfo;
    { Runs an additional command inside this session's desktop. }
    function LaunchApp(const ACommandLine: String): Boolean;
    { Resolution request from the client (honors ResolutionMode). }
    procedure ClientResize(AWidth, AHeight: Integer);

    property Id: String read FId;
    property Auth: TWDAuthInfo read FAuth;
    property State: TWDSessionState read FState;
    property FormClass: String read FFormClass;
    property Display: TWDDesktopHost read FDisplay;
  end;

  TWDConnection = class
    Handle: TObject;
    SessionId: String;
    UserName: String;
    CanControl: Boolean;  // reserved: view-only connections
  end;

  { TWDSessionManager }

  TWDSessionManager = class
  private
    FLock: TRTLCriticalSection;
    FSessions: TList;
    FConnections: TList;
    FTransport: TWDTransport;
    FTokens: TWDTokenStore;
    FOnLog: TWDLogProc;
    FOnSessionEvent: TWDSessionEvent;
    function FindConnection(Handle: TObject): TWDConnection;
    function RegisterConnectionLocked(Handle: TObject): TWDConnection;
    function FindSessionLocked(const AId: String): TWDSession;
    function AcquireSessionLocked(const AInfo: TWDAuthInfo; AReqW, AReqH: Integer;
      const AForm, ALang: String; out Err: TWDReason; out ACreated: Boolean): TWDSession;
    procedure RemoveAndFree(S: TWDSession);
  public
    // configuration (copied into each new session)
    Width, Height, Depth: Integer;
    SessionCommand: String;
    Backend: TWDBackendKind;           // bkAuto = the platform's default
    XServerCommand, XServerArgs: String; // Xvfb backend
    DisplayBase: Integer;                // Xvfb backend
    RdpServer: String;                   // Terminal Services backend
    RdpPort: Integer;
    RdpLogoffOnClose: Boolean;
    IsolateSessions: Boolean;          // own environment/runtime/D-Bus
    UserHomeBase: String;              // '' = the process's real HOME
    MaxFPS, CompressionLevel: Integer;
    Policy: TWDSessionPolicy;
    ResolutionMode: TWDResolutionMode;
    MaxWidth, MaxHeight: Integer;      // limit for the resolution requested by the client
    MaxSessions: Integer;              // 0 = unlimited
    DisconnectTimeoutSec: Integer;     // <0 = never close an idle session
    CloseOnAppExit: Boolean;
    DebugSessions: TWDDebugSessions;
    DebugWaitSec: Integer;
    RequireAuth: Boolean;
    AnonymousUser: String;
    { Master<->session IPC (owned by TWebDesktopServer); nil = /screen/<class>
      sessions are not available. }
    Ipc: TWDIpcServer;

    constructor Create(ATransport: TWDTransport; ATokens: TWDTokenStore);
    destructor Destroy; override;
    procedure Log(const Msg: String);
    procedure Notify(Kind: TWDSessionEventKind; S: TWDSession);

    // called by the transport
    procedure ClientConnected(Handle: TObject);
    procedure ClientMessage(Handle: TObject; const Msg: String);
    procedure ClientDisconnected(Handle: TObject);

    // administration
    function Sessions: TWDSessionInfoArray;
    { AReason: text shown in the browser as is ('' = "Session closed",
      translated by the client) }
    function CloseSession(const AId: String; const AReason: String = ''): Boolean; overload;
    function CloseSession(const AId: String; const AReason: TWDReason;
      const ALogText: String = ''): Boolean; overload;
    function LaunchInSession(const AId, ACommandLine: String): Boolean;
    procedure Housekeep;
    procedure CloseAll;

    property OnLog: TWDLogProc read FOnLog write FOnLog;
    property OnSessionEvent: TWDSessionEvent read FOnSessionEvent write FOnSessionEvent;
  end;

implementation

uses
  wd_utils, wd_sessionapp;

{ Command line that starts this same executable inside a session. }
function SelfCommandLine: String;
begin
  {$IFDEF UNIX}
  Result := 'exec ''' + StringReplace(ParamStr(0), '''', '''\''''', [rfReplaceAll]) + '''';
  {$ELSE}
  Result := '"' + ParamStr(0) + '"';
  {$ENDIF}
end;

type
  TWDStarterThread = class(TThread)
  private
    FSession: TWDSession;
  protected
    procedure Execute; override;
  public
    constructor Create(ASession: TWDSession);
  end;

constructor TWDStarterThread.Create(ASession: TWDSession);
begin
  FSession := ASession;
  FreeOnTerminate := False;
  inherited Create(False);
end;

procedure TWDStarterThread.Execute;
begin
  FSession.RunStart;
end;

{ TWDSession }

constructor TWDSession.Create(AManager: TWDSessionManager; const AAuth: TWDAuthInfo;
  AReqWidth: Integer; AReqHeight: Integer; const AFormClass: String;
  const ALang: String);
var
  Opts: TWDHostOptions;
  Ctx: TWDIpcContext;
  Key: String;
begin
  inherited Create;
  FManager := AManager;
  FAuth := AAuth;
  FId := RandomHex(8);
  FState := ssStarting;
  FCreatedAt := Now;
  FClients := TList.Create;
  FPending := TList.Create;
  FTokens := TStringList.Create;
  FTokens.Sorted := True;
  FTokens.Duplicates := dupIgnore;
  InitCriticalSection(FLock);

  FWidth := AAuth.Width;
  FHeight := AAuth.Height;
  FFixedSize := ((FWidth > 0) and (FHeight > 0)) or (AManager.ResolutionMode = rmFixed);
  if (FWidth <= 0) or (FHeight <= 0) then begin
    FWidth := AManager.Width;
    FHeight := AManager.Height;
    if not FFixedSize and (AReqWidth > 0) and (AReqHeight > 0) then begin
      FWidth := EnsureRangeInt(AReqWidth, WD_MIN_WIDTH, AManager.MaxWidth);
      FHeight := EnsureRangeInt(AReqHeight, WD_MIN_HEIGHT, AManager.MaxHeight);
    end;
  end;
  FFormClass := AFormClass;
  if FFormClass <> '' then
    FCommand := SelfCommandLine   // this executable, showing that form
  else begin
    FCommand := AAuth.SessionCommand;
    if FCommand = '' then FCommand := AManager.SessionCommand;
  end;

  // AcquireSessionLocked checked that the backend exists on this platform
  FDisplay := WDDesktopHostClass(AManager.Backend).Create;
  FDisplay.Width := FWidth;
  FDisplay.Height := FHeight;
  Opts := Default(TWDHostOptions);
  Opts.Depth := AManager.Depth;
  Opts.DisplayBase := AManager.DisplayBase;
  Opts.XServerCommand := AManager.XServerCommand;
  Opts.XServerArgs := AManager.XServerArgs;
  Opts.RdpServer := AManager.RdpServer;
  Opts.RdpPort := AManager.RdpPort;
  Opts.RdpLogoffOnClose := AManager.RdpLogoffOnClose;
  FDisplay.ApplyOptions(Opts);
  FDisplay.OnLog := @CaptureLog;
  FDisplay.SessionCommand := FCommand;
  // OS account (Terminal Services backend); the password is only needed to
  // log the session on: the host wipes its copy, the session keeps none
  FDisplay.SystemUser := AAuth.SystemUser;
  FDisplay.SystemDomain := AAuth.SystemDomain;
  FDisplay.SystemPassword := AAuth.SystemPassword;
  WDWipeString(FAuth.SystemPassword);
  if not FFixedSize and (AManager.ResolutionMode = rmClientDynamic) then begin
    // framebuffer at the maximum size so it can grow later
    FDisplay.MaxWidth := AManager.MaxWidth;
    FDisplay.MaxHeight := AManager.MaxHeight;
  end;
  FDisplay.IsolateEnvironment := AManager.IsolateSessions;
  if AAuth.HomeDir <> '' then
    FDisplay.HomeDir := AAuth.HomeDir
  else if AManager.UserHomeBase <> '' then begin
    if AManager.Policy = spShared then
      FDisplay.HomeDir := IncludeTrailingPathDelimiter(AManager.UserHomeBase) + 'shared'
    else
      FDisplay.HomeDir := IncludeTrailingPathDelimiter(AManager.UserHomeBase) +
        SafeFileName(AAuth.UserName);
  end;
  // web user identity for the session's apps (the OS USER/LOGNAME/UID
  // stay those of the server process)
  if FAuth.UserId = '' then FAuth.UserId := FAuth.UserName;
  FDisplay.ExtraEnv.Values['WEBDESKTOP_USER'] := FAuth.UserName;
  FDisplay.ExtraEnv.Values['WEBDESKTOP_UID'] := FAuth.UserId;
  FDisplay.ExtraEnv.Values['WEBDESKTOP_SESSION'] := FId;
  if FAuth.RemoteIP <> '' then
    FDisplay.ExtraEnv.Values[WD_ENV_REMOTE_IP] := FAuth.RemoteIP;
  // language of the browser that opened the session (e.g. pt-BR)
  if ALang <> '' then FDisplay.ExtraEnv.Values[WD_ENV_LANG] := ALang;
  if FFormClass <> '' then begin
    // the session process connects back to the master with this secret
    Key := RandomHex(24);
    Ctx := Default(TWDIpcContext);
    Ctx.SessionId := FId;
    Ctx.UserName := FAuth.UserName;
    Ctx.UserId := FAuth.UserId;
    Ctx.FormClass := FFormClass;
    Ctx.IsAdmin := FAuth.IsAdmin;
    Ctx.RemoteIP := FAuth.RemoteIP;
    AManager.Ipc.AddPeer(Ctx, Key);
    AManager.Ipc.SetPeerSize(FId, FWidth, FHeight);
    FDisplay.ExtraEnv.Values[WD_ENV_FORM] := FFormClass;
    FDisplay.ExtraEnv.Values[WD_ENV_IPC] := '127.0.0.1:' + IntToStr(AManager.Ipc.Port);
    FDisplay.ExtraEnv.Values[WD_ENV_IPC_KEY] := Key;
    FDisplay.ExtraEnv.Values[WD_ENV_WIDTH] := IntToStr(FWidth);
    FDisplay.ExtraEnv.Values[WD_ENV_HEIGHT] := IntToStr(FHeight);
    if (AManager.DebugWaitSec > 0) and ((AManager.DebugSessions = dsAll) or
       ((AManager.DebugSessions = dsAdmins) and FAuth.IsAdmin)) then begin
      FDebugWait := AManager.DebugWaitSec;
      FDisplay.ExtraEnv.Values[WD_ENV_DEBUG_WAIT] := IntToStr(FDebugWait);
    end;
    WDWipeString(Key);
  end;
end;

destructor TWDSession.Destroy;
begin
  Shutdown(WDReason('closed', []));
  FreeAndNil(FDisplay);
  FClients.Free;
  FPending.Free;
  FTokens.Free;
  DoneCriticalSection(FLock);
  inherited Destroy;
end;

procedure TWDSession.StartAsync;
begin
  FStarter := TWDStarterThread.Create(Self);
end;

procedure TWDSession.RunStart;
var
  i: Integer;
begin
  // TODO (real multi-user on Linux/hidden desktops): when FAuth.SystemUser
  // <> '', start the session with that OS user's credentials. The Terminal
  // Services backend already runs the session as SystemUser.
  if not FDisplay.Start then begin
    FFailReason := 'Could not start the virtual display: ' + FDisplay.LastError;
    FManager.Log(FFailReason);
  end
  else begin
    // report the real size: fixed screens (real monitor) have their own,
    // and hosts may adjust the requested one (RDP: even width)
    FDisplay.CurrentSize(FWidth, FHeight);
    if (FFormClass <> '') and Assigned(FManager.Ipc) then
      FManager.Ipc.SetPeerSize(FId, FWidth, FHeight);
    // hosts that started the main program themselves
    FMainApp := FDisplay.MainProcess;
    if (FMainApp <> nil) and (FDisplay.LastError <> '') then
      FManager.Log('AVISO: ' + FDisplay.LastError);
  end;
  if (FFailReason = '') and (FMainApp = nil) and (FCommand <> '') then begin
    FMainApp := FDisplay.LaunchApp(FCommand);
    if FMainApp = nil then begin
      FFailReason := FDisplay.LastError;
      FManager.Log(FFailReason);
    end
    else if FDisplay.LastError <> '' then
      FManager.Log('AVISO: ' + FDisplay.LastError);  // started, with a warning
  end;
  if (FFailReason = '') and (FDebugWait > 0) and (FMainApp <> nil) then
    FManager.Log(Format('DEPURACAO: sessao %s (%s, usuario %s): processo %d aguardando ' +
      'o depurador por ate %d s - anexe com Executar > Anexar ao programa (PID %3:d)',
      [FId, FFormClass, FAuth.UserName, FMainApp.ProcessId, FDebugWait]));

  EnterCriticalSection(FLock);
  try
    if FFailReason <> '' then begin
      FState := ssFailed;
      for i := 0 to FPending.Count - 1 do begin
        FManager.FTransport.SendText(TObject(FPending[i]),
          WDErrorJSON(WDReason('start_failed', [FFailReason])));
        FManager.FTransport.CloseClient(TObject(FPending[i]));
      end;
      FPending.Clear;
    end else begin
      FCapture := TWDCaptureThread.Create(FDisplay, @CaptureSend, @CaptureLog);
      FCapture.MaxFPS := FManager.MaxFPS;
      FCapture.CompressionLevel := FManager.CompressionLevel;
      FCapture.Start;
      FState := ssRunning;
      for i := 0 to FPending.Count - 1 do begin
        FClients.Add(FPending[i]);
        SendHello(TObject(FPending[i]));
        FCapture.AddClient(TObject(FPending[i]));
      end;
      FPending.Clear;
      FManager.Log(Format('Sessao %s (%s) iniciada em %s %dx%d: %s',
        [FId, FAuth.UserName, FDisplay.DisplayName, FWidth, FHeight, FCommand]));
    end;
  finally
    LeaveCriticalSection(FLock);
  end;
  if FState = ssRunning then
    FManager.Notify(sekStarted, Self)
  else
    FManager.Notify(sekFailed, Self);
end;

procedure TWDSession.SendHello(Client: TObject);
begin
  FManager.FTransport.SendText(Client, Format(
    '{"t":"hello","session":"%s","user":"%s","uid":"%s","display":"%s","w":%d,"h":%d,"resize":%s,"form":"%s"}',
    [FId, JSONEscape(FAuth.UserName), JSONEscape(FAuth.UserId), JSONEscape(FDisplay.DisplayName),
     FWidth, FHeight, BoolToStr(not FFixedSize and FDisplay.SupportsResize and
       (FManager.ResolutionMode = rmClientDynamic), 'true', 'false'),
     JSONEscape(FFormClass)]));
end;

procedure TWDSession.CaptureSend(Client: TObject; const Data: TBytes);
begin
  FManager.FTransport.SendBinary(Client, Data);
end;

procedure TWDSession.CaptureLog(const Msg: String);
begin
  FManager.Log(Msg);
end;

procedure TWDSession.AttachClient(Client: TObject);
begin
  EnterCriticalSection(FLock);
  try
    case FState of
      ssStarting:
        FPending.Add(Client);
      ssRunning:
        begin
          FClients.Add(Client);
          SendHello(Client);
          FCapture.AddClient(Client);
        end;
    else
      begin
        FManager.FTransport.SendText(Client,
          WDErrorJSON(WDReason('start_failed', [FFailReason])));
        FManager.FTransport.CloseClient(Client);
        Exit;
      end;
    end;
    FIdleSince := 0;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TWDSession.DetachClient(Client: TObject);
begin
  EnterCriticalSection(FLock);
  try
    FPending.Remove(Client);
    FClients.Remove(Client);
  finally
    LeaveCriticalSection(FLock);
  end;
  // make sure the capture no longer uses Client after this point
  if Assigned(FCapture) then
    FCapture.RemoveClient(Client);
end;

procedure TWDSession.HandleInput(Client: TObject; const Ev: TWDInputEvent);
begin
  if (FState <> ssRunning) or (FCapture = nil) then Exit;
  case Ev.Kind of
    ikRefresh: FCapture.RequestKeyFrame(Client);
    ikMotion, ikButton, ikKey: FCapture.PostInput(Ev);
    ikResize: ClientResize(Ev.A, Ev.B);
  end;
end;

procedure TWDSession.ClientResize(AWidth, AHeight: Integer);
var
  W, H: Integer;
begin
  if FFixedSize or (FManager.ResolutionMode <> rmClientDynamic) or
     not FDisplay.SupportsResize then Exit;
  if (FState <> ssRunning) or (AWidth <= 0) or (AHeight <= 0) then Exit;
  W := EnsureRangeInt(AWidth, WD_MIN_WIDTH, FManager.MaxWidth);
  H := EnsureRangeInt(AHeight, WD_MIN_HEIGHT, FManager.MaxHeight);
  if (W = FWidth) and (H = FHeight) then Exit;
  // the capture detects the new size and sends a keyframe to every client
  if FDisplay.Resize(W, H) then begin
    FWidth := W;
    FHeight := H;
    if (FFormClass <> '') and Assigned(FManager.Ipc) then
      FManager.Ipc.SetPeerSize(FId, W, H);
    FManager.Log(Format('Sessao %s redimensionada para %dx%d', [FId, W, H]));
  end else
    FManager.Log(Format('Sessao %s: falha ao redimensionar para %dx%d: %s',
      [FId, W, H, FDisplay.LastError]));
end;

function TWDSession.MainAppExited(out AExitCode: Integer): Boolean;
begin
  AExitCode := 0;
  Result := (FMainApp <> nil) and not FMainApp.Running;
  if Result then AExitCode := FMainApp.ExitCode;
end;

procedure TWDSession.Shutdown(const AReason: TWDReason; ALogout: Boolean);
var
  i: Integer;
  Msg: String;
begin
  if Assigned(FStarter) then begin
    FStarter.WaitFor;
    FreeAndNil(FStarter);
  end;
  // 1) stop the capture: no more sends to clients from here on
  if Assigned(FCapture) then begin
    FCapture.Stop;
    FCapture.WaitFor;
  end;
  // 2) notify and close clients (under FLock: DetachClient waits, client alive)
  Msg := WDByeJSON(AReason, ALogout);
  if ALogout then
    for i := 0 to FTokens.Count - 1 do
      FManager.FTokens.Revoke(FTokens[i]);
  EnterCriticalSection(FLock);
  try
    for i := 0 to FClients.Count - 1 do begin
      FManager.FTransport.SendText(TObject(FClients[i]), Msg);
      FManager.FTransport.CloseClient(TObject(FClients[i]));
    end;
    FClients.Clear;
    for i := 0 to FPending.Count - 1 do begin
      FManager.FTransport.SendText(TObject(FPending[i]), Msg);
      FManager.FTransport.CloseClient(TObject(FPending[i]));
    end;
    FPending.Clear;
    if FState <> ssFailed then FState := ssClosed;
  finally
    LeaveCriticalSection(FLock);
  end;
  FreeAndNil(FCapture);
  // the session process loses its link to the master (and exits)
  if (FFormClass <> '') and Assigned(FManager.Ipc) then
    FManager.Ipc.RemovePeer(FId);
  // 3) tear down processes and the screen (FDisplay frees FMainApp)
  FMainApp := nil;
  if Assigned(FDisplay) then
    FDisplay.Stop;
end;

function TWDSession.ClientCount: Integer;
begin
  EnterCriticalSection(FLock);
  try
    Result := FClients.Count + FPending.Count;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

function TWDSession.Info: TWDSessionInfo;
begin
  Result.Id := FId;
  Result.UserName := FAuth.UserName;
  Result.UserId := FAuth.UserId;
  Result.FormClass := FFormClass;
  Result.DisplayName := FDisplay.DisplayName;
  Result.Width := FWidth;
  Result.Height := FHeight;
  Result.State := FState;
  Result.Clients := ClientCount;
  Result.CreatedAt := FCreatedAt;
  if FIdleSince = 0 then
    Result.IdleSeconds := 0
  else
    Result.IdleSeconds := (GetTickCount64 - FIdleSince) div 1000;
end;

function TWDSession.LaunchApp(const ACommandLine: String): Boolean;
begin
  Result := (FState = ssRunning) and (FDisplay.LaunchApp(ACommandLine) <> nil);
end;

{ TWDSessionManager }

constructor TWDSessionManager.Create(ATransport: TWDTransport; ATokens: TWDTokenStore);
begin
  inherited Create;
  InitCriticalSection(FLock);
  FSessions := TList.Create;
  FConnections := TList.Create;
  FTransport := ATransport;
  FTokens := ATokens;
  Width := 1280;
  Height := 720;
  Depth := 24;
  XServerCommand := 'Xvfb';
  XServerArgs := '-nolisten tcp -noreset';
  DisplayBase := 100;
  RdpLogoffOnClose := True;
  ResolutionMode := rmClientDynamic;
  MaxWidth := 3840;
  MaxHeight := 2160;
  IsolateSessions := True;
  MaxFPS := 20;
  CompressionLevel := 1;
  Policy := spPerUser;
  DisconnectTimeoutSec := 300;
  AnonymousUser := 'guest';
end;

destructor TWDSessionManager.Destroy;
var
  i: Integer;
begin
  CloseAll;
  for i := 0 to FConnections.Count - 1 do
    TWDConnection(FConnections[i]).Free;
  FConnections.Free;
  FSessions.Free;
  DoneCriticalSection(FLock);
  inherited Destroy;
end;

procedure TWDSessionManager.Log(const Msg: String);
begin
  if Assigned(FOnLog) then FOnLog(Msg);
end;

procedure TWDSessionManager.Notify(Kind: TWDSessionEventKind; S: TWDSession);
begin
  if Assigned(FOnSessionEvent) then FOnSessionEvent(Kind, S.Info);
end;

function TWDSessionManager.FindConnection(Handle: TObject): TWDConnection;
var
  i: Integer;
begin
  for i := 0 to FConnections.Count - 1 do
    if TWDConnection(FConnections[i]).Handle = Handle then
      Exit(TWDConnection(FConnections[i]));
  Result := nil;
end;

function TWDSessionManager.FindSessionLocked(const AId: String): TWDSession;
var
  i: Integer;
begin
  for i := 0 to FSessions.Count - 1 do
    if TWDSession(FSessions[i]).Id = AId then
      Exit(TWDSession(FSessions[i]));
  Result := nil;
end;

function TWDSessionManager.AcquireSessionLocked(const AInfo: TWDAuthInfo;
  AReqW, AReqH: Integer; const AForm, ALang: String; out Err: TWDReason;
  out ACreated: Boolean): TWDSession;
var
  i: Integer;
  S: TWDSession;
begin
  Err := WDCustomReason('');
  Result := nil;
  ACreated := False;
  if AForm <> '' then begin
    // only registered classes, and only when the IPC is running
    if (WDFindSessionForm(AForm) = nil) or (Ipc = nil) or not Ipc.Active then begin
      Err := WDReason('screen_unavailable', [AForm]);
      Exit;
    end;
  end;
  // each /screen/<class> has sessions of its own, apart from the desktop ones
  if Policy in [spShared, spPerUser] then
    for i := 0 to FSessions.Count - 1 do begin
      S := TWDSession(FSessions[i]);
      if not (S.State in [ssStarting, ssRunning]) then Continue;
      if not SameText(S.FormClass, AForm) then Continue;
      if (Policy = spShared) or (S.Auth.UserName = AInfo.UserName) then
        Exit(S);
    end;

  if (MaxSessions > 0) and (FSessions.Count >= MaxSessions) then begin
    Err := WDReason('session_limit', []);
    Exit;
  end;
  if WDDesktopHostClass(Backend) = nil then begin
    Err := WDReason('backend_unavailable', [WDBackendName(WDResolveBackend(Backend))]);
    Exit;
  end;
  if (WDDesktopHostClass(Backend).MaxInstances > 0) and
     (FSessions.Count >= WDDesktopHostClass(Backend).MaxInstances) then begin
    Err := WDReason('backend_max_sessions', [WDBackendName(WDResolveBackend(Backend)),
      IntToStr(WDDesktopHostClass(Backend).MaxInstances)]);
    Exit;
  end;
  if AForm <> '' then
    Result := TWDSession.Create(Self, AInfo, AReqW, AReqH,
      WDFindSessionForm(AForm).ClassName, ALang)   // canonical spelling
  else
    Result := TWDSession.Create(Self, AInfo, AReqW, AReqH, '', ALang);
  ACreated := True;
  FSessions.Add(Result);
  Result.StartAsync;
end;

function TWDSessionManager.RegisterConnectionLocked(Handle: TObject): TWDConnection;
begin
  Result := FindConnection(Handle);
  if Result <> nil then Exit;
  Result := TWDConnection.Create;
  Result.Handle := Handle;
  Result.CanControl := True;
  FConnections.Add(Result);
end;

procedure TWDSessionManager.ClientConnected(Handle: TObject);
begin
  // idempotent: ClientMessage may have registered the connection first
  EnterCriticalSection(FLock);
  try
    RegisterConnectionLocked(Handle);
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TWDSessionManager.ClientMessage(Handle: TObject; const Msg: String);
var
  Ev: TWDInputEvent;
  C: TWDConnection;
  S: TWDSession;
  Info: TWDAuthInfo;
  Err: TWDReason;
  Attached, Created: Boolean;
begin
  if not ParseInputMessage(Msg, Ev) then Exit;
  Attached := False;
  S := nil;
  EnterCriticalSection(FLock);
  try
    // The transport drains the message queue in one go, so a client's 1st
    // message may arrive before the connect notification. Since the
    // message is always processed before the client's OnTerminate, an unknown
    // handle here is a live client: register it.
    C := RegisterConnectionLocked(Handle);

    if C.SessionId = '' then begin
      // connection not authenticated yet: only accepts 'a <token>'
      if Ev.Kind <> ikAuth then Exit;
      if RequireAuth then begin
        if not FTokens.Validate(Ev.Text, Info) then begin
          FTransport.SendText(Handle, WDErrorJSON(WDReason('login_expired', []), True));
          FTransport.CloseClient(Handle);
          Exit;
        end;
      end else begin
        if not FTokens.Validate(Ev.Text, Info) then begin
          Info := Default(TWDAuthInfo);
          Info.UserName := AnonymousUser;
        end;
      end;
      S := AcquireSessionLocked(Info, Ev.A, Ev.B, Ev.Arg, Ev.Lang, Err, Created);
      if S = nil then begin
        Log(Format('Sessao recusada para "%s": %s', [Info.UserName, Err.Text]));
        FTransport.SendText(Handle, WDErrorJSON(Err));
        FTransport.CloseClient(Handle);
        Exit;
      end;
      C.SessionId := S.Id;
      C.UserName := Info.UserName;
      if Ev.Text <> '' then S.FTokens.Add(Ev.Text);
      S.AttachClient(Handle);
      Attached := True;
      // reconnecting to an existing session: adopt the current window size
      if not Created then S.ClientResize(Ev.A, Ev.B);
      Log(Format('Cliente de "%s" anexado a sessao %s', [Info.UserName, S.Id]));
    end else begin
      S := FindSessionLocked(C.SessionId);
      if S = nil then Exit;
      if (Ev.Kind in [ikMotion, ikButton, ikKey]) and not C.CanControl then Exit;
      S.HandleInput(Handle, Ev);
    end;
  finally
    LeaveCriticalSection(FLock);
  end;
  if Attached then Notify(sekClientAttached, S);
end;

procedure TWDSessionManager.ClientDisconnected(Handle: TObject);
var
  C: TWDConnection;
  S: TWDSession;
begin
  S := nil;
  EnterCriticalSection(FLock);
  try
    C := FindConnection(Handle);
    if C = nil then Exit;
    FConnections.Remove(C);
    if C.SessionId <> '' then begin
      S := FindSessionLocked(C.SessionId);
      if S <> nil then begin
        S.DetachClient(Handle);
        Notify(sekClientDetached, S);
      end;
    end;
    C.Free;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

function TWDSessionManager.Sessions: TWDSessionInfoArray;
var
  i: Integer;
begin
  EnterCriticalSection(FLock);
  try
    SetLength(Result, FSessions.Count);
    for i := 0 to FSessions.Count - 1 do
      Result[i] := TWDSession(FSessions[i]).Info;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TWDSessionManager.RemoveAndFree(S: TWDSession);
begin
  // S has already gone through Shutdown (outside the lock)
  EnterCriticalSection(FLock);
  try
    FSessions.Remove(S);
  finally
    LeaveCriticalSection(FLock);
  end;
  Notify(sekClosed, S);
  S.Free;
end;

function TWDSessionManager.CloseSession(const AId: String; const AReason: String): Boolean;
begin
  if AReason = '' then
    Result := CloseSession(AId, WDReason('closed', []))
  else
    Result := CloseSession(AId, WDCustomReason(AReason));
end;

function TWDSessionManager.CloseSession(const AId: String; const AReason: TWDReason;
  const ALogText: String): Boolean;
var
  S: TWDSession;
begin
  EnterCriticalSection(FLock);
  try
    S := FindSessionLocked(AId);
    if (S <> nil) and (S.FClosing or (S.State = ssStarting)) then
      S := nil
    else if S <> nil then
      S.FClosing := True;
  finally
    LeaveCriticalSection(FLock);
  end;
  Result := S <> nil;
  if not Result then Exit;
  if ALogText <> '' then
    Log(Format('Encerrando sessao %s: %s', [AId, ALogText]))
  else
    Log(Format('Encerrando sessao %s: %s', [AId, AReason.Text]));
  S.Shutdown(AReason, True);
  RemoveAndFree(S);
end;

function TWDSessionManager.LaunchInSession(const AId, ACommandLine: String): Boolean;
var
  S: TWDSession;
begin
  EnterCriticalSection(FLock);
  try
    S := FindSessionLocked(AId);
    Result := (S <> nil) and S.LaunchApp(ACommandLine);
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TWDSessionManager.Housekeep;
var
  i: Integer;
  S: TWDSession;
  ToClose: TStringList;     // log text (Portuguese) + session
  Reasons: array of TWDReason;  // what the browser gets, same order
  Now_: QWord;
  Code: Integer;

  procedure Add(S: TWDSession; const ALog: String; const R: TWDReason);
  begin
    ToClose.AddObject(ALog, S);
    SetLength(Reasons, Length(Reasons) + 1);
    Reasons[High(Reasons)] := R;
  end;

begin
  Reasons := nil;
  FTokens.Purge;
  Now_ := GetTickCount64;
  ToClose := TStringList.Create;
  try
    EnterCriticalSection(FLock);
    try
      for i := 0 to FSessions.Count - 1 do begin
        S := TWDSession(FSessions[i]);
        if S.FClosing then Continue;
        case S.State of
          ssStarting: Continue;
          ssFailed, ssClosed:
            if S.ClientCount = 0 then
              Add(S, 'Falha ao iniciar', WDReason('start_failed', [S.FFailReason]));
          ssRunning:
            if not S.Display.Running then begin
              S.FLogoutOnClose := True;
              Add(S, 'O display da sessao terminou (' + S.Display.DisplayName + ')',
                WDReason('display_ended', [S.Display.DisplayName]));
            end
            else if CloseOnAppExit and S.MainAppExited(Code) then begin
              // only the main program counts: apps opened later (via
              // LaunchInSession or by the user) die with it
              S.FLogoutOnClose := True;
              Add(S, Format('O programa foi encerrado (codigo %d)', [Code]),
                WDReason('app_exited', [IntToStr(Code)]));
            end
            else if S.ClientCount > 0 then
              S.FIdleSince := 0
            else if S.FIdleSince = 0 then
              S.FIdleSince := Now_
            else if (DisconnectTimeoutSec >= 0) and
                    (Now_ - S.FIdleSince >= QWord(DisconnectTimeoutSec) * 1000) then
              Add(S, 'Sessao ociosa', WDReason('idle', []));
        end;
      end;
      for i := 0 to ToClose.Count - 1 do
        TWDSession(ToClose.Objects[i]).FClosing := True;
    finally
      LeaveCriticalSection(FLock);
    end;
    for i := 0 to ToClose.Count - 1 do begin
      S := TWDSession(ToClose.Objects[i]);
      Log(Format('Encerrando sessao %s: %s', [S.Id, ToClose[i]]));
      // program/X exit = logout; idle/failure is not: the login stays valid
      S.Shutdown(Reasons[i], S.FLogoutOnClose);
      RemoveAndFree(S);
    end;
  finally
    ToClose.Free;
  end;
end;

procedure TWDSessionManager.CloseAll;
var
  L: TList;
  i: Integer;
begin
  L := TList.Create;
  try
    EnterCriticalSection(FLock);
    try
      L.Assign(FSessions);
    finally
      LeaveCriticalSection(FLock);
    end;
    for i := 0 to L.Count - 1 do begin
      TWDSession(L[i]).Shutdown(WDReason('server_stopped', []));
      RemoveAndFree(TWDSession(L[i]));
    end;
  finally
    L.Free;
  end;
end;

end.
