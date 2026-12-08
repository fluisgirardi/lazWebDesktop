unit upedidos;

{ Exported form: http://localhost:8080/tela/TFormPedidos

  It runs in a process of its own (one per session); the order list lives in
  the memory of the master (TFormMain) and is reached through the IPC:
    pedidos.listar    -> ["...", ...]
    pedidos.adicionar {"texto": ".."} -> the master broadcasts "pedidos.mudou"
  so every open /tela/TFormPedidos refreshes. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, Forms, Controls, StdCtrls, ExtCtrls, Dialogs, fpjson,
  wd_sessionapp;

type

  { TFormPedidos }

  TFormPedidos = class(TForm)
    BtnAdd: TButton;
    BtnClose: TButton;
    EdText: TEdit;
    LblUser: TLabel;
    LbPedidos: TListBox;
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

{ TFormPedidos }

procedure TFormPedidos.FormCreate(Sender: TObject);
begin
  LblUser.Caption := Format('Usuario: %s (uid %s) - sessao %s',
    [WDSession.UserName, WDSession.UserId, WDSession.SessionId]);
  if WDSession.Connected then begin
    WDSession.OnEvent := @SessionEvent;
    Reload;
  end;
end;

procedure TFormPedidos.Reload;
var
  J: TJSONData;
  i: Integer;
begin
  J := WDSession.Call('pedidos.listar');
  try
    LbPedidos.Items.BeginUpdate;
    try
      LbPedidos.Items.Clear;
      if J is TJSONArray then
        for i := 0 to J.Count - 1 do
          LbPedidos.Items.Add(J.Items[i].AsString);
    finally
      LbPedidos.Items.EndUpdate;
    end;
  finally
    J.Free;
  end;
end;

procedure TFormPedidos.SessionEvent(const AName: String; AData: TJSONData);
begin
  if AName = 'pedidos.mudou' then Reload;
end;

procedure TFormPedidos.BtnAddClick(Sender: TObject);
begin
  if Trim(EdText.Text) = '' then Exit;
  try
    WDSession.Call('pedidos.adicionar', TJSONObject.Create(['texto', EdText.Text])).Free;
    EdText.Clear;
  except
    on E: Exception do MessageDlg('Erro do servidor: ' + E.Message, mtError, [mbOK], 0);
  end;
end;

procedure TFormPedidos.BtnCloseClick(Sender: TObject);
begin
  Close;  // main form: ends the session (logout)
end;

initialization
  WDRegisterSessionForm(TFormPedidos);
end.
