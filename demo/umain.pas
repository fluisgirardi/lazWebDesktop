unit umain;

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, Forms, Controls, Graphics, Dialogs, StdCtrls, ExtCtrls,
  ComCtrls, Spin, Menus, LCLIntf, WebDesktopServer, wd_auth, wd_session;

type

  { TFormMain }

  TFormMain = class(TForm)
    BtnStart: TButton;
    ChkAuth: TCheckBox;
    EdCommand: TEdit;
    EdHeight: TSpinEdit;
    EdHttpPort: TSpinEdit;
    EdPass: TEdit;
    EdUser: TEdit;
    EdWidth: TSpinEdit;
    EdWsPort: TSpinEdit;
    LblCmd: TLabel;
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
    ('iniciando', 'ativa', 'falhou', 'encerrada');
  EventNames: array[TWDSessionEventKind] of String =
    ('iniciada', 'falhou', 'encerrada', 'cliente conectou', 'cliente saiu');

{ TFormMain }

procedure TFormMain.FormCreate(Sender: TObject);
begin
  FUsers := TWDUserListAuthenticator.Create(Self);
  FServer := TWebDesktopServer.Create(Self);
  FServer.Authenticator := FUsers;
  FServer.OnLog := @ServerLog;
  FServer.OnSessionEvent := @ServerSessionEvent;
end;

procedure TFormMain.FormDestroy(Sender: TObject);
begin
  FServer.Active := False;
end;

procedure TFormMain.BtnStartClick(Sender: TObject);
begin
  if FServer.Active then begin
    Screen.Cursor := crHourGlass;
    try
      FServer.Active := False;
    finally
      Screen.Cursor := crDefault;
    end;
    BtnStart.Caption := 'Ativar';
    PanelTop.Enabled := True;
    Exit;
  end;

  FUsers.Users.Clear;
  // primeiro usuario e administrador (pode usar /api/sessions)
  FUsers.AddUser(EdUser.Text, TWDUserListAuthenticator.HashPassword(EdPass.Text), True);

  FServer.Width := EdWidth.Value;
  FServer.Height := EdHeight.Value;
  FServer.HTTPPort := EdHttpPort.Value;
  FServer.WebSocketPort := EdWsPort.Value;
  FServer.SessionCommand := EdCommand.Text;
  FServer.RequireAuthentication := ChkAuth.Checked;
  FServer.SessionPolicy := spPerUser;
  FServer.Active := True;
  BtnStart.Caption := 'Desativar';
  ServerLog(Self, Format('Abra http://localhost:%d/', [FServer.HTTPPort]));
end;

procedure TFormMain.ServerLog(Sender: TObject; const Msg: String);
begin
  MemoLog.Lines.Add(Msg);
end;

procedure TFormMain.ServerSessionEvent(Sender: TObject;
  Kind: TWDSessionEventKind; const Info: TWDSessionInfo);
begin
  MemoLog.Lines.Add(Format('  sessao %s (%s, %s): %s',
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
      It.SubItems.Add(List[i].UserName);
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
    FServer.CloseSession(SelectedSessionId, 'Encerrada pelo operador');
end;

procedure TFormMain.MiLaunchClick(Sender: TObject);
var
  Cmd: String;
begin
  if SelectedSessionId = '' then Exit;
  Cmd := InputBox('Executar na sessao', 'Comando:', 'xeyes');
  if (Cmd <> '') and not FServer.LaunchInSession(SelectedSessionId, Cmd) then
    ShowMessage('Nao foi possivel executar o comando.');
end;

procedure TFormMain.MiOpenClick(Sender: TObject);
begin
  OpenURL(Format('http://localhost:%d/', [FServer.HTTPPort]));
end;

end.
