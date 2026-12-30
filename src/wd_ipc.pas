unit wd_ipc;

(* Master <-> session-process IPC (option A, see docs/ARCHITECTURE.md §10).

  The master (TWebDesktopServer) runs a TWDIpcServer listening on 127.0.0.1
  (ephemeral port). A session process started by the master (a form served
  at /screen/<class>) connects with TWDIpcClient using the address, session id
  and per-session secret it received in its environment, and then:
    - calls named methods registered on the master (request/response);
    - receives events pushed by the master (SendToSession / Broadcast).

  Wire format: frames = u32 little-endian length + UTF-8 JSON object.
    child  -> master  {"t":"hello","session":"..","key":".."}       (first frame)
    master -> child   {"t":"welcome","w":W,"h":H,"user":"..","uid":"..","remote_ip":".."}
                      | {"t":"error","msg":".."}
    child  -> master  {"t":"call","id":N,"m":"method","p":<json>}
    master -> child   {"t":"res","id":N,"r":<json>} | {"t":"res","id":N,"e":"msg"}
    master -> child   {"t":"ev","n":"name","p":<json>}
  Event names starting with '$' are internal ("$size": {"w":..,"h":..}).

  Identity: "user"/"uid" of the welcome are the user the master itself
  authenticated for that session (TWDIpcContext of AddPeer). The child gets
  them only after presenting the session's secret key, so unlike the
  WEBDESKTOP_USER/_UID environment variables they cannot be set by whoever
  starts the process (TWDIpcClient.IdentityVerified).

  Threads:
  - Master: one listener thread + one thread per connection. Method handlers
    run on the MAIN thread (TThread.Synchronize), so they can touch the
    master's forms and data directly. Console masters must call
    CheckSynchronize periodically (they already do for syWebSocket).
  - Child: one reader thread. Events are delivered on the main thread
    (TThread.Queue). Call blocks the calling thread until the answer arrives.

  Ownership: JSON passed to SendToSession/Broadcast/Call is freed by the call;
  JSON returned by Call and by a method handler belongs to the receiver
  (the server frees what a handler returns). *)

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, syncobjs, fpjson, jsonparser, blcksock, synsock;

const
  WD_IPC_MAX_FRAME = 16 * 1024 * 1024;
  WD_IPC_DEFAULT_TIMEOUT = 30000;

type
  EWDRemoteError = class(Exception);

  { Who is calling a method on the master. }
  TWDIpcContext = record
    SessionId: String;
    UserName: String;
    UserId: String;
    FormClass: String;
    IsAdmin: Boolean;
    RemoteIP: String;   // address of the browser that logged in
  end;

  { Master-side method handler; runs on the main thread. AParams is never nil
    (TJSONNull when absent) and is freed after the call; the result (may be
    nil = null) is freed by the server. Raise an exception to return an error
    (only its message is sent). }
  TWDRemoteMethod = function(const AContext: TWDIpcContext;
    AParams: TJSONData): TJSONData of object;

  TWDIpcServer = class;

  { TWDIpcConn - one connected session process (master side) }

  TWDIpcConn = class(TThread)
  private
    FServer: TWDIpcServer;
    FSock: TTCPBlockSocket;
    FWriteLock: TCriticalSection;
    FSessionId: String;
    FCtx: TWDIpcContext;
    // current call, handed to the main thread
    FCallMethod: String;
    FCallParams: TJSONData;
    FCallResult: TJSONData;
    FCallError: String;
    procedure RunCallOnMain;
    function Handshake: Boolean;
  protected
    procedure Execute; override;
  public
    constructor Create(AServer: TWDIpcServer; ASocket: TSocket);
    destructor Destroy; override;
    function SendFrame(const S: String): Boolean;
    procedure Abort;
  end;

  { TWDIpcServer - master side }

  TWDIpcServer = class
  private
    FLock: TCriticalSection;
    FListener: TThread;
    FPort: Integer;
    FMethods: TStringList;        // name -> TWDMethodHolder
    FPeers: TStringList;          // session id -> TWDIpcPeer
    FConns: TList;                // live TWDIpcConn
    function AttachConn(AConn: TWDIpcConn; const ASession, AKey: String;
      out ACtx: TWDIpcContext; out AW, AH: Integer): Boolean;
    procedure DetachConn(AConn: TWDIpcConn);
    function FindMethod(const AName: String): TWDRemoteMethod;
  public
    constructor Create;
    destructor Destroy; override;
    { Starts listening on 127.0.0.1 (APort = 0: ephemeral). }
    function Start(APort: Integer = 0): Boolean;
    { Closes every connection and waits for their threads (main thread:
      pumps CheckSynchronize meanwhile). }
    procedure Stop;
    function Active: Boolean;

    procedure RegisterMethod(const AName: String; AHandler: TWDRemoteMethod);
    procedure UnregisterMethod(const AName: String);

    { A session that may connect (key = its secret). }
    procedure AddPeer(const ACtx: TWDIpcContext; const AKey: String);
    { Forgets the session and closes its connection (the child then exits). }
    procedure RemovePeer(const ASessionId: String);
    { Current session size: stored and pushed as "$size". }
    procedure SetPeerSize(const ASessionId: String; AWidth, AHeight: Integer);
    function PeerConnected(const ASessionId: String): Boolean;

    { Pushes an event; AData is freed. False if the session is not connected. }
    function SendToSession(const ASessionId, AEvent: String; AData: TJSONData = nil): Boolean;
    procedure Broadcast(const AEvent: String; AData: TJSONData = nil);

    property Port: Integer read FPort;
  end;

  TWDIpcEvent = procedure(const AName: String; AData: TJSONData) of object;
  TWDIpcResizeEvent = procedure(AWidth, AHeight: Integer) of object;

  { TWDIpcClient - session-process side }

  TWDIpcClient = class
  private
    FSock: TTCPBlockSocket;
    FReader: TThread;
    FWriteLock: TCriticalSection;
    FCallLock: TCriticalSection;
    FAnswer: TEvent;
    FWaitId: Int64;
    FNextId: Int64;
    FAnswerData: TJSONData;
    FAnswerError: String;
    FAnswered: Boolean;
    FConnected: Boolean;
    FClosing: Boolean;
    FWidth, FHeight: Integer;
    FUserName, FUserId, FRemoteIP: String;
    FIdentityVerified: Boolean;
    FOnEvent: TWDIpcEvent;
    FOnResize: TWDIpcResizeEvent;
    FOnDisconnect: TNotifyEvent;
    FPending: TList;   // queued deliveries (removed from the queue on Destroy)
    FPendingLock: TCriticalSection;
    procedure Deliver(AObj: TObject);
    procedure DeliveryDone(AObj: TObject);
    procedure ReaderDone;
    procedure HandleFrame(J: TJSONObject);
  public
    constructor Create;
    destructor Destroy; override;
    function Connect(const AHost: String; APort: Integer; const ASession,
      AKey: String; out AError: String): Boolean;
    procedure Disconnect;
    { Calls a master method. AParams is freed. Result belongs to the caller
      (nil = JSON null). Raises EWDRemoteError on error/timeout/disconnect. }
    function Call(const AMethod: String; AParams: TJSONData = nil;
      ATimeoutMs: Integer = WD_IPC_DEFAULT_TIMEOUT): TJSONData;
    property Connected: Boolean read FConnected;
    property Width: Integer read FWidth;
    property Height: Integer read FHeight;
    { User the master authenticated for this session, from the welcome
      (valid once Connect succeeded; kept after a disconnect). }
    property UserName: String read FUserName;
    property UserId: String read FUserId;
    { Address of the browser that logged in (from the welcome; '' if unknown). }
    property RemoteIP: String read FRemoteIP;
    { True when the welcome carried the user: the identity came from the
      master over the keyed handshake (False with an older master). }
    property IdentityVerified: Boolean read FIdentityVerified;
    { Main thread. AData is freed after the handler returns. }
    property OnEvent: TWDIpcEvent read FOnEvent write FOnEvent;
    property OnResize: TWDIpcResizeEvent read FOnResize write FOnResize;
    property OnDisconnect: TNotifyEvent read FOnDisconnect write FOnDisconnect;
  end;

{ Frame helpers (shared by both sides). }
function WDIpcReadFrame(ASock: TTCPBlockSocket; ATimeoutMs: Integer;
  out AObj: TJSONObject): Boolean;
function WDIpcWriteFrame(ASock: TTCPBlockSocket; const S: String): Boolean;

implementation

uses
  wd_utils;

type
  TWDMethodHolder = class
    Handler: TWDRemoteMethod;
  end;

  TWDIpcPeer = class
    Ctx: TWDIpcContext;
    Key: String;
    Conn: TWDIpcConn;
    W, H: Integer;
  end;

  TWDIpcListener = class(TThread)
  private
    FServer: TWDIpcServer;
    FSock: TTCPBlockSocket;
  protected
    procedure Execute; override;
  public
    constructor Create(AServer: TWDIpcServer; ASock: TTCPBlockSocket);
    destructor Destroy; override;
  end;

  TWDIpcReader = class(TThread)
  private
    FClient: TWDIpcClient;
  protected
    procedure Execute; override;
  end;

  { Something to run on the client's main thread. }
  TWDIpcDelivery = class
    Client: TWDIpcClient;
    Kind: Integer;      // 0 event, 1 resize, 2 disconnect
    Name: String;
    Data: TJSONData;
    W, H: Integer;
    procedure Fire;
  end;

function JStr(const S: String): String;
begin
  Result := '"' + StringToJSONString(S) + '"';
end;

function WDIpcWriteFrame(ASock: TTCPBlockSocket; const S: String): Boolean;
var
  Buf: TBytes;
  L: LongWord;
begin
  L := Length(S);
  SetLength(Buf, 4 + L);
  Buf[0] := L and $FF;
  Buf[1] := (L shr 8) and $FF;
  Buf[2] := (L shr 16) and $FF;
  Buf[3] := (L shr 24) and $FF;
  if L > 0 then Move(S[1], Buf[4], L);
  ASock.SendBuffer(@Buf[0], Length(Buf));
  Result := ASock.LastError = 0;
end;

function WDIpcReadFrame(ASock: TTCPBlockSocket; ATimeoutMs: Integer;
  out AObj: TJSONObject): Boolean;
var
  Hdr: array[0..3] of Byte;
  L: LongWord;
  S: String;
  D: TJSONData;
begin
  AObj := nil;
  Result := False;
  if ASock.RecvBufferEx(@Hdr[0], 4, ATimeoutMs) <> 4 then Exit;
  L := Hdr[0] or (Hdr[1] shl 8) or (Hdr[2] shl 16) or (LongWord(Hdr[3]) shl 24);
  if (L = 0) or (L > WD_IPC_MAX_FRAME) then Exit;
  SetLength(S, L);
  if ASock.RecvBufferEx(@S[1], L, 10000) <> Integer(L) then Exit;
  try
    D := GetJSON(S);
  except
    Exit;
  end;
  if not (D is TJSONObject) then begin
    D.Free;
    Exit;
  end;
  AObj := TJSONObject(D);
  Result := True;
end;

function DataJSON(D: TJSONData): String;
begin
  if D = nil then Result := 'null' else Result := D.AsJSON;
end;

{ TWDIpcListener }

constructor TWDIpcListener.Create(AServer: TWDIpcServer; ASock: TTCPBlockSocket);
begin
  FServer := AServer;
  FSock := ASock;
  FreeOnTerminate := False;
  inherited Create(False);
end;

destructor TWDIpcListener.Destroy;
begin
  FSock.Free;
  inherited Destroy;
end;

procedure TWDIpcListener.Execute;
var
  H: TSocket;
  C: TWDIpcConn;
begin
  while not Terminated do begin
    if not FSock.CanRead(200) then Continue;
    if Terminated then Break;
    H := FSock.Accept;
    if FSock.LastError <> 0 then Continue;
    C := TWDIpcConn.Create(FServer, H);
    FServer.FLock.Enter;
    try
      FServer.FConns.Add(C);
    finally
      FServer.FLock.Leave;
    end;
    C.Start;
  end;
end;

{ TWDIpcConn }

constructor TWDIpcConn.Create(AServer: TWDIpcServer; ASocket: TSocket);
begin
  FServer := AServer;
  FSock := TTCPBlockSocket.Create;
  FSock.Socket := ASocket;
  FSock.GetSins;
  FWriteLock := TCriticalSection.Create;
  FreeOnTerminate := True;
  inherited Create(True);
end;

destructor TWDIpcConn.Destroy;
begin
  FSock.Free;
  FWriteLock.Free;
  inherited Destroy;
end;

function TWDIpcConn.SendFrame(const S: String): Boolean;
begin
  FWriteLock.Enter;
  try
    Result := WDIpcWriteFrame(FSock, S);
  finally
    FWriteLock.Leave;
  end;
end;

procedure TWDIpcConn.Abort;
begin
  Terminate;
end;

function TWDIpcConn.Handshake: Boolean;
var
  J: TJSONObject;
  W, H: Integer;
begin
  Result := False;
  if not WDIpcReadFrame(FSock, 5000, J) then Exit;
  try
    if J.Get('t', '') <> 'hello' then Exit;
    FSessionId := J.Get('session', '');
    if not FServer.AttachConn(Self, FSessionId, J.Get('key', ''), FCtx, W, H) then begin
      SendFrame('{"t":"error","msg":"Sessao desconhecida ou chave invalida"}');
      FSessionId := '';
      Exit;
    end;
  finally
    J.Free;
  end;
  Result := SendFrame(Format('{"t":"welcome","w":%d,"h":%d,"user":%s,"uid":%s,"remote_ip":%s}',
    [W, H, JStr(FCtx.UserName), JStr(FCtx.UserId), JStr(FCtx.RemoteIP)]));
end;

procedure TWDIpcConn.RunCallOnMain;
var
  M: TWDRemoteMethod;
begin
  FCallResult := nil;
  FCallError := '';
  M := FServer.FindMethod(FCallMethod);
  if not Assigned(M) then begin
    FCallError := 'Metodo desconhecido: ' + FCallMethod;
    Exit;
  end;
  try
    FCallResult := M(FCtx, FCallParams);
  except
    on E: Exception do begin
      FreeAndNil(FCallResult);
      FCallError := E.Message;
      if FCallError = '' then FCallError := E.ClassName;
    end;
  end;
end;

procedure TWDIpcConn.Execute;
var
  J: TJSONObject;
  Id: Int64;
  P: TJSONData;
  Resp: String;
begin
  try
    if not Handshake then Exit;
    while not Terminated do begin
      if not FSock.CanReadEx(200) then begin
        if FSock.LastError <> 0 then Break;
        Continue;
      end;
      if Terminated then Break;
      if not WDIpcReadFrame(FSock, 5000, J) then Break;  // closed or garbage
      try
        if J.Get('t', '') <> 'call' then Continue;
        Id := J.Get('id', Int64(0));
        FCallMethod := J.Get('m', '');
        P := J.Find('p');
        if P = nil then
          FCallParams := TJSONNull.Create
        else
          FCallParams := J.Extract('p');
      finally
        J.Free;
      end;
      try
        Synchronize(@RunCallOnMain);
      finally
        FreeAndNil(FCallParams);
      end;
      if FCallError <> '' then
        Resp := Format('{"t":"res","id":%d,"e":%s}', [Id, JStr(FCallError)])
      else
        Resp := Format('{"t":"res","id":%d,"r":%s}', [Id, DataJSON(FCallResult)]);
      FreeAndNil(FCallResult);
      if not SendFrame(Resp) then Break;
    end;
  finally
    FSock.CloseSocket;
    FServer.DetachConn(Self);
  end;
end;

{ TWDIpcServer }

constructor TWDIpcServer.Create;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FMethods := TStringList.Create;
  FMethods.Sorted := True;
  FMethods.CaseSensitive := False;
  FMethods.OwnsObjects := True;
  FPeers := TStringList.Create;
  FPeers.Sorted := True;
  FPeers.OwnsObjects := True;
  FConns := TList.Create;
end;

destructor TWDIpcServer.Destroy;
begin
  Stop;
  FConns.Free;
  FPeers.Free;
  FMethods.Free;
  FLock.Free;
  inherited Destroy;
end;

function TWDIpcServer.Start(APort: Integer): Boolean;
var
  S: TTCPBlockSocket;
begin
  Result := Active;
  if Result then Exit;
  S := TTCPBlockSocket.Create;
  S.CreateSocket;
  S.Bind('127.0.0.1', IntToStr(APort));
  if S.LastError = 0 then S.Listen;
  if S.LastError <> 0 then begin
    S.Free;
    Exit(False);
  end;
  S.GetSins;
  FPort := S.GetLocalSinPort;
  FListener := TWDIpcListener.Create(Self, S);
  Result := True;
end;

function TWDIpcServer.Active: Boolean;
begin
  Result := FListener <> nil;
end;

procedure TWDIpcServer.Stop;
var
  i, N: Integer;
  T0: QWord;
begin
  if FListener <> nil then begin
    FListener.Terminate;
    FListener.WaitFor;
    FreeAndNil(FListener);
  end;
  FLock.Enter;
  try
    for i := 0 to FConns.Count - 1 do TWDIpcConn(FConns[i]).Abort;
    FPeers.Clear;
  finally
    FLock.Leave;
  end;
  // connection threads free themselves; a thread may be inside Synchronize
  T0 := GetTickCount64;
  repeat
    FLock.Enter;
    try
      N := FConns.Count;
    finally
      FLock.Leave;
    end;
    if N = 0 then Break;
    if GetCurrentThreadId = MainThreadID then CheckSynchronize(20) else Sleep(20);
  until GetTickCount64 - T0 > 10000;
  FPort := 0;
end;

function TWDIpcServer.AttachConn(AConn: TWDIpcConn; const ASession, AKey: String;
  out ACtx: TWDIpcContext; out AW, AH: Integer): Boolean;
var
  i: Integer;
  P: TWDIpcPeer;
begin
  Result := False;
  ACtx := Default(TWDIpcContext);
  AW := 0;
  AH := 0;
  FLock.Enter;
  try
    i := FPeers.IndexOf(ASession);
    if i < 0 then Exit;
    P := TWDIpcPeer(FPeers.Objects[i]);
    if (P.Key = '') or not SecureEquals(P.Key, AKey) then Exit;
    if P.Conn <> nil then Exit;  // one connection per session
    P.Conn := AConn;
    ACtx := P.Ctx;
    AW := P.W;
    AH := P.H;
    Result := True;
  finally
    FLock.Leave;
  end;
end;

procedure TWDIpcServer.DetachConn(AConn: TWDIpcConn);
var
  i: Integer;
begin
  FLock.Enter;
  try
    FConns.Remove(AConn);
    for i := 0 to FPeers.Count - 1 do
      if TWDIpcPeer(FPeers.Objects[i]).Conn = AConn then
        TWDIpcPeer(FPeers.Objects[i]).Conn := nil;
  finally
    FLock.Leave;
  end;
end;

function TWDIpcServer.FindMethod(const AName: String): TWDRemoteMethod;
var
  i: Integer;
begin
  Result := nil;
  FLock.Enter;
  try
    i := FMethods.IndexOf(AName);
    if i >= 0 then Result := TWDMethodHolder(FMethods.Objects[i]).Handler;
  finally
    FLock.Leave;
  end;
end;

procedure TWDIpcServer.RegisterMethod(const AName: String; AHandler: TWDRemoteMethod);
var
  i: Integer;
  H: TWDMethodHolder;
begin
  if AName = '' then raise EArgumentException.Create('Nome de metodo vazio');
  FLock.Enter;
  try
    i := FMethods.IndexOf(AName);
    if i >= 0 then
      H := TWDMethodHolder(FMethods.Objects[i])
    else begin
      H := TWDMethodHolder.Create;
      FMethods.AddObject(AName, H);
    end;
    H.Handler := AHandler;
  finally
    FLock.Leave;
  end;
end;

procedure TWDIpcServer.UnregisterMethod(const AName: String);
var
  i: Integer;
begin
  FLock.Enter;
  try
    i := FMethods.IndexOf(AName);
    if i >= 0 then FMethods.Delete(i);
  finally
    FLock.Leave;
  end;
end;

procedure TWDIpcServer.AddPeer(const ACtx: TWDIpcContext; const AKey: String);
var
  P: TWDIpcPeer;
begin
  FLock.Enter;
  try
    if FPeers.IndexOf(ACtx.SessionId) >= 0 then Exit;
    P := TWDIpcPeer.Create;
    P.Ctx := ACtx;
    P.Key := AKey;
    FPeers.AddObject(ACtx.SessionId, P);
  finally
    FLock.Leave;
  end;
end;

procedure TWDIpcServer.RemovePeer(const ASessionId: String);
var
  i: Integer;
begin
  FLock.Enter;
  try
    i := FPeers.IndexOf(ASessionId);
    if i < 0 then Exit;
    if TWDIpcPeer(FPeers.Objects[i]).Conn <> nil then
      TWDIpcPeer(FPeers.Objects[i]).Conn.Abort;
    FPeers.Delete(i);
  finally
    FLock.Leave;
  end;
end;

procedure TWDIpcServer.SetPeerSize(const ASessionId: String; AWidth, AHeight: Integer);
var
  i: Integer;
  P: TWDIpcPeer;
begin
  FLock.Enter;
  try
    i := FPeers.IndexOf(ASessionId);
    if i < 0 then Exit;
    P := TWDIpcPeer(FPeers.Objects[i]);
    P.W := AWidth;
    P.H := AHeight;
    if P.Conn <> nil then
      P.Conn.SendFrame(Format('{"t":"ev","n":"$size","p":{"w":%d,"h":%d}}', [AWidth, AHeight]));
  finally
    FLock.Leave;
  end;
end;

function TWDIpcServer.PeerConnected(const ASessionId: String): Boolean;
var
  i: Integer;
begin
  FLock.Enter;
  try
    i := FPeers.IndexOf(ASessionId);
    Result := (i >= 0) and (TWDIpcPeer(FPeers.Objects[i]).Conn <> nil);
  finally
    FLock.Leave;
  end;
end;

function TWDIpcServer.SendToSession(const ASessionId, AEvent: String;
  AData: TJSONData): Boolean;
var
  i: Integer;
  S: String;
begin
  Result := False;
  try
    S := Format('{"t":"ev","n":%s,"p":%s}', [JStr(AEvent), DataJSON(AData)]);
  finally
    AData.Free;
  end;
  FLock.Enter;
  try
    i := FPeers.IndexOf(ASessionId);
    if (i >= 0) and (TWDIpcPeer(FPeers.Objects[i]).Conn <> nil) then
      Result := TWDIpcPeer(FPeers.Objects[i]).Conn.SendFrame(S);
  finally
    FLock.Leave;
  end;
end;

procedure TWDIpcServer.Broadcast(const AEvent: String; AData: TJSONData);
var
  i: Integer;
  S: String;
begin
  try
    S := Format('{"t":"ev","n":%s,"p":%s}', [JStr(AEvent), DataJSON(AData)]);
  finally
    AData.Free;
  end;
  FLock.Enter;
  try
    for i := 0 to FPeers.Count - 1 do
      if TWDIpcPeer(FPeers.Objects[i]).Conn <> nil then
        TWDIpcPeer(FPeers.Objects[i]).Conn.SendFrame(S);
  finally
    FLock.Leave;
  end;
end;

{ TWDIpcDelivery }

procedure TWDIpcDelivery.Fire;
begin
  try
    try
      case Kind of
        0: if Assigned(Client.FOnEvent) then Client.FOnEvent(Name, Data);
        1: if Assigned(Client.FOnResize) then Client.FOnResize(W, H);
        2: if Assigned(Client.FOnDisconnect) then Client.FOnDisconnect(Client);
      end;
    except
      on E: Exception do
        if Assigned(ApplicationHandleException) then
          ApplicationHandleException(Self)
        else
          WriteLn(StdErr, 'webdesktop ipc: ', E.Message);
    end;
  finally
    Client.DeliveryDone(Self);
    Data.Free;
    Free;
  end;
end;

{ TWDIpcReader }

procedure TWDIpcReader.Execute;
var
  J: TJSONObject;
  C: TWDIpcClient;
begin
  C := FClient;
  try
    while not Terminated do begin
      if not C.FSock.CanReadEx(200) then begin
        if C.FSock.LastError <> 0 then Break;
        Continue;
      end;
      if Terminated then Break;
      if not WDIpcReadFrame(C.FSock, 5000, J) then Break;
      try
        C.HandleFrame(J);
      finally
        J.Free;
      end;
    end;
  finally
    C.ReaderDone;
  end;
end;

{ TWDIpcClient }

constructor TWDIpcClient.Create;
begin
  inherited Create;
  FSock := TTCPBlockSocket.Create;
  FWriteLock := TCriticalSection.Create;
  FCallLock := TCriticalSection.Create;
  FAnswer := TEvent.Create(nil, False, False, '');
  FPending := TList.Create;
  FPendingLock := TCriticalSection.Create;
end;

destructor TWDIpcClient.Destroy;
var
  i: Integer;
begin
  Disconnect;
  FPendingLock.Enter;
  try
    for i := 0 to FPending.Count - 1 do begin
      TThread.RemoveQueuedEvents(@TWDIpcDelivery(FPending[i]).Fire);
      TWDIpcDelivery(FPending[i]).Data.Free;
      TWDIpcDelivery(FPending[i]).Free;
    end;
    FPending.Clear;
  finally
    FPendingLock.Leave;
  end;
  FPending.Free;
  FPendingLock.Free;
  FAnswer.Free;
  FCallLock.Free;
  FWriteLock.Free;
  FSock.Free;
  inherited Destroy;
end;

procedure TWDIpcClient.Deliver(AObj: TObject);
begin
  FPendingLock.Enter;
  try
    FPending.Add(AObj);
  finally
    FPendingLock.Leave;
  end;
  TThread.Queue(nil, @TWDIpcDelivery(AObj).Fire);
end;

procedure TWDIpcClient.DeliveryDone(AObj: TObject);
begin
  FPendingLock.Enter;
  try
    FPending.Remove(AObj);
  finally
    FPendingLock.Leave;
  end;
end;

function TWDIpcClient.Connect(const AHost: String; APort: Integer;
  const ASession, AKey: String; out AError: String): Boolean;
var
  J: TJSONObject;
begin
  Result := False;
  AError := '';
  if FConnected then Exit(True);
  FSock.Connect(AHost, IntToStr(APort));
  if FSock.LastError <> 0 then begin
    AError := 'Falha ao conectar ao servidor: ' + FSock.LastErrorDesc;
    Exit;
  end;
  WDIpcWriteFrame(FSock, Format('{"t":"hello","session":%s,"key":%s}',
    [JStr(ASession), JStr(AKey)]));
  if not WDIpcReadFrame(FSock, 10000, J) then begin
    AError := 'Servidor nao respondeu';
    FSock.CloseSocket;
    Exit;
  end;
  try
    if J.Get('t', '') <> 'welcome' then begin
      AError := J.Get('msg', 'Conexao recusada');
      FSock.CloseSocket;
      Exit;
    end;
    FWidth := J.Get('w', 0);
    FHeight := J.Get('h', 0);
    FUserName := J.Get('user', '');
    FUserId := J.Get('uid', '');
    FRemoteIP := J.Get('remote_ip', '');
    FIdentityVerified := FUserName <> '';
  finally
    J.Free;
  end;
  FConnected := True;
  FReader := TWDIpcReader.Create(True);
  TWDIpcReader(FReader).FClient := Self;
  FReader.FreeOnTerminate := False;
  FReader.Start;
  Result := True;
end;

procedure TWDIpcClient.Disconnect;
begin
  FClosing := True;
  if FReader <> nil then begin
    FReader.Terminate;
    FReader.WaitFor;
    FreeAndNil(FReader);
  end;
  FSock.CloseSocket;
  FConnected := False;
end;

procedure TWDIpcClient.ReaderDone;
var
  D: TWDIpcDelivery;
  WasConnected: Boolean;
begin
  WasConnected := FConnected;
  FConnected := False;
  // wake a pending Call (FAnswered stays False = connection lost)
  FAnswer.SetEvent;
  if WasConnected and not FClosing then begin
    D := TWDIpcDelivery.Create;
    D.Client := Self;
    D.Kind := 2;
    Deliver(D);
  end;
end;

procedure TWDIpcClient.HandleFrame(J: TJSONObject);
var
  T, N: String;
  D: TWDIpcDelivery;
  P: TJSONData;
begin
  T := J.Get('t', '');
  if T = 'res' then begin
    if J.Get('id', Int64(-1)) <> FWaitId then Exit;  // late answer (timed out)
    FAnswerError := J.Get('e', '');
    if J.Find('r') <> nil then FAnswerData := J.Extract('r') else FAnswerData := nil;
    if (FAnswerError = '') and (FAnswerData = nil) and (J.Find('e') <> nil) then
      FAnswerError := 'Erro';
    FAnswered := True;
    FAnswer.SetEvent;
  end
  else if T = 'ev' then begin
    N := J.Get('n', '');
    P := J.Find('p');
    D := TWDIpcDelivery.Create;
    D.Client := Self;
    if N = '$size' then begin
      if P is TJSONObject then begin
        FWidth := TJSONObject(P).Get('w', FWidth);
        FHeight := TJSONObject(P).Get('h', FHeight);
      end;
      D.Kind := 1;
      D.W := FWidth;
      D.H := FHeight;
    end else begin
      D.Kind := 0;
      D.Name := N;
      if P <> nil then D.Data := J.Extract('p') else D.Data := TJSONNull.Create;
    end;
    Deliver(D);
  end;
end;

function TWDIpcClient.Call(const AMethod: String; AParams: TJSONData;
  ATimeoutMs: Integer): TJSONData;
var
  Req: String;
  Id: Int64;
begin
  Result := nil;
  try
    Req := DataJSON(AParams);
  finally
    AParams.Free;
  end;
  FCallLock.Enter;
  try
    if not FConnected then
      raise EWDRemoteError.Create('Sem conexao com o servidor');
    Inc(FNextId);
    Id := FNextId;
    FAnswered := False;
    FAnswerData := nil;
    FAnswerError := '';
    FAnswer.ResetEvent;
    FWaitId := Id;
    FWriteLock.Enter;
    try
      if not WDIpcWriteFrame(FSock, Format('{"t":"call","id":%d,"m":%s,"p":%s}',
        [Id, JStr(AMethod), Req])) then
        raise EWDRemoteError.Create('Sem conexao com o servidor');
    finally
      FWriteLock.Leave;
    end;
    if FAnswer.WaitFor(ATimeoutMs) <> wrSignaled then begin
      FWaitId := -1;
      raise EWDRemoteError.CreateFmt('Tempo esgotado chamando "%s"', [AMethod]);
    end;
    FWaitId := -1;
    if not FAnswered then
      raise EWDRemoteError.Create('Conexao com o servidor perdida');
    if FAnswerError <> '' then begin
      FreeAndNil(FAnswerData);
      raise EWDRemoteError.Create(FAnswerError);
    end;
    Result := FAnswerData;
    FAnswerData := nil;
  finally
    FCallLock.Leave;
  end;
end;

end.
