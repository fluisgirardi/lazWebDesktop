unit uorders;

{ Exported form: http://localhost:8080/screen/TFormOrders

  It runs in a process of its own (one per session); the order list lives in
  the memory of the master (TFormMain) and is reached through the IPC:
    orders.list    -> ["...", ...]
    orders.add {"text": ".."} -> the master broadcasts "orders.changed"
  so every open /screen/TFormOrders refreshes. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, Forms, Controls, StdCtrls, ExtCtrls, Dialogs, fpjson,
  wd_sessionapp;

type

  { TFormOrders }

  TFormOrders = class(TForm)
    BtnAdd: TButton;
    BtnClose: TButton;
    EdText: TEdit;
    LblUser: TLabel;
    LbOrders: TListBox;
    PanelBottom: TPanel;
    procedure BtnAddClick(Sender: TObject);
    procedure BtnCloseClick(Sender: TObject);
    procedure FormCreate(Sender: TObject);
  private
    procedure Reload;
    procedure SessionEvent(const AName: String; AData: TJSONData);
  end;

implementation

{$R *.lfm}

{ TFormOrders }

procedure TFormOrders.FormCreate(Sender: TObject);
begin
  // Language: the browser's (e.g. pt-BR), to pick a translation of the form
  LblUser.Caption := Format('User: %s (uid %s) - session %s - language: %s',
    [WDSession.UserName, WDSession.UserId, WDSession.SessionId, WDSession.Language]);
  if WDSession.Connected then begin
    WDSession.OnEvent := @SessionEvent;
    Reload;
  end;
end;

procedure TFormOrders.Reload;
var
  J: TJSONData;
  i: Integer;
begin
  J := WDSession.Call('orders.list');
  try
    LbOrders.Items.BeginUpdate;
    try
      LbOrders.Items.Clear;
      if J is TJSONArray then
        for i := 0 to J.Count - 1 do
          LbOrders.Items.Add(J.Items[i].AsString);
    finally
      LbOrders.Items.EndUpdate;
    end;
  finally
    J.Free;
  end;
end;

procedure TFormOrders.SessionEvent(const AName: String; AData: TJSONData);
begin
  if AName = 'orders.changed' then Reload;
end;

procedure TFormOrders.BtnAddClick(Sender: TObject);
begin
  if Trim(EdText.Text) = '' then Exit;
  try
    WDSession.Call('orders.add', TJSONObject.Create(['text', EdText.Text])).Free;
    EdText.Clear;
  except
    on E: Exception do MessageDlg('Server error: ' + E.Message, mtError, [mbOK], 0);
  end;
end;

procedure TFormOrders.BtnCloseClick(Sender: TObject);
begin
  Close;  // main form: ends the session (logout)
end;

initialization
  WDRegisterSessionForm(TFormOrders);
end.
