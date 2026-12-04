program webdesktopconsole;

{ Example of TWebDesktopServer without LCL (service/daemon).
  Usage: webdesktopconsole [command] [seconds]
         (command default: xfwm4 + konsole on Linux, conhost.exe cmd.exe
          on Windows)
         webdesktopconsole --hash     reads a password from stdin and prints
                                      its hash (for TWDUserItem.Password)
  Variables: WD_USERS  list "user:password[:uid][:admin],..."
                       (default "admin:admin:1000:admin,ana:ana:1001,bruno:bruno:1002")
             WD_HOMES  base directory for per-user HOMEs ('' = real HOME)
             WD_RESMODE fixed | login | dynamic (default dynamic)
             WD_BACKEND auto | xvfb | win-console | win-hidden-desktop | win-ts
                        (win-ts: real RDP sessions; without a command the
                        user gets the full Windows desktop)
             WD_AUTH    users (default: WD_USERS) | windows (Windows
                        accounts, TWDWindowsAuthenticator; needed by win-ts)
             WD_AUTH_GROUP  only members of this Windows group may log in
             WD_RDP_SERVER  RDP host for win-ts (default 127.0.0.2)
             WD_RDP_LOGOFF=0  only disconnect the Windows session at the end
             WD_POLICY  shared | peruser | perconnection (default peruser;
                        win-console needs shared)
             WD_FPS     frames per second (default 20)
             WD_NOAUTH=1, WD_W, WD_H, WD_HTTP, WD_WSPORT (ports) }

{$mode objfpc}{$H+}

uses
  {$IFDEF UNIX}cthreads, BaseUnix,{$ENDIF}
  {$IFDEF WINDOWS}Windows,{$ENDIF}
  Classes, SysUtils, WebDesktopServer, wd_auth, wd_winauth, wd_session, wd_backend;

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

{$IFDEF UNIX}
procedure OnSignal(Sig: cint); cdecl;
begin
  Stop := True;
end;
{$ENDIF}

{$IFDEF WINDOWS}
{ Ctrl+C, Ctrl+Break, closing the console, logoff/shutdown. Runs on a
  thread created by Windows: only set the flag; the main loop deactivates. }
function OnConsoleCtrl(CtrlType: DWORD): BOOL; stdcall;
begin
  Stop := True;
  Result := True;
  // for CTRL_CLOSE_EVENT Windows kills the process when this returns: give
  // the main loop a moment to shut the sessions down
  if CtrlType in [CTRL_CLOSE_EVENT, CTRL_LOGOFF_EVENT, CTRL_SHUTDOWN_EVENT] then
    Sleep(3000);
end;
{$ENDIF}

const
  {$IFDEF WINDOWS}
  // no shell: the command line is run directly (use "cmd.exe /c ..." for one)
  DEFAULT_COMMAND = 'conhost.exe cmd.exe';
  {$ELSE}
  DEFAULT_COMMAND = 'xfwm4 --compositor=off & exec konsole';
  {$ENDIF}

var
  WD: TWebDesktopServer;
  Users: TWDUserListAuthenticator;
  WinUsers: TWDWindowsAuthenticator;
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
  {$IFDEF UNIX}
  fpSignal(SIGINT, @OnSignal);
  fpSignal(SIGTERM, @OnSignal);
  {$ENDIF}
  {$IFDEF WINDOWS}
  SetConsoleCtrlHandler(@OnConsoleCtrl, True);
  {$ENDIF}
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

  WinUsers := nil;
  WD := TWebDesktopServer.Create(nil);
  try
    if GetEnvironmentVariable('WD_AUTH') = 'windows' then begin
      WinUsers := TWDWindowsAuthenticator.Create(nil);
      WinUsers.AllowedGroup := GetEnvironmentVariable('WD_AUTH_GROUP');
      WD.Authenticator := WinUsers;
    end else
      WD.Authenticator := Users;
    WD.OnLog := @H.Log;
    WD.Width := StrToIntDef(GetEnvironmentVariable('WD_W'), 1280);
    WD.Height := StrToIntDef(GetEnvironmentVariable('WD_H'), 720);
    WD.HTTPPort := StrToIntDef(GetEnvironmentVariable('WD_HTTP'), 8080);
    WD.WebSocketPort := StrToIntDef(GetEnvironmentVariable('WD_WSPORT'), 9080);
    WD.RequireAuthentication := GetEnvironmentVariable('WD_NOAUTH') <> '1';
    WD.UserHomeBase := GetEnvironmentVariable('WD_HOMES');
    WD.MaxFPS := StrToIntDef(GetEnvironmentVariable('WD_FPS'), WD.MaxFPS);
    case GetEnvironmentVariable('WD_RESMODE') of
      'fixed': WD.ResolutionMode := rmFixed;
      'login': WD.ResolutionMode := rmClientLogin;
    end;
    case GetEnvironmentVariable('WD_BACKEND') of
      'xvfb': WD.Backend := bkXvfb;
      'win-console': WD.Backend := bkWinConsole;
      'win-hidden-desktop': WD.Backend := bkWinHiddenDesktop;
      'win-ts': WD.Backend := bkWinTerminalServices;
    end;
    WD.RdpServer := GetEnvironmentVariable('WD_RDP_SERVER');
    WD.RdpLogoffOnClose := GetEnvironmentVariable('WD_RDP_LOGOFF') <> '0';
    case GetEnvironmentVariable('WD_POLICY') of
      'shared': WD.SessionPolicy := spShared;
      'perconnection': WD.SessionPolicy := spPerConnection;
    end;
    if ParamCount >= 1 then
      WD.SessionCommand := ParamStr(1)
    else if WD.Backend = bkWinTerminalServices then
      WD.SessionCommand := ''   // the user's whole Windows desktop
    else
      WD.SessionCommand := DEFAULT_COMMAND;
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
    WinUsers.Free;
    Users.Free;
    H.Free;
  end;
end.
