unit umain;

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, Forms, Controls, Graphics, Dialogs, StdCtrls, ExtCtrls,
  ComCtrls, Spin, Menus, LCLIntf, fpjson, WebDesktopServer, wd_auth, wd_session,
  wd_ipc;

type

  { TFormMain }

  TFormMain = class(TForm)
    BtnStart: TButton;
    ChkAuth: TCheckBox;
    EdCommand: TEdit;
    EdHeight: TSpinEdit;
    EdHttpPort: TSpinEdit;
    EdWidth: TSpinEdit;
    EdWsPort: TSpinEdit;
    CbResMode: TComboBox;
    ChkHome: TCheckBox;
    LblCmd: TLabel;
    LblUsers: TLabel;
    LblUsersHelp: TLabel;
    MemoUsers: TMemo;
    LblPort: TLabel;
    LblRes: TLabel;
    LvSessions: TListView;
    MemoLog: TMemo;
    MiClose: TMenuItem;
    MiLaunch: TMenuItem;
    MiOpen: TMenuItem;
    PanelTop: TPanel;
    PopupSessions: TPopupMenu;
    Splitter1: TSplitter;
    TimerSessions: TTimer;
    procedure BtnStartClick(Sender: TObject);
    procedure FormCreate(Sender: TObject);
    procedure FormDestroy(Sender: TObject);
    procedure MiCloseClick(Sender: TObject);
    procedure MiLaunchClick(Sender: TObject);
    procedure MiOpenClick(Sender: TObject);
    procedure TimerSessionsTimer(Sender: TObject);
  private
    FServer: TWebDesktopServer;
    FUsers: TWDUserListAuthenticator;
    FOrders: TStringList;  // data kept in the master's memory, used by /screen/TFormOrders
    procedure AutoStart(Data: PtrInt);
    function RpcList(const AContext: TWDIpcContext; AParams: TJSONData): TJSONData;
    function RpcAdd(const AContext: TWDIpcContext; AParams: TJSONData): TJSONData;
    procedure ServerLog(Sender: TObject; const Msg: String);
    procedure ServerSessionEvent(Sender: TObject; Kind: TWDSessionEventKind;
      const Info: TWDSessionInfo);
    function SelectedSessionId: String;
  end;

var
  FormMain: TFormMain;

implementation

{$R *.lfm}

const
  StateNames: array[TWDSessionState] of String =
    ('starting', 'active', 'failed', 'closed');
  EventNames: array[TWDSessionEventKind] of String =
    ('started', 'failed', 'closed', 'client connected', 'client left');

{ TFormMain }

function UserHomesBase: String;
begin
  {$IFDEF WINDOWS}
  Result := IncludeTrailingPathDelimiter(GetEnvironmentVariable('LOCALAPPDATA')) +
    'webdesktop' + PathDelim + 'homes';
  {$ELSE}
  Result := GetUserDir + '.local/share/webdesktop/homes';
  {$ENDIF}
end;

procedure TFormMain.FormCreate(Sender: TObject);
begin
  FUsers := TWDUserListAuthenticator.Create(Self);
  FServer := TWebDesktopServer.Create(Self);
  FServer.Authenticator := FUsers;
  FServer.OnLog := @ServerLog;
  FServer.OnSessionEvent := @ServerSessionEvent;
  // the .lfm holds the Linux defaults
  {$IFDEF WINDOWS}
  EdCommand.OrderText := 'conhost.exe cmd.exe';  // run directly, no shell
  {$ENDIF}
  ChkHome.Hint := 'HOME of each user in ' + UserHomesBase + PathDelim + '<user>';
  // methods called by the exported form (uorders, /screen/TFormOrders)
  FOrders := TStringList.Create;
  FOrders.Add('Sample order');
  FServer.RegisterMethod('orders.list', @RpcList);
  FServer.RegisterMethod('orders.add', @RpcAdd);
  // debugging the /screen/<class> processes: WD_DEBUG_SESSIONS=admins|all
  // (each one waits for a debugger; the log shows its pid)
  case LowerCase(GetEnvironmentVariable('WD_DEBUG_SESSIONS')) of
    'admins': FServer.DebugSessions := dsAdmins;
    'all':    FServer.DebugSessions := dsAll;
  end;
  // tests: WD_AUTOSTART=1 [WD_HTTP=.. WD_WSPORT=..] activates without a click
  if GetEnvironmentVariable('WD_AUTOSTART') = '1' then
    Application.QueueAsyncCall(@AutoStart, 0);
end;

procedure TFormMain.AutoStart(Data: PtrInt);
begin
  EdHttpPort.Value := StrToIntDef(GetEnvironmentVariable('WD_HTTP'), EdHttpPort.Value);
  EdWsPort.Value := StrToIntDef(GetEnvironmentVariable('WD_WSPORT'), EdWsPort.Value);
  BtnStartClick(nil);
end;

procedure TFormMain.FormDestroy(Sender: TObject);
begin
  FServer.Active := False;
  FOrders.Free;
end;

function TFormMain.RpcList(const AContext: TWDIpcContext;
  AParams: TJSONData): TJSONData;
var
  A: TJSONArray;
  i: Integer;
begin
  A := TJSONArray.Create;
  for i := 0 to FOrders.Count - 1 do A.Add(FOrders[i]);
  Result := A;
end;

function TFormMain.RpcAdd(const AContext: TWDIpcContext;
  AParams: TJSONData): TJSONData;
var
  OrderText: String;
begin
  OrderText := '';
  if AParams is TJSONObject then OrderText := Trim(TJSONObject(AParams).Get('text', ''));
  if OrderText = '' then raise Exception.Create('Empty text');
  FOrders.Add(Format('%s (%s)', [OrderText, AContext.UserName]));
  ServerLog(Self, Format('Order from %s: %s', [AContext.UserName, OrderText]));
  FServer.Broadcast('orders.changed');   // every open form reloads
  Result := nil;
end;

procedure TFormMain.BtnStartClick(Sender: TObject);
var
  i, k, NextUid: Integer;
  Parts: TStringArray;
  Uid: String;
  Admin: Boolean;
begin
  if FServer.Active then begin
    Screen.Cursor := crHourGlass;
    try
      FServer.Active := False;
    finally
      Screen.Cursor := crDefault;
    end;
    BtnStart.Caption := 'Start';
    PanelTop.Enabled := True;
    Exit;
  end;

  // ~300 ms per user: HashPassword is a deliberately slow hash
  Screen.Cursor := crHourGlass;
  try
  // user:password[:uid][:admin]; admin may use /api/sessions;
  // without a uid, number them from 1001 (exported as WEBDESKTOP_UID)
  FUsers.Users.Clear;
  NextUid := 1001;
  for i := 0 to MemoUsers.Lines.Count - 1 do begin
    Parts := Trim(MemoUsers.Lines[i]).Split(':');
    if (Length(Parts) < 2) or (Parts[0] = '') then Continue;
    Uid := '';
    Admin := False;
    for k := 2 to High(Parts) do
      if SameText(Parts[k], 'admin') then Admin := True
      else if Parts[k] <> '' then Uid := Parts[k];
    if Uid = '' then begin
      Uid := IntToStr(NextUid);
      Inc(NextUid);
    end;
    FUsers.AddUser(Parts[0], TWDUserListAuthenticator.HashPassword(Parts[1]), Admin, Uid);
  end;
  finally
    Screen.Cursor := crDefault;
  end;
  if ChkAuth.Checked and (FUsers.Users.Count = 0) then begin
    ShowMessage('Add at least one user (user:password).');
    Exit;
  end;

  // width x height: fixed resolution, or the default if the browser doesn't report one
  FServer.ResolutionMode := TWDResolutionMode(CbResMode.ItemIndex);
  FServer.Width := EdWidth.Value;
  FServer.Height := EdHeight.Value;
  FServer.HTTPPort := EdHttpPort.Value;
  FServer.WebSocketPort := EdWsPort.Value;
  FServer.SessionCommand := EdCommand.Text;
  FServer.RequireAuthentication := ChkAuth.Checked;
  FServer.SessionPolicy := spPerUser;  // one desktop per user
  if ChkHome.Checked then
    FServer.UserHomeBase := UserHomesBase
  else
    FServer.UserHomeBase := '';
  FServer.Active := True;
  BtnStart.Caption := 'Stop';
  ServerLog(Self, Format('Open http://localhost:%d/ or http://localhost:%0:d/screen/TFormOrders',
    [FServer.HTTPPort]));
end;

procedure TFormMain.ServerLog(Sender: TObject; const Msg: String);
begin
  MemoLog.Lines.Add(Msg);
  if GetEnvironmentVariable('WD_AUTOSTART') = '1' then WriteLn(Msg);
end;

procedure TFormMain.ServerSessionEvent(Sender: TObject;
  Kind: TWDSessionEventKind; const Info: TWDSessionInfo);
begin
  MemoLog.Lines.Add(Format('  session %s (%s, %s): %s',
    [Info.Id, Info.UserName, Info.DisplayName, EventNames[Kind]]));
  TimerSessionsTimer(nil);
end;

procedure TFormMain.TimerSessionsTimer(Sender: TObject);
var
  List: TWDSessionInfoArray;
  i: Integer;
  Sel: String;
  It: TListItem;
begin
  Sel := SelectedSessionId;
  List := FServer.Sessions;
  LvSessions.Items.BeginUpdate;
  try
    LvSessions.Items.Clear;
    for i := 0 to High(List) do begin
      It := LvSessions.Items.Add;
      It.Caption := List[i].Id;
      It.SubItems.Add(Format('%s (uid %s)', [List[i].UserName, List[i].UserId]));
      It.SubItems.Add(List[i].DisplayName);
      It.SubItems.Add(Format('%dx%d', [List[i].Width, List[i].Height]));
      It.SubItems.Add(StateNames[List[i].State]);
      It.SubItems.Add(IntToStr(List[i].Clients));
      It.SubItems.Add(IntToStr(List[i].IdleSeconds));
      if List[i].Id = Sel then It.Selected := True;
    end;
  finally
    LvSessions.Items.EndUpdate;
  end;
end;

function TFormMain.SelectedSessionId: String;
begin
  if Assigned(LvSessions.Selected) then
    Result := LvSessions.Selected.Caption
  else
    Result := '';
end;

procedure TFormMain.MiCloseClick(Sender: TObject);
begin
  if SelectedSessionId <> '' then
    FServer.CloseSession(SelectedSessionId, 'Closed by the operator');
end;

procedure TFormMain.MiLaunchClick(Sender: TObject);
var
  Cmd: String;
begin
  if SelectedSessionId = '' then Exit;
  Cmd := InputBox('Run in session', 'Command:', 'xeyes');
  if (Cmd <> '') and not FServer.LaunchInSession(SelectedSessionId, Cmd) then
    ShowMessage('Could not run the command.');
end;

procedure TFormMain.MiOpenClick(Sender: TObject);
begin
  OpenURL(Format('http://localhost:%d/', [FServer.HTTPPort]));
end;

end.
