unit uplcvalues;

{ Exported form: http://localhost:8080/screen/TFormPLCValues

  It runs in a process of its own (one per session) and only SHOWS tag
  values. Its tags are those of DMPLC, which this process also creates; the
  driver there is a redundancy follower (see the .lpr), so this process never
  connects to the PLC: the values come from the webdesktop master process,
  the only one connected. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, Forms, Controls, StdCtrls, ExtCtrls, HMILabel, HMIEdit,
  HMITrackBar, hmicolorpropertyconnector, wd_sessionapp;

type

  { TFormPLCValues }

  TFormPLCValues = class(TForm)
    HMIClock: THMILabel;
    HMIColorPropertyConnector1: THMIColorPropertyConnector;
    HMIEdit1: THMIEdit;
    HMITrackBar1: THMITrackBar;
    LblClock: TLabel;
    LblStatus: TLabel;
    LblUser: TLabel;
    Memo1: TMemo;
    Panel1: TPanel;
    TimerStatus: TTimer;
    procedure FormCreate(Sender: TObject);
    procedure TimerStatusTimer(Sender: TObject);
  end;

implementation

{$R *.lfm}

uses udmplc, redundancytypes;

{ TFormPLCValues }

procedure TFormPLCValues.FormCreate(Sender: TObject);
begin
  LblUser.Caption := Format('User: %s - session %s',
    [WDSession.UserName, WDSession.SessionId]);
  // the tags live in the data module, created before this form (.lpr)
  HMIClock.PLCTag := DMPLC.tagMArea_Clock_5Hz;
  TimerStatusTimer(nil);
end;

procedure TFormPLCValues.TimerStatusTimer(Sender: TObject);
var
  s: String;
begin
  // a follower's port never opens: ReallyActive is the master's connection
  if DMPLC.TCP_UDPPort1.ReallyActive then
    s := 'PLC connected (through the master process)'
  else
    s := 'PLC not connected';
  LblStatus.Caption := Format('%s - driver: %s',
    [s, RedundancyRoleName(DMPLC.S7CommPlusDriver1.RedundancyRole)]);
end;

initialization
  WDRegisterSessionForm(TFormPLCValues);
end.
