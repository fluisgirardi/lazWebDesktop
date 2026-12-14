unit wd_xrandr;

{ Minimal libXrandr (RandR 1.2) bindings and display resizing.

  Xvfb supports RandR, but the maximum size is the size it was started with
  ("-screen 0 WxH"). Modes created by an X client are destroyed when it
  disconnects, so resizing must be done over a connection that stays open
  (the display's control connection, see TWDVirtualDisplay.Resize). }

{$mode objfpc}{$H+}
{$packrecords c}

interface

uses
  ctypes, x, xlib;

const
  LIBXRANDR = 'Xrandr';
  RR_Rotate_0 = 1;

type
  TRRMode = TXID;
  TRRCrtc = TXID;
  TRROutput = TXID;
  PRRCrtc = ^TRRCrtc;
  PRROutput = ^TRROutput;

  PXRRModeInfo = ^TXRRModeInfo;
  TXRRModeInfo = record
    id: TRRMode;
    width, height: cuint;
    dotClock: culong;
    hSyncStart, hSyncEnd, hTotal, hSkew: cuint;
    vSyncStart, vSyncEnd, vTotal: cuint;
    name: PChar;
    nameLength: cuint;
    modeFlags: culong;
  end;

  PXRRScreenResources = ^TXRRScreenResources;
  TXRRScreenResources = record
    timestamp, configTimestamp: TTime;
    ncrtc: cint;
    crtcs: PRRCrtc;
    noutput: cint;
    outputs: PRROutput;
    nmode: cint;
    modes: PXRRModeInfo;
  end;

function XRRQueryExtension(dpy: PDisplay; event_base, error_base: Pcint): TBoolResult; cdecl; external LIBXRANDR;
function XRRGetScreenResources(dpy: PDisplay; window: TWindow): PXRRScreenResources; cdecl; external LIBXRANDR;
procedure XRRFreeScreenResources(res: PXRRScreenResources); cdecl; external LIBXRANDR;
function XRRGetScreenSizeRange(dpy: PDisplay; window: TWindow;
  minWidth, minHeight, maxWidth, maxHeight: Pcint): TStatus; cdecl; external LIBXRANDR;
function XRRCreateMode(dpy: PDisplay; window: TWindow; modeInfo: PXRRModeInfo): TRRMode; cdecl; external LIBXRANDR;
procedure XRRAddOutputMode(dpy: PDisplay; output: TRROutput; mode: TRRMode); cdecl; external LIBXRANDR;
procedure XRRDeleteOutputMode(dpy: PDisplay; output: TRROutput; mode: TRRMode); cdecl; external LIBXRANDR;
procedure XRRDestroyMode(dpy: PDisplay; mode: TRRMode); cdecl; external LIBXRANDR;
function XRRSetCrtcConfig(dpy: PDisplay; resources: PXRRScreenResources; crtc: TRRCrtc;
  timestamp: TTime; x, y: cint; mode: TRRMode; rotation: cushort;
  outputs: PRROutput; noutputs: cint): TStatus; cdecl; external LIBXRANDR;
procedure XRRSetScreenSize(dpy: PDisplay; window: TWindow; width, height,
  mmWidth, mmHeight: cint); cdecl; external LIBXRANDR;

{ Changes the display resolution to AW x AH (limited to the X server maximum).
  Returns False with AError filled in if it is not possible. Must be called
  by the thread that owns ADpy. }
function WDResizeScreen(ADpy: PDisplay; AW, AH: Integer; out AError: String): Boolean;
{ Maximum size accepted by the X server (0 if RandR is unavailable). }
procedure WDScreenSizeRange(ADpy: PDisplay; out AMinW, AMinH, AMaxW, AMaxH: Integer);

implementation

uses
  SysUtils, wd_xdisplay;

procedure WDScreenSizeRange(ADpy: PDisplay; out AMinW, AMinH, AMaxW, AMaxH: Integer);
var
  evb, erb, a, b, c, d: cint;
begin
  AMinW := 0; AMinH := 0; AMaxW := 0; AMaxH := 0;
  if not XRRQueryExtension(ADpy, @evb, @erb) then Exit;
  if XRRGetScreenSizeRange(ADpy, DefaultRootWindow(ADpy), @a, @b, @c, @d) = 0 then Exit;
  AMinW := a; AMinH := b; AMaxW := c; AMaxH := d;
end;

function WDResizeScreen(ADpy: PDisplay; AW, AH: Integer; out AError: String): Boolean;
var
  Root: TWindow;
  Res: PXRRScreenResources;
  Mode: TRRMode;
  MI: TXRRModeInfo;
  Name: AnsiString;
  Output: TRROutput;
  i, MinW, MinH, MaxW, MaxH: Integer;
  LastErr: Integer;
begin
  Result := False;
  AError := '';
  WDScreenSizeRange(ADpy, MinW, MinH, MaxW, MaxH);
  if MaxW = 0 then begin
    AError := 'RandR not available in the X server';
    Exit;
  end;
  if (AW < MinW) or (AH < MinH) or (AW > MaxW) or (AH > MaxH) then begin
    AError := Format('%dx%d outside the range %dx%d..%dx%d', [AW, AH, MinW, MinH, MaxW, MaxH]);
    Exit;
  end;

  Root := DefaultRootWindow(ADpy);
  // X errors on this connection are absorbed by the wd_xdisplay handler
  XSync(ADpy, 0);
  WDTakeLastXError(ADpy);
  Res := XRRGetScreenResources(ADpy, Root);
  try
    if (Res = nil) or (Res^.ncrtc < 1) or (Res^.noutput < 1) then begin
      AError := 'RandR without CRTC/output';
      Exit;
    end;
    Output := Res^.outputs[0];

    // reuse an existing mode of the same size
    Mode := 0;
    for i := 0 to Res^.nmode - 1 do
      if (Res^.modes[i].width = cuint(AW)) and (Res^.modes[i].height = cuint(AH)) then begin
        Mode := Res^.modes[i].id;
        Break;
      end;
    if Mode = 0 then begin
      Name := Format('%dx%d', [AW, AH]);
      MI := Default(TXRRModeInfo);
      MI.width := AW;
      MI.height := AH;
      MI.dotClock := culong(AW + 4) * culong(AH + 4) * 60; // nominal 60 Hz
      MI.hSyncStart := AW + 1; MI.hSyncEnd := AW + 2; MI.hTotal := AW + 4;
      MI.vSyncStart := AH + 1; MI.vSyncEnd := AH + 2; MI.vTotal := AH + 4;
      MI.name := PChar(Name);
      MI.nameLength := Length(Name);
      Mode := XRRCreateMode(ADpy, Root, @MI);
      if Mode = 0 then begin
        AError := 'XRRCreateMode failed';
        Exit;
      end;
    end;
    XRRAddOutputMode(ADpy, Output, Mode);  // already associated: ignored/BadMatch

    // turn the CRTC off, set the framebuffer size and turn it back on with the new mode
    XRRSetCrtcConfig(ADpy, Res, Res^.crtcs[0], CurrentTime, 0, 0, 0, RR_Rotate_0, nil, 0);
    XRRSetScreenSize(ADpy, Root, AW, AH, Round(AW * 25.4 / 96), Round(AH * 25.4 / 96));
    if XRRSetCrtcConfig(ADpy, Res, Res^.crtcs[0], CurrentTime, 0, 0, Mode, RR_Rotate_0,
      @Output, 1) <> 0 then
      AError := 'XRRSetCrtcConfig failed';
    XSync(ADpy, 0);
    Result := AError = '';
  finally
    if Res <> nil then XRRFreeScreenResources(Res);
    XSync(ADpy, 0);
  end;
  // BadMatch from AddOutputMode (mode already associated) is expected and harmless
  LastErr := WDTakeLastXError(ADpy);
  if Result and (LastErr <> 0) and (LastErr <> BadMatch) then begin
    AError := 'X error ' + IntToStr(LastErr);
    Result := False;
  end;
end;

end.
