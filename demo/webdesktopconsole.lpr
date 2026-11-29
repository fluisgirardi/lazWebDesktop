program webdesktopconsole;

{ Example of TWebDesktopServer without LCL (service/daemon).
  Usage: webdesktopconsole [command] [seconds]
         webdesktopconsole --hash     reads a password from stdin and prints
                                      its hash (for TWDUserItem.Password)
  Variables: WD_USERS  list "user:password[:uid][:admin],..."
                       (default "admin:admin:1000:admin,ana:ana:1001,bruno:bruno:1002")
             WD_HOMES  base directory for per-user HOMEs ('' = real HOME)
             WD_RESMODE fixed | login | dynamic (default dynamic)
             WD_NOAUTH=1, WD_W, WD_H, WD_HTTP, WD_WSPORT (ports) }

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
  UserList: String;
  Parts: TStringArray;
  i, k: Integer;
  Uid: String;
  Admin: Boolean;
  T0: QWord;
begin
  if ParamStr(1) = '--hash' then begin
    ReadLn(UserList);
    WriteLn(TWDUserListAuthenticator.HashPassword(UserList));
    Exit;
  end;
  fpSignal(SIGINT, @OnSignal);
  fpSignal(SIGTERM, @OnSignal);
  H := THandlers.Create;
  Users := TWDUserListAuthenticator.Create(nil);
  UserList := GetEnvironmentVariable('WD_USERS');
  if UserList = '' then UserList := 'admin:admin:1000:admin,ana:ana:1001,bruno:bruno:1002';
  for i := 0 to High(UserList.Split(',')) do begin
    Parts := Trim(UserList.Split(',')[i]).Split(':');
    if (Length(Parts) < 2) or (Parts[0] = '') then Continue;
    Uid := '';
    Admin := False;
    for k := 2 to High(Parts) do
      if SameText(Parts[k], 'admin') then Admin := True
      else Uid := Parts[k];
    Users.AddUser(Parts[0], TWDUserListAuthenticator.HashPassword(Parts[1]), Admin, Uid);
  end;

  WD := TWebDesktopServer.Create(nil);
  try
    WD.Authenticator := Users;
    WD.OnLog := @H.Log;
    WD.Width := StrToIntDef(GetEnvironmentVariable('WD_W'), 1280);
    WD.Height := StrToIntDef(GetEnvironmentVariable('WD_H'), 720);
    WD.HTTPPort := StrToIntDef(GetEnvironmentVariable('WD_HTTP'), 8080);
    WD.WebSocketPort := StrToIntDef(GetEnvironmentVariable('WD_WSPORT'), 9080);
    WD.RequireAuthentication := GetEnvironmentVariable('WD_NOAUTH') <> '1';
    WD.UserHomeBase := GetEnvironmentVariable('WD_HOMES');
    case GetEnvironmentVariable('WD_RESMODE') of
      'fixed': WD.ResolutionMode := rmFixed;
      'login': WD.ResolutionMode := rmClientLogin;
    end;
    if ParamCount >= 1 then
      WD.SessionCommand := ParamStr(1)
    else
      WD.SessionCommand := 'xfwm4 --compositor=off & exec konsole';
    Secs := StrToIntDef(ParamStr(2), 0);
    WD.Active := True;

    // syWebSocket delivers events via TThread.Queue: pump the queue here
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
