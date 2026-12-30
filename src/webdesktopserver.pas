unit WebDesktopServer;

{ TWebDesktopServer - creates per-user virtual desktops (Xvfb on Linux, see
  wd_backend) and streams them to the browser over HTTP + WebSocket, with
  login and session management.

  Forms of the application itself (LCL masters): register them with
  wd_sessionapp.WDRegisterSessionForm(TFormOrders); http://host/screen/TFormOrders
  then opens a session of its own where this executable shows only that
  form (wd_lclsession.WDRunSessionForm in the .lpr). The form talks to the
  master through RegisterMethod / SendToSession / Broadcast (wd_ipc).

  Minimal usage:
    WD := TWebDesktopServer.Create(Self);
    WD.Width := 1280; WD.Height := 720;
    WD.SessionCommand := 'xterm';
    WD.RequireAuthentication := False;
    WD.Active := True;      // open http://host:8080/

  Runtime requirements (Linux): Xvfb, libXtst, libXfixes, libXrandr, libzstd.

  Threads: syWebSocket delivers messages/connections via TThread.Queue, i.e.
  on the main thread. In LCL applications this is automatic; in console/
  service applications call CheckSynchronize periodically.
  Always activate/deactivate the component from the main thread. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, fphttpserver, HTTPDefs, syWebSocketServer, syconnectedclient,
  sywebsocketcommon, syncobjs, blcksock, fpjson, wd_auth, wd_backend, wd_session,
  wd_protocol, wd_ipc;

type
  EWebDesktopError = class(Exception);

  TWebDesktopServer = class;

  TWDLogEvent = procedure(Sender: TObject; const Msg: String) of object;
  TWDSessionNotifyEvent = procedure(Sender: TObject; Kind: TWDSessionEventKind;
    const Info: TWDSessionInfo) of object;
  { Called on the HTTP thread (must be thread-safe). If Accept = True the login
    is accepted with the data in AInfo, regardless of the Authenticator. }
  TWDAuthenticateEvent = procedure(Sender: TObject; const AUser, APassword: String;
    var AInfo: TWDAuthInfo; var Accept: Boolean) of object;
  { Called on the HTTP thread before the built-in routes; Handled = True stops. }
  TWDHTTPRequestEvent = procedure(Sender: TObject; ARequest: TFPHTTPConnectionRequest;
    AResponse: TFPHTTPConnectionResponse; var Handled: Boolean) of object;

  { TWDSyTransport - connects the session manager to syWebSocket }

  TWDSyTransport = class(TWDTransport)
  public
    procedure SendBinary(Client: TObject; const Data: TBytes); override;
    procedure SendText(Client: TObject; const S: String); override;
    procedure CloseClient(Client: TObject); override;
  end;

  { TWDHTTPThread }

  TWDHTTPThread = class(TThread)
  private
    FOwner: TWebDesktopServer;
    FServer: TFPHTTPServer;
    procedure DoRequest(Sender: TObject; var ARequest: TFPHTTPConnectionRequest;
      var AResponse: TFPHTTPConnectionResponse);
  protected
    procedure Execute; override;
  public
    constructor Create(AOwner: TWebDesktopServer);
    destructor Destroy; override;
    procedure StopServer;
  end;

  { TWDHousekeeper }

  TWDHousekeeper = class(TThread)
  private
    FOwner: TWebDesktopServer;
    FWake: PRTLEvent;
  protected
    procedure Execute; override;
  public
    constructor Create(AOwner: TWebDesktopServer);
    destructor Destroy; override;
    procedure Stop;
  end;

  { TWebDesktopServer }

  TWebDesktopServer = class(TComponent)
  private
    FActive, FStreamedActive: Boolean;
    FHTTPPort, FWebSocketPort: Integer;
    FWebSocketURL: String;
    FWidth, FHeight, FColorDepth: Integer;
    FMaxFPS, FCompressionLevel: Integer;
    FSessionCommand, FXServerCommand, FXServerArgs: String;
    FDisplayBase: Integer;
    FRdpServer: String;
    FRdpPort: Integer;
    FRdpLogoffOnClose: Boolean;
    FBackend: TWDBackendKind;
    FIsolateSessions: Boolean;
    FResolutionMode: TWDResolutionMode;
    FMaxWidth, FMaxHeight: Integer;
    FUserHomeBase: String;
    FSessionPolicy: TWDSessionPolicy;
    FMaxSessions, FDisconnectTimeout: Integer;
    FCloseSessionOnAppExit: Boolean;
    FDebugSessions: TWDDebugSessions;
    FDebugWaitSeconds: Integer;
    FRequireAuthentication: Boolean;
    FAuthenticator: TWDCustomAuthenticator;
    FAnonymousUser: String;
    FTokenLifetime: Integer;
    FClientDir: String;
    FTitle: String;
    FOnLog: TWDLogEvent;
    FOnSessionEvent: TWDSessionNotifyEvent;
    FOnAuthenticate: TWDAuthenticateEvent;
    FOnHTTPRequest: TWDHTTPRequestEvent;

    FTransport: TWDSyTransport;
    FTokens: TWDTokenStore;
    FSessions: TWDSessionManager;
    FWS: TsyWebSocketServer;
    FHTTP: TWDHTTPThread;
    FHousekeeper: TWDHousekeeper;
    FCarriers: TList;
    FCarriersLock: TRTLCriticalSection;
    FLoginFails: TStringList; // ip -> "failures;tick"
    FLoginLock: TRTLCriticalSection;
    FIpc: TWDIpcServer;

    procedure SetActive(AValue: Boolean);
    procedure SetAuthenticator(AValue: TWDCustomAuthenticator);
    procedure Activate;
    procedure CleanupStaleSessions;
    procedure Deactivate;
    procedure WSConnected(Sender: TObject);
    procedure WSDisconnected(Sender: TObject);
    procedure WSMessage(Sender: TObject);
    procedure MgrLog(const Msg: String);
    procedure MgrSessionEvent(Kind: TWDSessionEventKind; const Info: TWDSessionInfo);
    procedure QueueCarrier(C: TObject);
    procedure CarrierDone(C: TObject);
    function LoginBlocked(const IP: String): Boolean;
    procedure LoginFailed(const IP: String);
    procedure LoginSucceeded(const IP: String);
  protected
    procedure Loaded; override;
    procedure Notification(AComponent: TComponent; Operation: TOperation); override;
    function ServeFile(const APath: String; AResponse: TFPHTTPConnectionResponse): Boolean;
    procedure HandleRequest(ARequest: TFPHTTPConnectionRequest;
      AResponse: TFPHTTPConnectionResponse);
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;

    { Validates user/password (Authenticator and/or OnAuthenticate). Thread-safe. }
    function Authenticate(const AUser, APassword: String; out AInfo: TWDAuthInfo): Boolean;
    { Issues a token without a password (SSO / external login integration). }
    function IssueToken(const AInfo: TWDAuthInfo): String;
    procedure RevokeToken(const AToken: String);
    function Sessions: TWDSessionInfoArray;
    function CloseSession(const ASessionId: String; const AReason: String = ''): Boolean;
    function LaunchInSession(const ASessionId, ACommandLine: String): Boolean;

    { ---- /screen/<class> sessions: master <-> session process (wd_ipc) ----
      Methods may be registered before or after activation. Handlers run on
      the main thread; AContext says which session/user is calling. }
    procedure RegisterMethod(const AName: String; AHandler: TWDRemoteMethod);
    procedure UnregisterMethod(const AName: String);
    { Pushes an event to one session's form (OnEvent there). AData is freed.
      False if that session has no connected form. }
    function SendToSession(const ASessionId, AEvent: String; AData: TJSONData = nil): Boolean;
    { Pushes an event to every connected form. AData is freed. }
    procedure Broadcast(const AEvent: String; AData: TJSONData = nil);
  published
    property Active: Boolean read FActive write SetActive default False;
    property HTTPPort: Integer read FHTTPPort write FHTTPPort default 8080;
    property WebSocketPort: Integer read FWebSocketPort write FWebSocketPort default 9080;
    { Public WebSocket URL (e.g. wss://host/wd-ws behind a reverse proxy).
      Empty = ws://<page host>:<WebSocketPort>/ }
    property WebSocketURL: String read FWebSocketURL write FWebSocketURL;
    { Who sets the resolution: rmFixed (Width/Height), rmClientLogin (browser
      at login: URL ?w=&h= or window size) or rmClientDynamic (also follows
      the window as it is resized). A per-user Width/Height pins it. }
    property ResolutionMode: TWDResolutionMode read FResolutionMode write FResolutionMode default rmClientDynamic;
    { Limit for the resolution requested by the client. In rmClientDynamic Xvfb
      allocates the framebuffer at this size (3840x2160x32bpp ~ 32 MB per session). }
    property MaxWidth: Integer read FMaxWidth write FMaxWidth default 3840;
    property MaxHeight: Integer read FMaxHeight write FMaxHeight default 2160;
    { Default resolution (rmFixed, or a client that did not report a size). }
    property Width: Integer read FWidth write FWidth default 1280;
    property Height: Integer read FHeight write FHeight default 720;
    property ColorDepth: Integer read FColorDepth write FColorDepth default 24;
    property MaxFPS: Integer read FMaxFPS write FMaxFPS default 20;
    { zstd level: 1 (fast) .. 19 (smallest). }
    property CompressionLevel: Integer read FCompressionLevel write FCompressionLevel default 1;
    { Command (sh -c) run when each desktop starts: LCL app, WM, DE... }
    property SessionCommand: String read FSessionCommand write FSessionCommand;
    { Platform layer that creates the desktops. bkAuto = Xvfb on Linux.
      If it doesn't exist on this platform (Windows backends: TODO), the
      server still activates (HTTP, login) but refuses to create sessions. }
    property Backend: TWDBackendKind read FBackend write FBackend default bkAuto;
    { Xvfb backend only (ignored by the others; published on every platform
      so forms load everywhere). }
    property XServerCommand: String read FXServerCommand write FXServerCommand;
    property XServerArgs: String read FXServerArgs write FXServerArgs;
    property DisplayBase: Integer read FDisplayBase write FDisplayBase default 100;
    { Terminal Services backend only (bkWinTerminalServices): RDP host the
      sessions log on to ('' = 127.0.0.2, this machine), its port (0 =
      3389), and whether the Windows session is logged off when the web
      session ends (False = only disconnected; the user's next login
      resumes it). }
    property RdpServer: String read FRdpServer write FRdpServer;
    property RdpPort: Integer read FRdpPort write FRdpPort default 0;
    property RdpLogoffOnClose: Boolean read FRdpLogoffOnClose write FRdpLogoffOnClose default True;
    { Each session gets a clean environment and its own XDG_RUNTIME_DIR and
      D-Bus: apps of one session don't "leak" onto another session's desktop. }
    property IsolateSessions: Boolean read FIsolateSessions write FIsolateSessions default True;
    { If set, the HOME of each user's apps is <UserHomeBase>/<user>
      (created from /etc/skel). Empty = the server process's HOME. }
    property UserHomeBase: String read FUserHomeBase write FUserHomeBase;
    property SessionPolicy: TWDSessionPolicy read FSessionPolicy write FSessionPolicy default spPerUser;
    { 0 = unlimited }
    property MaxSessions: Integer read FMaxSessions write FMaxSessions default 0;
    { Seconds a session with no clients survives. -1 = forever. }
    property DisconnectTimeout: Integer read FDisconnectTimeout write FDisconnectTimeout default 300;
    { When the main program (SessionCommand) exits, the whole session is shut
      down (WM and other apps with it) and the user is logged out: the token
      used is revoked and the browser returns to the login screen. }
    property CloseSessionOnAppExit: Boolean read FCloseSessionOnAppExit write FCloseSessionOnAppExit default True;
    { Development: the process of a /screen/<class> session waits up to
      DebugWaitSeconds for a debugger before creating anything, and the log
      shows its pid (attach a second Lazarus window: Run > Attach to
      program). dsAdmins = only sessions of admin users. Keep dsNone in
      production. }
    property DebugSessions: TWDDebugSessions read FDebugSessions write FDebugSessions default dsNone;
    property DebugWaitSeconds: Integer read FDebugWaitSeconds write FDebugWaitSeconds default 120;
    property RequireAuthentication: Boolean read FRequireAuthentication write FRequireAuthentication default True;
    property Authenticator: TWDCustomAuthenticator read FAuthenticator write SetAuthenticator;
    property AnonymousUser: String read FAnonymousUser write FAnonymousUser;
    { Login token lifetime in seconds. }
    property TokenLifetime: Integer read FTokenLifetime write FTokenLifetime default 43200;
    { If set, serves the web client from this directory instead of the embedded one. }
    property ClientDir: String read FClientDir write FClientDir;
    property Title: String read FTitle write FTitle;

    { Events delivered on the main thread. }
    property OnLog: TWDLogEvent read FOnLog write FOnLog;
    property OnSessionEvent: TWDSessionNotifyEvent read FOnSessionEvent write FOnSessionEvent;
    { Events called on the HTTP thread. }
    property OnAuthenticate: TWDAuthenticateEvent read FOnAuthenticate write FOnAuthenticate;
    property OnHTTPRequest: TWDHTTPRequestEvent read FOnHTTPRequest write FOnHTTPRequest;
  end;

implementation

uses
  wd_utils, wd_sessionapp;

{$I wd_clientfiles.inc}

const
  ResolutionModeNames: array[TWDResolutionMode] of String = ('fixed', 'login', 'dynamic');

const
  LOGIN_MAX_FAILS = 5;
  LOGIN_BLOCK_MS = 30000;

type
  { Carries an event to the main thread via TThread.Queue. }
  TWDEventCarrier = class
  public
    Owner: TWebDesktopServer;
    IsLog: Boolean;
    Msg: String;
    Kind: TWDSessionEventKind;
    Info: TWDSessionInfo;
    procedure Fire;
  end;

procedure TWDEventCarrier.Fire;
begin
  try
    if Assigned(Owner) then
      if IsLog then begin
        if Assigned(Owner.FOnLog) then Owner.FOnLog(Owner, Msg);
      end else if Assigned(Owner.FOnSessionEvent) then
        Owner.FOnSessionEvent(Owner, Kind, Info);
  finally
    if Assigned(Owner) then Owner.CarrierDone(Self);
    Free;
  end;
end;

const
  DebugSessionNames: array[TWDDebugSessions] of String = ('nenhuma', 'admins', 'todas');

function JSONStr(const S: String): String; inline;
begin
  Result := '"' + JSONEscape(S) + '"';
end;

{ TWDSyTransport }

procedure TWDSyTransport.SendBinary(Client: TObject; const Data: TBytes);
begin
  TsyConnectedClient(Client).SendBinaryFrame(Data);
end;

procedure TWDSyTransport.SendText(Client: TObject; const S: String);
begin
  TsyConnectedClient(Client).SendMessageFrame(S);
end;

procedure TWDSyTransport.CloseClient(Client: TObject);
begin
  TsyConnectedClient(Client).SendCloseFrame(1000, '');
end;

{ TWDHTTPThread }

constructor TWDHTTPThread.Create(AOwner: TWebDesktopServer);
begin
  FOwner := AOwner;
  FServer := TFPHTTPServer.Create(nil);
  FServer.Port := AOwner.HTTPPort;
  FServer.Threaded := True;
  FServer.AcceptIdleTimeout := 500;
  FServer.OnRequest := @DoRequest;
  FreeOnTerminate := False;
  inherited Create(False);
end;

destructor TWDHTTPThread.Destroy;
begin
  FreeAndNil(FServer);
  inherited Destroy;
end;

procedure TWDHTTPThread.StopServer;
begin
  Terminate;
  try
    FServer.Active := False;
  except
  end;
end;

procedure TWDHTTPThread.Execute;
begin
  try
    FServer.Active := True; // blocks until StopServer
  except
    on E: Exception do
      FOwner.MgrLog('Servidor HTTP: ' + E.Message);
  end;
end;

procedure TWDHTTPThread.DoRequest(Sender: TObject;
  var ARequest: TFPHTTPConnectionRequest; var AResponse: TFPHTTPConnectionResponse);
begin
  try
    FOwner.HandleRequest(ARequest, AResponse);
  except
    on E: Exception do begin
      AResponse.Code := 500;
      AResponse.Content := 'Erro interno';
      FOwner.MgrLog('HTTP ' + ARequest.URL + ': ' + E.Message);
    end;
  end;
  if not AResponse.ContentSent then
    AResponse.SendContent;
end;

{ TWDHousekeeper }

constructor TWDHousekeeper.Create(AOwner: TWebDesktopServer);
begin
  FOwner := AOwner;
  FWake := RTLEventCreate;
  FreeOnTerminate := False;
  inherited Create(False);
end;

destructor TWDHousekeeper.Destroy;
begin
  RTLEventDestroy(FWake);
  inherited Destroy;
end;

procedure TWDHousekeeper.Stop;
begin
  Terminate;
  RTLEventSetEvent(FWake);
end;

procedure TWDHousekeeper.Execute;
begin
  while not Terminated do begin
    RTLEventWaitFor(FWake, 500);
    if Terminated then Break;
    try
      FOwner.FSessions.Housekeep;
    except
      on E: Exception do FOwner.MgrLog('Housekeeping: ' + E.Message);
    end;
  end;
end;

{ TWebDesktopServer }

constructor TWebDesktopServer.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  FHTTPPort := 8080;
  FWebSocketPort := 9080;
  FWidth := 1280;
  FHeight := 720;
  FColorDepth := 24;
  FMaxFPS := 20;
  FCompressionLevel := 1;
  FSessionCommand := '';
  FXServerCommand := 'Xvfb';
  FXServerArgs := '-nolisten tcp -noreset';
  FDisplayBase := 100;
  FRdpLogoffOnClose := True;
  FIsolateSessions := True;
  FResolutionMode := rmClientDynamic;
  FMaxWidth := 3840;
  FMaxHeight := 2160;
  FSessionPolicy := spPerUser;
  FDisconnectTimeout := 300;
  FCloseSessionOnAppExit := True;
  FDebugWaitSeconds := 120;
  FRequireAuthentication := True;
  FAnonymousUser := 'guest';
  FTokenLifetime := 43200;
  FTitle := 'WebDesktop';
  FCarriers := TList.Create;
  InitCriticalSection(FCarriersLock);
  FLoginFails := TStringList.Create;
  InitCriticalSection(FLoginLock);
  FIpc := TWDIpcServer.Create;
end;

destructor TWebDesktopServer.Destroy;
var
  i: Integer;
begin
  Deactivate;
  EnterCriticalSection(FCarriersLock);
  try
    for i := 0 to FCarriers.Count - 1 do begin
      TThread.RemoveQueuedEvents(@TWDEventCarrier(FCarriers[i]).Fire);
      TWDEventCarrier(FCarriers[i]).Free;
    end;
    FCarriers.Clear;
  finally
    LeaveCriticalSection(FCarriersLock);
  end;
  FCarriers.Free;
  DoneCriticalSection(FCarriersLock);
  FLoginFails.Free;
  DoneCriticalSection(FLoginLock);
  FIpc.Free;
  inherited Destroy;
end;

procedure TWebDesktopServer.Loaded;
begin
  inherited Loaded;
  if FStreamedActive then
    SetActive(True);
end;

procedure TWebDesktopServer.Notification(AComponent: TComponent; Operation: TOperation);
begin
  inherited Notification(AComponent, Operation);
  if (Operation = opRemove) and (AComponent = FAuthenticator) then
    FAuthenticator := nil;
end;

procedure TWebDesktopServer.SetAuthenticator(AValue: TWDCustomAuthenticator);
begin
  if FAuthenticator = AValue then Exit;
  if Assigned(FAuthenticator) then FAuthenticator.RemoveFreeNotification(Self);
  FAuthenticator := AValue;
  if Assigned(FAuthenticator) then FAuthenticator.FreeNotification(Self);
end;

procedure TWebDesktopServer.SetActive(AValue: Boolean);
begin
  if csLoading in ComponentState then begin
    FStreamedActive := AValue;
    Exit;
  end;
  if csDesigning in ComponentState then begin
    FActive := AValue; // don't start servers inside the IDE
    Exit;
  end;
  if AValue = FActive then Exit;
  if AValue then Activate else Deactivate;
end;

procedure CheckPortFree(APort: Integer; AReuse: Boolean; const AWhat: String);
var
  S: TTCPBlockSocket;
begin
  // syWebSocket binds without SO_REUSEADDR and doesn't report failure (stays
  // "active" without listening). Check first to give a clear error.
  {$IFDEF WINDOWS}
  // On Windows SO_REUSEADDR lets a bind succeed on a port another socket is
  // listening on, so the check would always pass: test without it. (A port
  // in TIME_WAIT can normally be bound again on Windows anyway.)
  AReuse := False;
  {$ENDIF}
  S := TTCPBlockSocket.Create;
  try
    S.CreateSocket;
    if AReuse then S.EnableReuse(True);
    S.Bind('0.0.0.0', IntToStr(APort));
    if S.LastError <> 0 then
      raise EWebDesktopError.CreateFmt('Porta %d (%s) indisponivel: %s%s',
        [APort, AWhat, S.LastErrorDesc, {$IFDEF UNIX}BoolToStr(AReuse, '',
         ' (se acabou de ser usada, aguarde ~60s pelo TIME_WAIT)'){$ELSE}''{$ENDIF}]);
  finally
    S.Free;
  end;
end;

procedure TWebDesktopServer.CleanupStaleSessions;
var
  L: TStringList;
  i: Integer;
begin
  if WDDesktopHostClass(FBackend) = nil then Exit;
  L := TStringList.Create;
  try
    WDDesktopHostClass(FBackend).CleanupStale(L);
    for i := 0 to L.Count - 1 do MgrLog(L[i]);
  finally
    L.Free;
  end;
end;

procedure TWebDesktopServer.Activate;
begin
  if FHTTPPort = FWebSocketPort then
    raise EWebDesktopError.Create('HTTPPort e WebSocketPort devem ser diferentes');
  CheckPortFree(FHTTPPort, True, 'HTTP');
  CheckPortFree(FWebSocketPort, False, 'WebSocket');
  CleanupStaleSessions;

  FTransport := TWDSyTransport.Create;
  FTokens := TWDTokenStore.Create;
  FTokens.LifetimeSec := FTokenLifetime;
  FSessions := TWDSessionManager.Create(FTransport, FTokens);
  with FSessions do begin
    Width := FWidth;
    Height := FHeight;
    Depth := FColorDepth;
    SessionCommand := FSessionCommand;
    XServerCommand := FXServerCommand;
    XServerArgs := FXServerArgs;
    DisplayBase := FDisplayBase;
    RdpServer := FRdpServer;
    RdpPort := FRdpPort;
    RdpLogoffOnClose := FRdpLogoffOnClose;
    Backend := FBackend;
    IsolateSessions := FIsolateSessions;
    ResolutionMode := FResolutionMode;
    MaxWidth := EnsureRangeInt(FMaxWidth, WD_MIN_WIDTH, 16384);
    MaxHeight := EnsureRangeInt(FMaxHeight, WD_MIN_HEIGHT, 16384);
    UserHomeBase := FUserHomeBase;
    MaxFPS := FMaxFPS;
    CompressionLevel := FCompressionLevel;
    Policy := FSessionPolicy;
    MaxSessions := FMaxSessions;
    DisconnectTimeoutSec := FDisconnectTimeout;
    CloseOnAppExit := FCloseSessionOnAppExit;
    DebugSessions := FDebugSessions;
    DebugWaitSec := FDebugWaitSeconds;
    RequireAuth := FRequireAuthentication;
    AnonymousUser := FAnonymousUser;
    OnLog := @MgrLog;
    OnSessionEvent := @MgrSessionEvent;
  end;
  // forms of this executable (/screen/<class>) need the IPC with their process
  if WDSessionFormCount > 0 then begin
    if FIpc.Start(0) then begin
      FSessions.Ipc := FIpc;
      MgrLog(Format('Telas exportadas: %d (IPC em 127.0.0.1:%d)',
        [WDSessionFormCount, FIpc.Port]));
      if FDebugSessions <> dsNone then
        MgrLog(Format('AVISO: modo de depuracao das telas ativo (%s): cada processo ' +
          'de tela espera o depurador por ate %d s', [DebugSessionNames[FDebugSessions],
          FDebugWaitSeconds]));
    end else
      MgrLog('AVISO: falha ao iniciar o IPC: /screen/<classe> indisponivel');
  end;

  FWS := TsyWebSocketServer.Create(FWebSocketPort);
  FWS.OnClientConnected := @WSConnected;
  FWS.OnClientDisconnected := @WSDisconnected;
  FWS.OnMessage := @WSMessage;
  FWS.Start;

  FHTTP := TWDHTTPThread.Create(Self);
  FHousekeeper := TWDHousekeeper.Create(Self);
  FActive := True;
  MgrLog(Format('WebDesktop ativo: http://0.0.0.0:%d/ (websocket %d)',
    [FHTTPPort, FWebSocketPort]));
  if WDDesktopHostClass(FBackend) = nil then
    MgrLog(Format('AVISO: backend "%s" nao disponivel nesta plataforma: ' +
      'login funciona, mas nenhuma sessao pode ser criada',
      [WDBackendName(WDResolveBackend(FBackend))]));
end;

procedure TWebDesktopServer.Deactivate;
var
  T0: QWord;
  L: TClientList;
  Cl: TsyConnectedClient;
  Remaining: Integer;
begin
  if not FActive and (FWS = nil) then Exit;
  FActive := False;

  // 1) stop accepting logins and housekeeping
  if Assigned(FHTTP) then begin
    FHTTP.StopServer;
    FHTTP.WaitFor;
    FreeAndNil(FHTTP);
  end;
  if Assigned(FHousekeeper) then begin
    FHousekeeper.Stop;
    FHousekeeper.WaitFor;
    FreeAndNil(FHousekeeper);
  end;

  // 2) shut down sessions (capture, clients, Xvfb)
  if Assigned(FSessions) then
    FSessions.CloseAll;
  FIpc.Stop;

  // 3) close the remaining connections and wait for their OnTerminate (which
  //    runs via Synchronize on the main thread and references FWS) before freeing FWS
  if Assigned(FWS) then begin
    L := FWS.LockedClientList.LockList;
    try
      for Cl in L do Cl.TerminateThread;
    finally
      FWS.LockedClientList.UnlockList;
    end;
    T0 := GetTickCount64;
    repeat
      if GetCurrentThreadId = MainThreadID then CheckSynchronize(20) else Sleep(20);
      L := FWS.LockedClientList.LockList;
      try
        Remaining := L.Count;
      finally
        FWS.LockedClientList.UnlockList;
      end;
    until (Remaining = 0) or (GetTickCount64 - T0 > 5000);
    FWS.OnClientConnected := nil;
    FWS.OnClientDisconnected := nil;
    FWS.OnMessage := nil;
    FWS.TerminateThread;
    FWS.WaitFor;
    FreeAndNil(FWS);
  end;

  FreeAndNil(FSessions);
  FreeAndNil(FTokens);
  FreeAndNil(FTransport);
  MgrLog('WebDesktop parado');
end;

procedure TWebDesktopServer.WSConnected(Sender: TObject);
begin
  if Assigned(FSessions) then FSessions.ClientConnected(Sender);
end;

procedure TWebDesktopServer.WSDisconnected(Sender: TObject);
begin
  if Assigned(FSessions) then FSessions.ClientDisconnected(Sender);
end;

procedure TWebDesktopServer.WSMessage(Sender: TObject);
var
  Rec: TMessageRecord;
begin
  if not Assigned(FWS) or not Assigned(FSessions) then Exit;
  while FWS.MessageQueue.TotalItemsPushed <> FWS.MessageQueue.TotalItemsPopped do begin
    if FWS.MessageQueue.PopItemTimeout(Rec, 10) <> wrSignaled then Break;
    if Rec.Opcode = optText then
      FSessions.ClientMessage(TObject(Rec.Sender), Rec.Message);
  end;
end;

procedure TWebDesktopServer.QueueCarrier(C: TObject);
begin
  EnterCriticalSection(FCarriersLock);
  try
    FCarriers.Add(C);
  finally
    LeaveCriticalSection(FCarriersLock);
  end;
  TThread.Queue(nil, @TWDEventCarrier(C).Fire);
end;

procedure TWebDesktopServer.CarrierDone(C: TObject);
begin
  EnterCriticalSection(FCarriersLock);
  try
    FCarriers.Remove(C);
  finally
    LeaveCriticalSection(FCarriersLock);
  end;
end;

procedure TWebDesktopServer.MgrLog(const Msg: String);
var
  C: TWDEventCarrier;
begin
  if not Assigned(FOnLog) then Exit;
  C := TWDEventCarrier.Create;
  C.Owner := Self;
  C.IsLog := True;
  C.Msg := FormatDateTime('hh:nn:ss ', Now) + Msg;
  QueueCarrier(C);
end;

procedure TWebDesktopServer.MgrSessionEvent(Kind: TWDSessionEventKind;
  const Info: TWDSessionInfo);
var
  C: TWDEventCarrier;
begin
  if not Assigned(FOnSessionEvent) then Exit;
  C := TWDEventCarrier.Create;
  C.Owner := Self;
  C.Kind := Kind;
  C.Info := Info;
  QueueCarrier(C);
end;

function TWebDesktopServer.LoginBlocked(const IP: String): Boolean;
var
  i, Fails: Integer;
  S: String;
  Tick: QWord;
begin
  Result := False;
  EnterCriticalSection(FLoginLock);
  try
    i := FLoginFails.IndexOfName(IP);
    if i < 0 then Exit;
    S := FLoginFails.ValueFromIndex[i];
    Fails := StrToIntDef(Copy(S, 1, Pos(';', S) - 1), 0);
    Tick := StrToQWordDef(Copy(S, Pos(';', S) + 1, 30), 0);
    if GetTickCount64 - Tick > LOGIN_BLOCK_MS then
      FLoginFails.Delete(i)
    else
      Result := Fails >= LOGIN_MAX_FAILS;
  finally
    LeaveCriticalSection(FLoginLock);
  end;
end;

procedure TWebDesktopServer.LoginFailed(const IP: String);
var
  i, Fails: Integer;
begin
  EnterCriticalSection(FLoginLock);
  try
    i := FLoginFails.IndexOfName(IP);
    Fails := 0;
    if i >= 0 then
      Fails := StrToIntDef(Copy(FLoginFails.ValueFromIndex[i], 1,
        Pos(';', FLoginFails.ValueFromIndex[i]) - 1), 0);
    FLoginFails.Values[IP] := IntToStr(Fails + 1) + ';' + IntToStr(GetTickCount64);
  finally
    LeaveCriticalSection(FLoginLock);
  end;
end;

procedure TWebDesktopServer.LoginSucceeded(const IP: String);
var
  i: Integer;
begin
  EnterCriticalSection(FLoginLock);
  try
    i := FLoginFails.IndexOfName(IP);
    if i >= 0 then FLoginFails.Delete(i);
  finally
    LeaveCriticalSection(FLoginLock);
  end;
end;

function TWebDesktopServer.Authenticate(const AUser, APassword: String;
  out AInfo: TWDAuthInfo): Boolean;
begin
  AInfo := Default(TWDAuthInfo);
  AInfo.UserName := AUser;
  Result := False;
  if AUser = '' then Exit;
  if Assigned(FAuthenticator) then
    Result := FAuthenticator.Authenticate(AUser, APassword, AInfo);
  if Assigned(FOnAuthenticate) then
    FOnAuthenticate(Self, AUser, APassword, AInfo, Result);
end;

function TWebDesktopServer.IssueToken(const AInfo: TWDAuthInfo): String;
begin
  if not Assigned(FTokens) then
    raise Exception.Create('TWebDesktopServer inativo');
  Result := FTokens.Issue(AInfo);
end;

procedure TWebDesktopServer.RevokeToken(const AToken: String);
begin
  if Assigned(FTokens) then FTokens.Revoke(AToken);
end;

function TWebDesktopServer.Sessions: TWDSessionInfoArray;
begin
  if Assigned(FSessions) then Result := FSessions.Sessions else Result := nil;
end;

function TWebDesktopServer.CloseSession(const ASessionId: String;
  const AReason: String): Boolean;
begin
  Result := Assigned(FSessions) and FSessions.CloseSession(ASessionId, AReason);
end;

function TWebDesktopServer.LaunchInSession(const ASessionId,
  ACommandLine: String): Boolean;
begin
  Result := Assigned(FSessions) and FSessions.LaunchInSession(ASessionId, ACommandLine);
end;

procedure TWebDesktopServer.RegisterMethod(const AName: String;
  AHandler: TWDRemoteMethod);
begin
  FIpc.RegisterMethod(AName, AHandler);
end;

procedure TWebDesktopServer.UnregisterMethod(const AName: String);
begin
  FIpc.UnregisterMethod(AName);
end;

function TWebDesktopServer.SendToSession(const ASessionId, AEvent: String;
  AData: TJSONData): Boolean;
begin
  Result := FIpc.SendToSession(ASessionId, AEvent, AData);
end;

procedure TWebDesktopServer.Broadcast(const AEvent: String; AData: TJSONData);
begin
  FIpc.Broadcast(AEvent, AData);
end;

function TWebDesktopServer.ServeFile(const APath: String;
  AResponse: TFPHTTPConnectionResponse): Boolean;

  procedure Put(const Data; Size: Integer; const Mime: String);
  var
    S: String;
  begin
    SetString(S, PChar(@Data), Size);
    AResponse.ContentType := Mime;
    AResponse.Content := S;
  end;

var
  FileName, FN: String;
begin
  Result := True;
  FileName := APath;
  if (FileName = '/') or (FileName = '') then FileName := '/index.html';
  Delete(FileName, 1, 1);
  // plain names only: no subdirectories or '..'
  if (Pos('/', FileName) > 0) or (Pos('..', FileName) > 0) or (Pos('\', FileName) > 0) then
    Exit(False);

  if FClientDir <> '' then begin
    FN := IncludeTrailingPathDelimiter(FClientDir) + FileName;
    if not FileExists(FN) then Exit(False);
    with TStringList.Create do
    try
      LoadFromFile(FN);
      AResponse.Content := Text;
    finally
      Free;
    end;
    if ExtractFileExt(FileName) = '.html' then AResponse.ContentType := 'text/html; charset=utf-8'
    else if ExtractFileExt(FileName) = '.js' then AResponse.ContentType := 'application/javascript; charset=utf-8'
    else AResponse.ContentType := 'application/octet-stream';
    Exit;
  end;

  case FileName of
    'index.html':    Put(WDC_INDEX_HTML, SizeOf(WDC_INDEX_HTML), 'text/html; charset=utf-8');
    'webdesktop.js': Put(WDC_WEBDESKTOP_JS, SizeOf(WDC_WEBDESKTOP_JS), 'application/javascript; charset=utf-8');
    'fzstd.js':      Put(WDC_FZSTD_JS, SizeOf(WDC_FZSTD_JS), 'application/javascript; charset=utf-8');
  else
    Result := False;
  end;
end;

procedure TWebDesktopServer.HandleRequest(ARequest: TFPHTTPConnectionRequest;
  AResponse: TFPHTTPConnectionResponse);
var
  Path, Token, User, Pass, IP, Js: String;
  Handled: Boolean;
  Info: TWDAuthInfo;
  List: TWDSessionInfoArray;
  i: Integer;

  procedure Json(Code: Integer; const Body: String);
  begin
    AResponse.Code := Code;
    AResponse.ContentType := 'application/json; charset=utf-8';
    AResponse.SetCustomHeader('Cache-Control', 'no-store');
    AResponse.Content := Body;
  end;

  function BearerToken: String;
  begin
    Result := ARequest.GetCustomHeader('Authorization');
    if Copy(Result, 1, 7) = 'Bearer ' then
      Result := Copy(Result, 8, MaxInt)
    else begin
      Result := ARequest.ContentFields.Values['token'];
      if Result = '' then Result := ARequest.QueryFields.Values['token'];
    end;
  end;

  function RequireAdmin: Boolean;
  begin
    Result := FTokens.Validate(BearerToken, Info) and Info.IsAdmin;
    if not Result then Json(403, WDHttpErrorJSON(WDReason('access_denied', [])));
  end;

begin
  AResponse.SetCustomHeader('X-Content-Type-Options', 'nosniff');
  Handled := False;
  if Assigned(FOnHTTPRequest) then
    FOnHTTPRequest(Self, ARequest, AResponse, Handled);
  if Handled then Exit;

  Path := ARequest.URL;
  if Pos('?', Path) > 0 then Path := Copy(Path, 1, Pos('?', Path) - 1);
  IP := ARequest.RemoteAddress;

  // liveness probe: the client polls it every few seconds to detect a dead server
  if (Path = '/api/ping') and (ARequest.Method = 'GET') then
    Json(200, '{"ok":true}')

  else if Path = '/api/config' then begin
    Json(200, Format('{"title":%s,"auth":%s,"wsPort":%d,"wsUrl":%s,"version":%d,' +
      '"resolution":%s,"maxW":%d,"maxH":%d}',
      [JSONStr(FTitle), BoolToStr(FRequireAuthentication, 'true', 'false'),
       FWebSocketPort, JSONStr(FWebSocketURL), WD_PROTOCOL_VERSION,
       JSONStr(ResolutionModeNames[FResolutionMode]), FMaxWidth, FMaxHeight]));
  end

  else if (Path = '/api/login') and (ARequest.Method = 'POST') then begin
    if LoginBlocked(IP) then begin
      Json(429, WDHttpErrorJSON(WDReason('too_many_attempts', [])));
      Exit;
    end;
    User := ARequest.ContentFields.Values['user'];
    Pass := ARequest.ContentFields.Values['password'];
    if Authenticate(User, Pass, Info) then begin
      LoginSucceeded(IP);
      Info.RemoteIP := IP;
      Token := FTokens.Issue(Info);
      MgrLog(Format('Login de "%s" (%s)', [User, IP]));
      Json(200, Format('{"token":%s,"user":%s,"admin":%s}',
        [JSONStr(Token), JSONStr(Info.UserName), BoolToStr(Info.IsAdmin, 'true', 'false')]));
    end else begin
      LoginFailed(IP);
      MgrLog(Format('Login recusado para "%s" (%s)', [User, IP]));
      Json(401, WDHttpErrorJSON(WDReason('bad_login', [])));
    end;
  end

  else if (Path = '/api/logout') and (ARequest.Method = 'POST') then begin
    FTokens.Revoke(BearerToken);
    Json(200, '{}');
  end

  // ---- administration (IsAdmin user token) ----
  else if Path = '/api/sessions' then begin
    if not RequireAdmin then Exit;
    List := FSessions.Sessions;
    Js := '';
    for i := 0 to High(List) do begin
      if Js <> '' then Js := Js + ',';
      Js := Js + Format('{"id":%s,"user":%s,"uid":%s,"display":%s,"w":%d,"h":%d,"state":%d,' +
        '"clients":%d,"created":%s,"idle":%d}',
        [JSONStr(List[i].Id), JSONStr(List[i].UserName), JSONStr(List[i].UserId),
         JSONStr(List[i].DisplayName),
         List[i].Width, List[i].Height, Ord(List[i].State), List[i].Clients,
         JSONStr(FormatDateTime('yyyy-mm-dd"T"hh:nn:ss', List[i].CreatedAt)),
         List[i].IdleSeconds]);
    end;
    Json(200, '[' + Js + ']');
  end

  else if (Path = '/api/sessions/close') and (ARequest.Method = 'POST') then begin
    if not RequireAdmin then Exit;
    if FSessions.CloseSession(ARequest.ContentFields.Values['id'],
         WDReason('closed_by_admin', []), 'Encerrada pelo administrador') then
      Json(200, '{}')
    else
      Json(404, WDHttpErrorJSON(WDReason('session_not_found', [])));
  end

  // a form of this executable in a session of its own: the same client page,
  // with a <base> so its relative URLs still point at the root
  else if (ARequest.Method = 'GET') and (Copy(Path, 1, 8) = '/screen/') then begin
    if Assigned(FSessions.Ipc) and (WDFindSessionForm(Copy(Path, 9, MaxInt)) <> nil) and
       ServeFile('/index.html', AResponse) then begin
      AResponse.Content := StringReplace(AResponse.Content, '<head>',
        '<head><base href="../">', []);
      AResponse.Code := 200;
    end else begin
      AResponse.Code := 404;
      AResponse.Content := 'Not found';
    end;
  end

  else if (ARequest.Method = 'GET') and ServeFile(Path, AResponse) then
    AResponse.Code := 200

  else begin
    AResponse.Code := 404;
    AResponse.Content := 'Not found';
  end;
end;

end.
