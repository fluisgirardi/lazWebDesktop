program wdtestapp;

{ Small LCL app to check input on the Windows backends (hidden desktop):
  edit, memo, button, check box, combo, main menu with Ctrl shortcuts,
  modal dialog. The status line shows the last KeyDown / click so a test
  script can read it from the screen. Build: lazbuild tests/winapp/wdtestapp.lpi }

{$mode objfpc}{$H+}

uses
  Interfaces, Classes, SysUtils, Forms, Controls, StdCtrls, Menus, Dialogs,
  LCLType, LCLProc;

type

  { TTestForm }

  TTestForm = class(TForm)
  private
    FEdit: TEdit;
    FMemo: TMemo;
    FButton: TButton;
    FCheck: TCheckBox;
    FCombo: TComboBox;
    FStatus: TLabel;
    FScroll: TScrollBar;
    FList, FDrop: TListBox;
    FClicks: Integer;
    procedure ScrollChange(Sender: TObject);
    procedure DropOver(Sender, Source: TObject; X, Y: Integer;
      State: TDragState; var Accept: Boolean);
    procedure DropDrop(Sender, Source: TObject; X, Y: Integer);
    procedure ButtonClick(Sender: TObject);
    procedure CountClick(Sender: TObject);
    procedure AboutClick(Sender: TObject);
    procedure QuitClick(Sender: TObject);
    procedure FormKeyDown(Sender: TObject; var Key: Word; Shift: TShiftState);
    procedure SetStatus(const S: String);
  public
    constructor CreateNew(AOwner: TComponent; Num: Integer = 0); override;
  end;

constructor TTestForm.CreateNew(AOwner: TComponent; Num: Integer);
var
  MM: TMainMenu;
  M, I: TMenuItem;
  N: Integer;
begin
  inherited CreateNew(AOwner, Num);
  Caption := 'WD test ' + GetEnvironmentVariable('WEBDESKTOP_USER');
  SetBounds(40, 40, 700, 380);
  KeyPreview := True;
  OnKeyDown := @FormKeyDown;

  MM := TMainMenu.Create(Self);
  Menu := MM;
  M := TMenuItem.Create(MM); M.Caption := '&Arquivo'; MM.Items.Add(M);
  I := TMenuItem.Create(M); I.Caption := '&Contar'; I.ShortCut := ShortCut(VK_B, [ssCtrl]);
  I.OnClick := @CountClick; M.Add(I);
  I := TMenuItem.Create(M); I.Caption := '&Sobre...'; I.OnClick := @AboutClick; M.Add(I);
  I := TMenuItem.Create(M); I.Caption := 'Sai&r'; I.ShortCut := ShortCut(VK_Q, [ssCtrl]);
  I.OnClick := @QuitClick; M.Add(I);

  FEdit := TEdit.Create(Self);
  FEdit.Parent := Self;
  FEdit.SetBounds(10, 10, 250, 24);
  FEdit.Text := '';

  FMemo := TMemo.Create(Self);
  FMemo.Parent := Self;
  FMemo.SetBounds(10, 44, 250, 150);
  FMemo.ScrollBars := ssVertical;

  FButton := TButton.Create(Self);
  FButton.Parent := Self;
  FButton.SetBounds(280, 10, 160, 30);
  FButton.Caption := 'Clique aqui';
  FButton.OnClick := @ButtonClick;

  FCheck := TCheckBox.Create(Self);
  FCheck.Parent := Self;
  FCheck.SetBounds(280, 50, 160, 24);
  FCheck.Caption := 'Marcar';

  FCombo := TComboBox.Create(Self);
  FCombo.Parent := Self;
  FCombo.SetBounds(280, 84, 160, 24);
  FCombo.Items.CommaText := 'Um,Dois,Tres,Quatro';
  FCombo.ItemIndex := 0;

  FScroll := TScrollBar.Create(Self);
  FScroll.Parent := Self;
  FScroll.SetBounds(280, 120, 160, 20);
  FScroll.Max := 100;
  FScroll.PageSize := 10;
  FScroll.OnChange := @ScrollChange;

  // long list (window scroll bar) and drag & drop source/target
  FList := TListBox.Create(Self);
  FList.Parent := Self;
  FList.SetBounds(460, 10, 100, 190);
  for N := 1 to 60 do FList.Items.Add('item ' + IntToStr(N));
  FList.DragMode := dmAutomatic;

  FDrop := TListBox.Create(Self);
  FDrop.Parent := Self;
  FDrop.SetBounds(580, 10, 100, 190);
  FDrop.OnDragOver := @DropOver;
  FDrop.OnDragDrop := @DropDrop;

  FStatus := TLabel.Create(Self);
  FStatus.Parent := Self;
  FStatus.SetBounds(10, 210, 530, 24);
  FStatus.Font.Height := -16;
  FStatus.Caption := 'pronto';
end;

procedure TTestForm.SetStatus(const S: String);
begin
  FStatus.Caption := S;
end;

procedure TTestForm.ScrollChange(Sender: TObject);
begin
  SetStatus(Format('scrollbar %d', [FScroll.Position]));
end;

procedure TTestForm.DropOver(Sender, Source: TObject; X, Y: Integer;
  State: TDragState; var Accept: Boolean);
begin
  Accept := Source = FList;
end;

procedure TTestForm.DropDrop(Sender, Source: TObject; X, Y: Integer);
begin
  if FList.ItemIndex >= 0 then begin
    FDrop.Items.Add(FList.Items[FList.ItemIndex]);
    SetStatus('soltou ' + FList.Items[FList.ItemIndex]);
  end;
end;

procedure TTestForm.ButtonClick(Sender: TObject);
begin
  Inc(FClicks);
  SetStatus(Format('botao clicado %d', [FClicks]));
end;

procedure TTestForm.CountClick(Sender: TObject);
begin
  Inc(FClicks);
  SetStatus(Format('menu Contar (Ctrl+B) %d', [FClicks]));
end;

procedure TTestForm.AboutClick(Sender: TObject);
begin
  ShowMessage('Dialogo modal');
  SetStatus('dialogo fechado');
end;

procedure TTestForm.QuitClick(Sender: TObject);
begin
  Close;
end;

procedure TTestForm.FormKeyDown(Sender: TObject; var Key: Word; Shift: TShiftState);
var
  S: String;
begin
  S := '';
  if ssShift in Shift then S := S + 'Shift+';
  if ssCtrl in Shift then S := S + 'Ctrl+';
  if ssAlt in Shift then S := S + 'Alt+';
  SetStatus(Format('KeyDown %s%d', [S, Key]));
end;

var
  F: TTestForm;
begin
  Application.Initialize;
  Application.CreateForm(TTestForm, F);
  Application.Run;
end.
