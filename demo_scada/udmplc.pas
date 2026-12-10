unit udmplc;

{ The PLC connection of the demo: port, driver and tags, created by EVERY
  process (the master and each /screen/<class> session process).

  S7CommPlusDriver1.Redundancy.Mode = rmAuto: the processes of this machine
  elect one master for the group 'webdesktop_scada/plc'. The webdesktop master
  starts first and becomes it; the .lpr makes the session processes followers
  only (RedundancyModeOverride), so their port never opens the PLC: their tags
  get the values the master reads, over the redundancy channel.

  WD_DEMO_PLC=host[:port] in the environment points the port at another PLC
  (or a test server) without editing the form. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, tcp_udpport, S7PlusFamily, PLCTagNumber;

type

  { TDMPLC }

  TDMPLC = class(TDataModule)
    DBSilos_Silos_1_CodERP2: TPLCTagNumber;
    S7CommPlusDriver1: TS7CommPlusDriver;
    tagMArea_Clock_5Hz: TPLCTagNumber;
    TCP_UDPPort1: TTCP_UDPPort;
    procedure DataModuleCreate(Sender: TObject);
  end;

var
  DMPLC: TDMPLC;

implementation

{$R *.lfm}

{ TDMPLC }

procedure TDMPLC.DataModuleCreate(Sender: TObject);
var
  s: String;
  p: Integer;
  wasActive: Boolean;
begin
  s := GetEnvironmentVariable('WD_DEMO_PLC');
  if s = '' then Exit;
  // the address of an active port cannot change
  wasActive := TCP_UDPPort1.Active;
  TCP_UDPPort1.Active := False;
  p := Pos(':', s);
  if p > 0 then begin
    TCP_UDPPort1.Port := StrToIntDef(Copy(s, p + 1, MaxInt), TCP_UDPPort1.Port);
    s := Copy(s, 1, p - 1);
  end;
  TCP_UDPPort1.Host := s;
  TCP_UDPPort1.Active := wasActive;
end;

end.
