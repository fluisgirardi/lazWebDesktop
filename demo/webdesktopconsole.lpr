program webdesktopconsole;

{ Exemplo de uso do TWebDesktopServer sem LCL (servico/daemon).
  Uso: webdesktopconsole [comando] [segundos]
  Variaveis: WD_USER, WD_PASS (padrao admin/admin), WD_NOAUTH=1, WD_W, WD_H,
             WD_HTTP, WD_WSPORT (portas) }

{$mode objfpc}{$H+}

uses
  cthreads, Classes, SysUtils, BaseUnix, WebDesktopServer, wd_auth, wd_session;

type
  THandlers = class
    procedure Log(Sender: TObject; const Msg: String);
  end;

procedure THandlers.Log(Sender: TObject; const Msg: String);
begin
  WriteLn(Msg);
  Flush(Output);
end;

var
  Stop: Boolean = False;

procedure OnSignal(Sig: cint); cdecl;
begin
  Stop := True;
end;

var
  WD: TWebDesktopServer;
  Users: TWDUserListAuthenticator;
  H: THandlers;
  Secs: Integer;
  User, Pass: String;
  T0: QWord;
begin
  fpSignal(SIGINT, @OnSignal);
  fpSignal(SIGTERM, @OnSignal);
  H := THandlers.Create;
  Users := TWDUserListAuthenticator.Create(nil);
  User := GetEnvironmentVariable('WD_USER');
  if User = '' then User := 'admin';
  Pass := GetEnvironmentVariable('WD_PASS');
  if Pass = '' then Pass := 'admin';
  Users.AddUser(User, TWDUserListAuthenticator.HashPassword(Pass), True);

  WD := TWebDesktopServer.Create(nil);
  try
    WD.Authenticator := Users;
    WD.OnLog := @H.Log;
    WD.Width := StrToIntDef(GetEnvironmentVariable('WD_W'), 1280);
    WD.Height := StrToIntDef(GetEnvironmentVariable('WD_H'), 720);
    WD.HTTPPort := StrToIntDef(GetEnvironmentVariable('WD_HTTP'), 8080);
    WD.WebSocketPort := StrToIntDef(GetEnvironmentVariable('WD_WSPORT'), 9080);
    WD.RequireAuthentication := GetEnvironmentVariable('WD_NOAUTH') <> '1';
    if ParamCount >= 1 then
      WD.SessionCommand := ParamStr(1)
    else
      WD.SessionCommand := 'xfwm4 --compositor=off & exec konsole';
    Secs := StrToIntDef(ParamStr(2), 0);
    WD.Active := True;

    // syWebSocket entrega eventos via TThread.Queue: bombeia a fila aqui
    T0 := GetTickCount64;
    while not Stop and ((Secs = 0) or (GetTickCount64 - T0 < QWord(Secs) * 1000)) do
      CheckSynchronize(50);

    WD.Active := False;
    CheckSynchronize(0);
  finally
    WD.Free;
    Users.Free;
    H.Free;
  end;
end.
