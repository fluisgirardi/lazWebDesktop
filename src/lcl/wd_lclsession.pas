unit wd_lclsession;

{ LCL side of /screen/<class> sessions (package webdesktop_lcl).

  In the .lpr of an LCL application that hosts TWebDesktopServer:

    begin
      Application.Initialize;
      if not WDRunSessionForm then                 // started by the server?
        Application.CreateForm(TFormMain, FormMain); // no: the master
      Application.Run;
    end.

  WDRunSessionForm returns False in the master. In a process started by the
  server for http://host/screen/<class> it connects to the master (wd_ipc),
  creates that registered form as the main form, borderless and covering the
  whole session (it follows the browser window), and returns True. Closing
  the form ends the process and so the session (logout). Losing the link to
  the master ends the process too.

  Dialogs and other forms the session form opens appear in the same session;
  place them over the main form (e.g. Position := poMainFormCenter) — there
  is no window manager to move them. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, Forms, Controls, wd_sessionapp;

function WDRunSessionForm: Boolean;

implementation

type
  TWDSessionFormHelper = class
  public
    Form: TForm;
    procedure Resized(AWidth, AHeight: Integer);
    procedure Disconnected(Sender: TObject);
  end;

var
  GHelper: TWDSessionFormHelper = nil;

procedure TWDSessionFormHelper.Resized(AWidth, AHeight: Integer);
begin
  if Assigned(Form) and (AWidth > 0) and (AHeight > 0) then
    Form.SetBounds(0, 0, AWidth, AHeight);
end;

procedure TWDSessionFormHelper.Disconnected(Sender: TObject);
begin
  // the master closed the session (or died): nothing left to serve
  Application.Terminate;
end;

function WDRunSessionForm: Boolean;
var
  C: TClass;
  F: TForm;
  W, H: Integer;
begin
  Result := WDIsSessionProcess;
  if not Result then Exit;
  C := WDFindSessionForm(WDSession.FormClassName);
  if (C = nil) or not C.InheritsFrom(TForm) then begin
    WriteLn(StdErr, 'webdesktop: tela nao registrada: ', WDSession.FormClassName);
    Halt(2);
  end;
  if not WDSession.Connect then begin
    WriteLn(StdErr, 'webdesktop: ', WDSession.LastError);
    Halt(3);
  end;
  GHelper := TWDSessionFormHelper.Create;
  WDSession.OnResize := @GHelper.Resized;
  WDSession.OnDisconnect := @GHelper.Disconnected;

  Application.CreateForm(TFormClass(C), F);
  GHelper.Form := F;
  // kiosk: the form is the whole session
  F.BorderStyle := bsNone;
  F.Position := poDesigned;
  F.WindowState := wsNormal;
  W := WDSession.Width;
  H := WDSession.Height;
  if (W > 0) and (H > 0) then F.SetBounds(0, 0, W, H);
end;

finalization
  FreeAndNil(GHelper);
end.
