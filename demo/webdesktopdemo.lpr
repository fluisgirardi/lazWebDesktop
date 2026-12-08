program webdesktopdemo;

{$mode objfpc}{$H+}

uses
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  Interfaces, Forms, wd_lclsession, umain, upedidos;


begin
  RequireDerivedFormResource := True;
  Application.Scaled := True;
  Application.Initialize;
  // started by the server for /tela/<class>? then show only that form
  if not WDRunSessionForm then
    Application.CreateForm(TFormMain, FormMain);
  Application.Run;
end.
