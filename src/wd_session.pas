unit wd_session;

{ Sessoes e gerenciador de sessoes do WebDesktop.

  Cada sessao = 1 display virtual (Xvfb) + processos da sessao + 1 thread de
  captura/entrada + N clientes WebSocket assistindo.

  Regras de concorrencia:
  - FLock (gerenciador) protege a lista de sessoes e a tabela de conexoes.
    Quem usa um TWDSession obtido da lista o faz segurando FLock, assim o
    housekeeping nao libera a sessao no meio do uso.
  - A sessao e encerrada (Shutdown) FORA do FLock e so depois removida da
    lista e liberada.
  - A captura nunca toma FLock (sem inversao de ordem de locks). }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, wd_auth, wd_xdisplay, wd_capture, wd_protocol;

type
  TWDSessionState = (ssStarting, ssRunning, ssFailed, ssClosed);

  { Politica de criacao de sessoes:
    spShared        - um unico desktop compartilhado por todos
    spPerUser       - um desktop por usuario; reconectar retoma a sessao
    spPerConnection - um desktop novo a cada conexao }
  TWDSessionPolicy = (spShared, spPerUser, spPerConnection);

  TWDSessionEventKind = (sekStarted, sekFailed, sekClosed, sekClientAttached,
                         sekClientDetached);

  TWDSessionInfo = record
    Id: String;
    UserName: String;
    UserId: String;
    DisplayName: String;
    Width, Height: Integer;
    State: TWDSessionState;
    Clients: Integer;
    CreatedAt: TDateTime;
    IdleSeconds: Integer;
  end;
  TWDSessionInfoArray = array of TWDSessionInfo;

  { Abstracao do transporte (implementada pelo TWebDesktopServer). }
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
    FCommand: String;
    FDisplay: TWDVirtualDisplay;
    FCapture: TWDCaptureThread;
    FStarter: TThread;
    FClients: TList;     // anexados a captura
    FPending: TList;     // aguardando a sessao iniciar
    FLock: TRTLCriticalSection;
    FFailReason: String;
    FClosing: Boolean;   // protegido pelo FLock do gerenciador
    FLogoutOnClose: Boolean; // decidido pelo Housekeep
    FMainApp: TObject;   // TProcess do SessionCommand (pertence ao FDisplay)
    FTokens: TStringList; // tokens que anexaram clientes (revogados no logout)
    procedure RunStart;  // executado na thread FStarter
    procedure SendHello(Client: TObject);
    procedure CaptureSend(Client: TObject; const Data: TBytes);
    procedure CaptureLog(const Msg: String);
  public
    constructor Create(AManager: TWDSessionManager; const AAuth: TWDAuthInfo);
    destructor Destroy; override;
    procedure StartAsync;
    procedure AttachClient(Client: TObject);
    procedure DetachClient(Client: TObject);
    procedure HandleInput(Client: TObject; const Ev: TWDInputEvent);
    { ALogout: o cliente volta para a tela de login e os tokens usados nesta
      sessao sao revogados (recarregar a pagina nao recria a sessao). }
    procedure Shutdown(const AReason: String; ALogout: Boolean = False);
    { True quando o programa principal (SessionCommand) terminou. }
    function MainAppExited(out AExitCode: Integer): Boolean;
    function ClientCount: Integer;
    function Info: TWDSessionInfo;
    { Executa um comando adicional dentro do desktop desta sessao. }
    function LaunchApp(const ACommandLine: String): Boolean;

    property Id: String read FId;
    property Auth: TWDAuthInfo read FAuth;
    property State: TWDSessionState read FState;
    property Display: TWDVirtualDisplay read FDisplay;
  end;

  TWDConnection = class
    Handle: TObject;
    SessionId: String;
    UserName: String;
    CanControl: Boolean;  // reservado: conexoes somente-visualizacao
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
    function AcquireSessionLocked(const AInfo: TWDAuthInfo; out Err: String): TWDSession;
    procedure RemoveAndFree(S: TWDSession);
  public
    // configuracao (copiada para cada sessao nova)
    Width, Height, Depth: Integer;
    SessionCommand: String;
    XServerCommand, XServerArgs: String;
    DisplayBase: Integer;
    IsolateSessions: Boolean;          // ambiente/runtime/D-Bus proprios
    UserHomeBase: String;              // '' = HOME real do processo
    MaxFPS, CompressionLevel: Integer;
    Policy: TWDSessionPolicy;
    MaxSessions: Integer;              // 0 = ilimitado
    DisconnectTimeoutSec: Integer;     // <0 = nunca encerrar sessao ociosa
    CloseOnAppExit: Boolean;
    RequireAuth: Boolean;
    AnonymousUser: String;

    constructor Create(ATransport: TWDTransport; ATokens: TWDTokenStore);
    destructor Destroy; override;
    procedure Log(const Msg: String);
    procedure Notify(Kind: TWDSessionEventKind; S: TWDSession);

    // chamados pelo transporte
    procedure ClientConnected(Handle: TObject);
    procedure ClientMessage(Handle: TObject; const Msg: String);
    procedure ClientDisconnected(Handle: TObject);

    // administracao
    function Sessions: TWDSessionInfoArray;
    function CloseSession(const AId: String; const AReason: String = ''): Boolean;
    function LaunchInSession(const AId, ACommandLine: String): Boolean;
    procedure Housekeep;
    procedure CloseAll;

    property OnLog: TWDLogProc read FOnLog write FOnLog;
    property OnSessionEvent: TWDSessionEvent read FOnSessionEvent write FOnSessionEvent;
  end;

implementation

uses
  Process, wd_utils;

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

constructor TWDSession.Create(AManager: TWDSessionManager; const AAuth: TWDAuthInfo);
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
  if (FWidth <= 0) or (FHeight <= 0) then begin
    FWidth := AManager.Width;
    FHeight := AManager.Height;
  end;
  FCommand := AAuth.SessionCommand;
  if FCommand = '' then FCommand := AManager.SessionCommand;

  FDisplay := TWDVirtualDisplay.Create;
  FDisplay.Width := FWidth;
  FDisplay.Height := FHeight;
  FDisplay.Depth := AManager.Depth;
  FDisplay.DisplayBase := AManager.DisplayBase;
  FDisplay.XServerCommand := AManager.XServerCommand;
  FDisplay.XServerArgs := AManager.XServerArgs;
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
  // identidade do usuario web para os apps da sessao (o USER/LOGNAME/UID do
  // SO continuam sendo os do processo servidor)
  if FAuth.UserId = '' then FAuth.UserId := FAuth.UserName;
  FDisplay.ExtraEnv.Values['WEBDESKTOP_USER'] := FAuth.UserName;
  FDisplay.ExtraEnv.Values['WEBDESKTOP_UID'] := FAuth.UserId;
  FDisplay.ExtraEnv.Values['WEBDESKTOP_SESSION'] := FId;
end;

destructor TWDSession.Destroy;
begin
  Shutdown('');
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
  // TODO (multiusuario real): quando FAuth.SystemUser <> '', iniciar Xvfb e a
  // sessao com as credenciais desse usuario do SO (setuid/PAM/systemd-run).
  if not FDisplay.Start then begin
    FFailReason := 'Falha ao iniciar o display virtual: ' + FDisplay.LastError;
    FManager.Log(FFailReason);
  end
  else if FCommand <> '' then begin
    FMainApp := FDisplay.LaunchApp(FCommand);
    if FMainApp = nil then begin
      FFailReason := FDisplay.LastError;
      FManager.Log(FFailReason);
    end;
  end;

  EnterCriticalSection(FLock);
  try
    if FFailReason <> '' then begin
      FState := ssFailed;
      for i := 0 to FPending.Count - 1 do begin
        FManager.FTransport.SendText(TObject(FPending[i]),
          '{"t":"error","msg":"' + JSONEscape(FFailReason) + '"}');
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
    '{"t":"hello","session":"%s","user":"%s","uid":"%s","display":"%s","w":%d,"h":%d}',
    [FId, JSONEscape(FAuth.UserName), JSONEscape(FAuth.UserId), FDisplay.DisplayName,
     FWidth, FHeight]));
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
          '{"t":"error","msg":"' + JSONEscape('Sessao indisponivel: ' + FFailReason) + '"}');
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
  // garante que a captura nao use mais o Client depois daqui
  if Assigned(FCapture) then
    FCapture.RemoveClient(Client);
end;

procedure TWDSession.HandleInput(Client: TObject; const Ev: TWDInputEvent);
begin
  if (FState <> ssRunning) or (FCapture = nil) then Exit;
  case Ev.Kind of
    ikRefresh: FCapture.RequestKeyFrame(Client);
    ikMotion, ikButton, ikKey: FCapture.PostInput(Ev);
    ikResize: ; // TODO: RandR no Xvfb / recriar display com nova resolucao
  end;
end;

function TWDSession.MainAppExited(out AExitCode: Integer): Boolean;
begin
  AExitCode := 0;
  Result := (FMainApp <> nil) and not TProcess(FMainApp).Running;
  if Result then AExitCode := TProcess(FMainApp).ExitStatus;
end;

procedure TWDSession.Shutdown(const AReason: String; ALogout: Boolean);
var
  i: Integer;
  Msg: String;
begin
  if Assigned(FStarter) then begin
    FStarter.WaitFor;
    FreeAndNil(FStarter);
  end;
  // 1) para a captura: nenhum envio a clientes a partir daqui
  if Assigned(FCapture) then begin
    FCapture.Stop;
    FCapture.WaitFor;
  end;
  // 2) avisa e fecha clientes (sob FLock: DetachClient aguarda, cliente vivo)
  Msg := '{"t":"bye","reason":"' + JSONEscape(AReason) + '","logout":' +
    BoolToStr(ALogout, 'true', 'false') + '}';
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
  // 3) derruba processos e o X virtual (o FDisplay libera o FMainApp)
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
  out Err: String): TWDSession;
var
  i: Integer;
  S: TWDSession;
begin
  Err := '';
  Result := nil;
  if Policy in [spShared, spPerUser] then
    for i := 0 to FSessions.Count - 1 do begin
      S := TWDSession(FSessions[i]);
      if not (S.State in [ssStarting, ssRunning]) then Continue;
      if (Policy = spShared) or (S.Auth.UserName = AInfo.UserName) then
        Exit(S);
    end;

  if (MaxSessions > 0) and (FSessions.Count >= MaxSessions) then begin
    Err := 'Limite de sessoes atingido';
    Exit;
  end;
  Result := TWDSession.Create(Self, AInfo);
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
  // idempotente: ClientMessage pode ter registrado a conexao antes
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
  Err: String;
  Attached: Boolean;
begin
  if not ParseInputMessage(Msg, Ev) then Exit;
  Attached := False;
  S := nil;
  EnterCriticalSection(FLock);
  try
    // O transporte esvazia a fila de mensagens de uma vez, entao a 1a
    // mensagem de um cliente pode chegar antes do aviso de conexao. Como a
    // mensagem sempre e processada antes do OnTerminate do cliente, um handle
    // desconhecido aqui e um cliente vivo: registra.
    C := RegisterConnectionLocked(Handle);

    if C.SessionId = '' then begin
      // conexao ainda nao autenticada: so aceita 'a <token>'
      if Ev.Kind <> ikAuth then Exit;
      if RequireAuth then begin
        if not FTokens.Validate(Ev.Text, Info) then begin
          FTransport.SendText(Handle, '{"t":"error","auth":true,"msg":"Login expirado ou invalido"}');
          FTransport.CloseClient(Handle);
          Exit;
        end;
      end else begin
        if not FTokens.Validate(Ev.Text, Info) then begin
          Info := Default(TWDAuthInfo);
          Info.UserName := AnonymousUser;
        end;
      end;
      S := AcquireSessionLocked(Info, Err);
      if S = nil then begin
        FTransport.SendText(Handle, '{"t":"error","msg":"' + JSONEscape(Err) + '"}');
        FTransport.CloseClient(Handle);
        Exit;
      end;
      C.SessionId := S.Id;
      C.UserName := Info.UserName;
      if Ev.Text <> '' then S.FTokens.Add(Ev.Text);
      S.AttachClient(Handle);
      Attached := True;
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
  // S ja passou por Shutdown (fora do lock)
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
  Log(Format('Encerrando sessao %s: %s', [AId, AReason]));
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
  ToClose: TStringList;
  Now_: QWord;
  Code: Integer;
begin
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
            if S.ClientCount = 0 then ToClose.AddObject('Falha ao iniciar', S);
          ssRunning:
            if not S.Display.Running then begin
              S.FLogoutOnClose := True;
              ToClose.AddObject('O servidor X da sessao terminou', S);
            end
            else if CloseOnAppExit and S.MainAppExited(Code) then begin
              // so o programa principal conta: apps abertos depois (via
              // LaunchInSession ou pelo proprio usuario) morrem junto
              S.FLogoutOnClose := True;
              ToClose.AddObject(Format('O programa foi encerrado (codigo %d)', [Code]), S);
            end
            else if S.ClientCount > 0 then
              S.FIdleSince := 0
            else if S.FIdleSince = 0 then
              S.FIdleSince := Now_
            else if (DisconnectTimeoutSec >= 0) and
                    (Now_ - S.FIdleSince >= QWord(DisconnectTimeoutSec) * 1000) then
              ToClose.AddObject('Sessao ociosa', S);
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
      // fim do programa/X = logout; ociosa/falha nao: o login continua valido
      S.Shutdown(ToClose[i], S.FLogoutOnClose);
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
      TWDSession(L[i]).Shutdown('Servidor encerrado');
      RemoveAndFree(TWDSession(L[i]));
    end;
  finally
    L.Free;
  end;
end;

end.
