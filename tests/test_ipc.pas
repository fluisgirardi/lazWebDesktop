program test_ipc;

{ wd_ipc unit test (Linux and Windows, no display needed):
  handshake (good/bad key, unknown session, duplicate, identity in the welcome), calls handled on the
  main thread, handler errors, unknown method, events + "$size", Stop with a
  client still connected (client sees the disconnect), RemovePeer.

  Build: fpc -Fusrc -Fu<synapse dir> tests/test_ipc.pas
  (lazbuild is not needed; synapse = laz_synapse's source dir) }

{$mode objfpc}{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  Classes, SysUtils, fpjson, wd_ipc;

var
  Failures: Integer = 0;

procedure Check(const AName: String; ACond: Boolean; const AExtra: String = '');
begin
  if ACond then WriteLn('PASS ', AName)
  else begin
    WriteLn('FAIL ', AName, ' ', AExtra);
    Inc(Failures);
  end;
end;

type
  THost = class
    Server: TWDIpcServer;
    CallsOnMain: Integer;
    LastUser: String;
    function Echo(const C: TWDIpcContext; P: TJSONData): TJSONData;
    function Boom(const C: TWDIpcContext; P: TJSONData): TJSONData;
  end;

  TSide = class
    Events: TStringList;
    Disconnected: Boolean;
    W, H: Integer;
    constructor Create;
    destructor Destroy; override;
    procedure Ev(const AName: String; AData: TJSONData);
    procedure Rs(AW, AH: Integer);
    procedure Dc(Sender: TObject);
  end;

  { Runs a client call on a worker thread, so the main thread can serve it. }
  TCaller = class(TThread)
    Client: TWDIpcClient;
    Method: String;
    Params: TJSONData;
    Result_: String;
    Error: String;
    procedure Execute; override;
  end;

function THost.Echo(const C: TWDIpcContext; P: TJSONData): TJSONData;
begin
  if GetCurrentThreadId = MainThreadID then Inc(CallsOnMain);
  LastUser := C.UserName;
  Result := TJSONObject.Create(['user', C.UserName, 'form', C.FormClass,
    'echo', P.Clone]);
end;

function THost.Boom(const C: TWDIpcContext; P: TJSONData): TJSONData;
begin
  raise Exception.Create('falhou de proposito');
end;

constructor TSide.Create;
begin
  Events := TStringList.Create;
end;

destructor TSide.Destroy;
begin
  Events.Free;
  inherited Destroy;
end;

procedure TSide.Ev(const AName: String; AData: TJSONData);
begin
  Events.Add(AName + '=' + AData.AsJSON);
end;

procedure TSide.Rs(AW, AH: Integer);
begin
  W := AW;
  H := AH;
end;

procedure TSide.Dc(Sender: TObject);
begin
  Disconnected := True;
end;

procedure TCaller.Execute;
var
  R: TJSONData;
begin
  try
    R := Client.Call(Method, Params, 5000);
    Params := nil;
    if R = nil then Result_ := 'null' else Result_ := R.AsJSON;
    R.Free;
  except
    on E: Exception do Error := E.Message;
  end;
end;

procedure Pump(AMs: Integer);
var
  T0: QWord;
begin
  T0 := GetTickCount64;
  while GetTickCount64 - T0 < QWord(AMs) do CheckSynchronize(10);
end;

function RunCall(AClient: TWDIpcClient; const AMethod: String; AParams: TJSONData;
  out AError: String): String;
var
  T: TCaller;
begin
  T := TCaller.Create(True);
  T.Client := AClient;
  T.Method := AMethod;
  T.Params := AParams;
  T.Start;
  while not T.Finished do CheckSynchronize(10);
  T.WaitFor;
  Result := T.Result_;
  AError := T.Error;
  T.Free;
end;

function Ctx(const ASession, AUser: String): TWDIpcContext;
begin
  Result := Default(TWDIpcContext);
  Result.SessionId := ASession;
  Result.UserName := AUser;
  Result.UserId := 'uid-' + AUser;
  Result.FormClass := 'TFormX';
  Result.RemoteIP := '192.0.2.10';   // IP do navegador que fez o login (teste)
end;

var
  Host: THost;
  A, B, Dup: TWDIpcClient;
  SA: TSide;
  Err, R: String;
begin
  Host := THost.Create;
  Host.Server := TWDIpcServer.Create;
  Host.Server.RegisterMethod('echo', @Host.Echo);
  Host.Server.RegisterMethod('boom', @Host.Boom);
  Check('server start', Host.Server.Start(0) and (Host.Server.Port > 0));
  Host.Server.AddPeer(Ctx('s1', 'ana'), 'chave-ana');
  Host.Server.SetPeerSize('s1', 800, 600);

  // bad key / unknown session are refused
  B := TWDIpcClient.Create;
  Check('wrong key refused', not B.Connect('127.0.0.1', Host.Server.Port, 's1', 'errada', Err), Err);
  Check('refused connection has no verified identity',
    (not B.IdentityVerified) and (B.UserName = '') and (B.UserId = ''));
  B.Free;
  B := TWDIpcClient.Create;
  Check('unknown session refused', not B.Connect('127.0.0.1', Host.Server.Port, 'zz', 'x', Err), Err);
  B.Free;

  SA := TSide.Create;
  A := TWDIpcClient.Create;
  A.OnEvent := @SA.Ev;
  A.OnResize := @SA.Rs;
  A.OnDisconnect := @SA.Dc;
  Check('good key accepted', A.Connect('127.0.0.1', Host.Server.Port, 's1', 'chave-ana', Err), Err);
  Check('welcome carries the size', (A.Width = 800) and (A.Height = 600));
  Check('welcome carries the identity the master authenticated',
    A.IdentityVerified and (A.UserName = 'ana') and (A.UserId = 'uid-ana'),
    A.UserName + '/' + A.UserId);
  Check('welcome carries the browser address of the login',
    A.RemoteIP = '192.0.2.10', A.RemoteIP);
  Pump(100);
  Check('peer connected', Host.Server.PeerConnected('s1'));

  Dup := TWDIpcClient.Create;
  Check('second connection for the same session refused',
    not Dup.Connect('127.0.0.1', Host.Server.Port, 's1', 'chave-ana', Err), Err);
  Dup.Free;

  R := RunCall(A, 'echo', TJSONObject.Create(['id', 42]), Err);
  Check('call result', (Err = '') and (Pos('"id" : 42', R) > 0) and (Pos('"user" : "ana"', R) > 0), R + Err);
  Check('handler ran on the main thread', Host.CallsOnMain = 1);
  R := RunCall(A, 'boom', nil, Err);
  Check('handler exception -> error', Err = 'falhou de proposito', Err);
  R := RunCall(A, 'nao.existe', nil, Err);
  Check('unknown method -> error', Pos('desconhecido', Err) > 0, Err);

  Check('SendToSession', Host.Server.SendToSession('s1', 'orders.changed', TJSONObject.Create(['n', 1])));
  Host.Server.Broadcast('geral');
  Host.Server.SetPeerSize('s1', 1024, 768);
  Pump(300);
  Check('events delivered in order', (SA.Events.Count = 2) and
    (Pos('orders.changed=', SA.Events[0]) = 1) and (Pos('geral=null', SA.Events[1]) = 1),
    SA.Events.CommaText);
  Check('$size -> OnResize', (SA.W = 1024) and (SA.H = 768) and (A.Width = 1024));
  Check('SendToSession to an unknown session = False', not Host.Server.SendToSession('zz', 'x'));

  // Stop with the client connected: the client must see the disconnect
  Host.Server.Stop;
  Pump(600);
  Check('client sees the disconnect after Stop', SA.Disconnected and not A.Connected);
  R := RunCall(A, 'echo', nil, Err);
  Check('call after disconnect -> error', Err <> '', Err);
  A.Free;

  // RemovePeer closes the session's connection
  Check('restart', Host.Server.Start(0));
  Host.Server.AddPeer(Ctx('s2', 'bruno'), 'k2');
  SA.Disconnected := False;
  A := TWDIpcClient.Create;
  A.OnDisconnect := @SA.Dc;
  Check('connect s2', A.Connect('127.0.0.1', Host.Server.Port, 's2', 'k2', Err), Err);
  Host.Server.RemovePeer('s2');
  Pump(600);
  Check('RemovePeer disconnects the client', SA.Disconnected);
  A.Free;

  Host.Server.Free;
  Host.Free;
  SA.Free;
  if Failures = 0 then WriteLn('OK') else WriteLn(Failures, ' FALHA(S)');
  Halt(Ord(Failures > 0));
end.
