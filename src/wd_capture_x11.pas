unit wd_capture_x11;

{ X11 frame source (see wd_backend): screen capture with XShmGetImage,
  cursor via XFixes, input injection via XTEST.

  The Xlib connection belongs exclusively to the capture thread that
  created this object. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, ctypes, ipc, x, xlib, xutil, xshm, xfixes,
  wd_backend, wd_xdisplay;

type

  { TWDX11FrameSource }

  TWDX11FrameSource = class(TWDFrameSource)
  private
    FHost: TWDXvfbHost;
    FDpy: PDisplay;
    FRoot: TWindow;
    FScr: PScreen;
    FHasXTest, FHasXFixes: Boolean;
    FW, FH: Integer;
    FShm: TXShmSegmentInfo;
    FXImg: PXImage;
    FSwapRB: Boolean;
    FCursorSerial: culong;
    FHaveCursor: Boolean;
    // keyboard
    FSpareKeycodes: array of TKeyCode;
    FSpareNext: Integer;
    FRemapped: array of record Sym: TKeySym; Code: TKeyCode; end;
    FPressedKeys: array[0..255] of Boolean;
    FPressedButtons: array[0..15] of Boolean;
    function SetupImage: Boolean;
    procedure FreeImage;
    function KeycodeFor(KeySym: TKeySym): TKeyCode;
  public
    constructor Create(AHost: TWDXvfbHost; ALog: TWDLogProc); reintroduce;
    destructor Destroy; override;
    function Open(out AWidth, AHeight: Integer): Boolean; override;
    procedure Close; override;
    function QuerySize(out AWidth, AHeight: Integer): Boolean; override;
    function SetCaptureSize(AWidth, AHeight: Integer): Boolean; override;
    function Grab(Dst: PByte): Boolean; override;
    function QueryPointer(out X, Y: Integer): Boolean; override;
    function CursorChanged(out ACursor: TWDCursorImage): Boolean; override;
    procedure InjectMotion(X, Y: Integer); override;
    procedure InjectButton(AButton: Integer; ADown: Boolean); override;
    procedure InjectKey(AKeySym: LongWord; ADown: Boolean); override;
    procedure ReleaseAll; override;
    procedure FlushInput; override;
  end;

implementation

uses
  wd_utils, wd_simd, wd_xtest;

const
  NoSymbol = 0;

{ TWDX11FrameSource }

constructor TWDX11FrameSource.Create(AHost: TWDXvfbHost; ALog: TWDLogProc);
begin
  inherited Create(ALog);
  FHost := AHost;
end;

destructor TWDX11FrameSource.Destroy;
begin
  Close;
  inherited Destroy;
end;

function TWDX11FrameSource.Open(out AWidth, AHeight: Integer): Boolean;
var
  Attr: TXWindowAttributes;
  evb, erb, maj, mn: cint;
  MinKC, MaxKC, PerCode, kc, j: cint;
  Map: PKeySym;
  Empty: Boolean;
begin
  Result := False;
  AWidth := 0;
  AHeight := 0;
  FDpy := FHost.OpenConnection;
  if FDpy = nil then begin
    Log('XOpenDisplay falhou');
    Exit;
  end;
  FRoot := DefaultRootWindow(FDpy);
  XGetWindowAttributes(FDpy, FRoot, @Attr);
  FScr := Attr.screen;
  FW := Attr.width;
  FH := Attr.height;

  FHasXTest := XTestQueryExtension(FDpy, @evb, @erb, @maj, @mn) <> 0;
  if not FHasXTest then Log('Extensao XTEST ausente: entrada desabilitada');
  FHasXFixes := XFixesQueryExtension(FDpy, @evb, @erb);

  if not SetupImage then Exit;

  // keycodes without symbols: used for keys outside the layout (accents etc.)
  XDisplayKeycodes(FDpy, @MinKC, @MaxKC);
  Map := XGetKeyboardMapping(FDpy, MinKC, MaxKC - MinKC + 1, @PerCode);
  if Map <> nil then begin
    for kc := MaxKC downto MinKC do begin
      Empty := True;
      for j := 0 to PerCode - 1 do
        if Map[(kc - MinKC) * PerCode + j] <> NoSymbol then begin
          Empty := False;
          Break;
        end;
      if Empty then begin
        SetLength(FSpareKeycodes, Length(FSpareKeycodes) + 1);
        FSpareKeycodes[High(FSpareKeycodes)] := kc;
        if Length(FSpareKeycodes) >= 8 then Break;
      end;
    end;
    XFree(Map);
  end;

  Log(Format('Captura iniciada %dx%d, XTEST=%s, XFIXES=%s, teclas livres=%d',
    [FW, FH, BoolToStr(FHasXTest, True), BoolToStr(FHasXFixes, True),
     Length(FSpareKeycodes)]));
  AWidth := FW;
  AHeight := FH;
  Result := True;
end;

procedure TWDX11FrameSource.Close;
begin
  if Assigned(FDpy) then begin
    ReleaseAll;
    FreeImage;
    TWDXvfbHost.CloseConnection(FDpy);
    FDpy := nil;
  end;
  FreeImage;
end;

function TWDX11FrameSource.SetupImage: Boolean;
begin
  Result := False;
  // XShm: private segment, marked for removal as soon as it is attached
  FShm := Default(TXShmSegmentInfo);
  FXImg := XShmCreateImage(FDpy, DefaultVisualOfScreen(FScr),
    DefaultDepthOfScreen(FScr), ZPixmap, nil, @FShm, FW, FH);
  if FXImg = nil then begin
    Log('XShmCreateImage falhou');
    Exit;
  end;
  if FXImg^.bits_per_pixel <> 32 then begin
    Log(Format('bits_per_pixel=%d nao suportado (use profundidade 24)', [FXImg^.bits_per_pixel]));
    Exit;
  end;
  FShm.shmid := shmget(IPC_PRIVATE, FXImg^.bytes_per_line * FXImg^.height, IPC_CREAT or &600);
  if FShm.shmid < 0 then begin
    Log('shmget falhou');
    Exit;
  end;
  FShm.shmaddr := shmat(FShm.shmid, nil, 0);
  FShm.readOnly := 0;
  FXImg^.data := FShm.shmaddr;
  if XShmAttach(FDpy, @FShm) = 0 then begin
    Log('XShmAttach falhou');
    Exit;
  end;
  XSync(FDpy, 0);
  shmctl(FShm.shmid, IPC_RMID, nil);

  FSwapRB := (FXImg^.red_mask = $00FF0000) and (FXImg^.blue_mask = $000000FF);
  Result := True;
end;

procedure TWDX11FrameSource.FreeImage;
begin
  if Assigned(FXImg) then begin
    if FShm.shmaddr <> nil then begin
      XShmDetach(FDpy, @FShm);
      XSync(FDpy, 0);
      shmdt(FShm.shmaddr);
      FShm.shmaddr := nil;
    end;
    FXImg^.data := nil;
    XDestroyImage(FXImg);
    FXImg := nil;
  end;
end;

function TWDX11FrameSource.QuerySize(out AWidth, AHeight: Integer): Boolean;
var
  RootRet: TWindow;
  gx, gy: cint;
  gw, gh, bw, depth: cuint;
begin
  // detects any size change (ours or from an xrandr inside the session)
  Result := XGetGeometry(FDpy, FRoot, @RootRet, @gx, @gy, @gw, @gh, @bw, @depth) <> 0;
  AWidth := gw;
  AHeight := gh;
end;

function TWDX11FrameSource.SetCaptureSize(AWidth, AHeight: Integer): Boolean;
begin
  FreeImage;
  FW := AWidth;
  FH := AHeight;
  Result := SetupImage;
end;

function TWDX11FrameSource.Grab(Dst: PByte): Boolean;
var
  Row, LineSize: Integer;
begin
  // failure (e.g. the screen changed size between QuerySize and here): the
  // wd_xdisplay error handler absorbs the BadMatch; the next tick adjusts
  Result := XShmGetImage(FDpy, FRoot, FXImg, 0, 0, AllPlanes) <> 0;
  WDTakeLastXError(FDpy);
  if not Result then Exit;
  LineSize := FW * 4;
  if FXImg^.bytes_per_line = LineSize then
    memcpy(Dst, FXImg^.data, SizeUInt(LineSize) * FH)
  else
    for Row := 0 to FH - 1 do
      memcpy(Dst + Row * LineSize, FXImg^.data + Row * FXImg^.bytes_per_line, LineSize);
  if FSwapRB then
    SwapRB_SetA(Dst, SizeInt(LineSize) * FH, $FF);
end;

function TWDX11FrameSource.QueryPointer(out X, Y: Integer): Boolean;
var
  RootRet, ChildRet: TWindow;
  rx, ry, wx, wy: cint;
  Mask: cuint;
begin
  Result := XQueryPointer(FDpy, FRoot, @RootRet, @ChildRet, @rx, @ry, @wx, @wy, @Mask);
  X := rx;
  Y := ry;
end;

function TWDX11FrameSource.CursorChanged(out ACursor: TWDCursorImage): Boolean;
var
  Img: PXFixesCursorImage;
  i, N: Integer;
  P: culong;
  A, R, G, B: Byte;
  Dst: PByte;
begin
  Result := False;
  ACursor := Default(TWDCursorImage);
  if not FHasXFixes then Exit;
  Img := XFixesGetCursorImage(FDpy);
  if Img = nil then Exit;
  try
    if FHaveCursor and (Img^.cursor_serial = FCursorSerial) then Exit;
    FCursorSerial := Img^.cursor_serial;
    FHaveCursor := True;
    N := Img^.width * Img^.height;
    ACursor.Width := Img^.width;
    ACursor.Height := Img^.height;
    ACursor.HotX := Img^.xhot;
    ACursor.HotY := Img^.yhot;
    SetLength(ACursor.Pixels, N * 4);
    Dst := @ACursor.Pixels[0];
    // pixels: premultiplied ARGB in culong (64 bits on x86_64)
    for i := 0 to N - 1 do begin
      P := Img^.pixels[i];
      A := (P shr 24) and $FF;
      R := (P shr 16) and $FF;
      G := (P shr 8) and $FF;
      B := P and $FF;
      if (A > 0) and (A < 255) then begin
        R := Min255(R * 255 div A);
        G := Min255(G * 255 div A);
        B := Min255(B * 255 div A);
      end;
      Dst[0] := R; Dst[1] := G; Dst[2] := B; Dst[3] := A;
      Inc(Dst, 4);
    end;
    Result := True;
  finally
    XFree(Img);
  end;
end;

function TWDX11FrameSource.KeycodeFor(KeySym: TKeySym): TKeyCode;
var
  i: Integer;
  Syms: array[0..1] of TKeySym;
begin
  Result := XKeysymToKeycode(FDpy, KeySym);
  if Result <> 0 then Exit;
  for i := 0 to High(FRemapped) do
    if FRemapped[i].Sym = KeySym then Exit(FRemapped[i].Code);
  if Length(FSpareKeycodes) = 0 then Exit(0);

  // remap a spare keycode (round-robin) to the requested keysym
  Result := FSpareKeycodes[FSpareNext];
  FSpareNext := (FSpareNext + 1) mod Length(FSpareKeycodes);
  for i := High(FRemapped) downto 0 do
    if FRemapped[i].Code = Result then
      Delete(FRemapped, i, 1);
  Syms[0] := KeySym;
  Syms[1] := KeySym;
  XChangeKeyboardMapping(FDpy, Result, 2, @Syms[0], 1);
  XSync(FDpy, 0);
  SetLength(FRemapped, Length(FRemapped) + 1);
  FRemapped[High(FRemapped)].Sym := KeySym;
  FRemapped[High(FRemapped)].Code := Result;
end;

procedure TWDX11FrameSource.InjectMotion(X, Y: Integer);
begin
  if FHasXTest then XTestFakeMotionEvent(FDpy, -1, X, Y, 0);
end;

procedure TWDX11FrameSource.InjectButton(AButton: Integer; ADown: Boolean);
begin
  if not FHasXTest or (AButton < Low(FPressedButtons)) or
     (AButton > High(FPressedButtons)) then Exit;
  XTestFakeButtonEvent(FDpy, AButton, Ord(ADown), 0);
  FPressedButtons[AButton] := ADown;
end;

procedure TWDX11FrameSource.InjectKey(AKeySym: LongWord; ADown: Boolean);
var
  KC: TKeyCode;
begin
  if not FHasXTest then Exit;
  KC := KeycodeFor(TKeySym(AKeySym));
  if KC = 0 then Exit;
  if not ADown and not FPressedKeys[KC] then Exit;
  XTestFakeKeyEvent(FDpy, KC, Ord(ADown), 0);
  FPressedKeys[KC] := ADown;
end;

procedure TWDX11FrameSource.ReleaseAll;
var
  i: Integer;
begin
  if not FHasXTest or (FDpy = nil) then Exit;
  for i := Low(FPressedKeys) to High(FPressedKeys) do
    if FPressedKeys[i] then begin
      XTestFakeKeyEvent(FDpy, i, 0, 0);
      FPressedKeys[i] := False;
    end;
  for i := Low(FPressedButtons) to High(FPressedButtons) do
    if FPressedButtons[i] then begin
      XTestFakeButtonEvent(FDpy, i, 0, 0);
      FPressedButtons[i] := False;
    end;
  XFlush(FDpy);
end;

procedure TWDX11FrameSource.FlushInput;
begin
  if FDpy <> nil then XFlush(FDpy);
end;

end.
