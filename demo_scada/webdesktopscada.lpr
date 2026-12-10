program webdesktopscada;

{ lazWebDesktop + PascalSCADA: one PLC connection shared by every session.

  The master (this program started normally) runs TWebDesktopServer and owns
  the connection to the S7-1500 (udmplc). Each http://host/screen/TFormPLCValues is
  this same executable started inside a session; it creates the same data
  module, but its driver is a redundancy FOLLOWER: it never connects to the
  PLC and its tags get the values the master reads. The exported form only
  shows values.

  See PascalSCADA docs/site/en/driver-redundancy.md. }

{$mode objfpc}{$H+}

uses
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  Interfaces, Forms, wd_sessionapp, wd_lclsession, redundancytypes,
  udmplc, umain, uplcvalues;


begin
  RequireDerivedFormResource := True;
  Application.Scaled := True;
  Application.Initialize;
  // a session process ends with the user's logout: it must never own the PLC
  // connection. Before the data module is created (its drivers elect when loaded).
  if WDIsSessionProcess then
    RedundancyModeOverride := rmFollowerOnly;
  // both roles: the PLC connection (master) or its mirror (session)
  Application.CreateForm(TDMPLC, DMPLC);
  // started by the server for /screen/<class>? then show only that form
  if not WDRunSessionForm then
    Application.CreateForm(TFormMain, FormMain);
  Application.Run;
end.
