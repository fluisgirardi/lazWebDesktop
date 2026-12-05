unit wd_capture_win;

{ Windows frame sources (see wd_backend, wd_windesktop and
  docs/WINDOWS_PORT.md). Both are created, used and freed by the session's
  capture thread only.

  TWDWinConsoleSource (bkWinConsole) - the real interactive desktop:
    GDI BitBlt of the whole virtual screen (CAPTUREBLT: includes layered
    windows), cursor from GetCursorInfo, input with SendInput.
    Limits: UAC/lock screen (secure desktop) can't be captured; input can't
    reach elevated windows unless the server is elevated (UIPI).

  TWDWinHiddenSource (bkWinHiddenDesktop) - a desktop made with
    CreateDesktop. Nothing composes it on screen (DWM only shows the input
    desktop), so each frame is composed here: the desktop's top-level
    windows, bottom to top, each one painted with PrintWindow into its own
    bitmap (kept as a cache: a hung window shows its last image), over a
    solid background. SendInput only reaches the input desktop, so input is
    POSTED as window messages:
      - mouse: the target is found by walking the windows (top-level z-order,
        then visible enabled children); mouse capture is emulated (after a
        button down the same window gets the messages until the last button
        up, or the window the app captured, GetGUIThreadInfo); double clicks
        for CS_DBLCLKS classes; wheel to the window under the pointer;
      - non-client: DefWindowProc's move/size loops read the real mouse, so
        caption drag and border resize are done here with SetWindowPos;
        close/maximize buttons become WM_SYSCOMMAND (minimize is ignored:
        there is no taskbar to bring the window back);
      - activation/keyboard: the capture thread attaches its input to the
        active window's thread (AttachThreadInput) so that SetActiveWindow
        works and SetKeyboardState sets the key state the app sees
        (GetKeyState(VK_CONTROL) for shortcuts, Shift/AltGr for
        TranslateMessage). Characters that the app's keyboard layout can
        produce with the current modifiers are posted as WM_KEYDOWN/UP (the
        app's TranslateMessage makes the WM_CHAR); others go as WM_CHAR.
    Known limits (research items in WINDOWS_PORT §M3): menus opened with
    the mouse and scroll bar dragging run modal loops that read the real
    mouse; GPU-rendered content (DirectX, Chromium, WinUI/UWP) may come out
    black; drag and drop between windows doesn't work. }

{$mode objfpc}{$H+}

interface

{$IFDEF WINDOWS}

uses
  Classes, SysUtils, Windows, wd_backend, wd_winapi, wd_windesktop;

type
  { 32-bit top-down DIB section selected into its own memory DC. }
  TWDDib = record
    DC: HDC;
    Bmp: HBITMAP;
    Old: HGDIOBJ;
    Bits: PByte;
    W, H: Integer;
  end;

  { A key pressed through a source (released by ReleaseAll / key up). }
  TWDPressedKey = record
    KeySym: LongWord;
    VK: Word;          // 0 = sent as a character (WM_CHAR / KEYEVENTF_UNICODE)
    Ext: Boolean;
    Ch: LongWord;      // character (VK = 0, or VK + explicit WM_CHAR)
  end;

  { TWDWinConsoleSource }

  TWDWinConsoleSource = class(TWDFrameSource)
  private
    FHost: TWDWinConsoleHost;
    FDib: TWDDib;
    FDxgi: TObject;   // TWDDxgiCapture (wd_dxgi), nil = GDI
    FVX, FVY, FW, FH: Integer;
    FLastCursor: HCURSOR;
    FHaveCursor: Boolean;
    FPressed: array of TWDPressedKey;
    FButtons: Word;   // bit n = X11 button n is down
    function OpenCapture: Boolean;
    procedure SendKeyVK(VK: Word; Ext, Down: Boolean);
    procedure SendUnicode(Ch: LongWord; Down: Boolean);
    procedure SendMouse(Flags: DWORD; Data: DWORD);
    function ModifierDown(VK1, VK2: Word): Boolean;
  public
    constructor Create(AHost: TWDWinConsoleHost; ALog: TWDLogProc); reintroduce;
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
  end;

  { TWDWinHiddenSource }

  TWDWinCacheEntry = record
    Wnd: HWND;
    Dib: TWDDib;
    Seen: Boolean;
    Mode: Integer;     // 0 undecided, 1 shared surface + DWM frame, 2 all by PrintWindow(2)
    LastFull: QWord;   // tick of the last PrintWindow(2) (0 = never)
    LastDComp: QWord;  // tick of the last check for DirectComposition content
    WasActive: Boolean;
  end;

  TWDWinHiddenSource = class(TWDFrameSource)
  private
    FHost: TWDWinHiddenHost;
    FDesk: HDESK;
    FShared: TObject;       // TWDSharedSurfaceReader, nil = PrintWindow only
    FMyTid: DWORD;
    FCanvas: TWDDib;
    FW, FH: Integer;
    FWins: TList;           // visible top-level windows, top to bottom
    FCache: array of TWDWinCacheEntry;
    FBackground: DWORD;     // BGRA
    // pointer / mouse
    FPtrX, FPtrY: Integer;
    FButtons: Word;         // bit n = X11 button n is down
    FMouseTarget: HWND;     // emulated capture while a button is down
    FNCDown: Boolean;       // the current press went to a non-client area
    FNCTarget: HWND;
    FNCHit: Integer;
    FPendingNC: HWND;       // close/max button pressed: act on release
    FPendingHit: Integer;
    FDragWnd: HWND;         // caption move / border resize in progress
    FDragHit: Integer;
    FDragX, FDragY: Integer;
    FDragRect: TRect;
    FLastClickTime: QWord;
    FLastClickWnd: HWND;
    FLastClickBtn: Integer;
    FLastClickX, FLastClickY: Integer;
    FHoverWnd: HWND;
    // scroll bar tracked by us (DefWindowProc's tracking loop reads the
    // real mouse): which bar, which part, thumb drag state, auto-repeat
    FSB: record
      Active: Boolean;
      Wnd: HWND;          // window that has the bar (or the scroll bar control)
      Notify: HWND;       // receives WM_xSCROLL (the window, or the control's parent)
      Ctl: HWND;          // lParam: the control, 0 for window bars
      Obj: LONG;          // OBJID_VSCROLL / OBJID_HSCROLL / OBJID_CLIENT
      Bar: Integer;       // SB_VERT / SB_HORZ / SB_CTL
      Vert: Boolean;
      Part: Integer;      // SB_LINEUP, SB_PAGEUP, SB_THUMBTRACK, SB_PAGEDOWN, SB_LINEDOWN
      Info: TWDScrollBarInfo;
      SI: TWDScrollInfo;
      StartA: Integer;    // pointer position along the bar when pressed
      LastPos: Integer;
      NextRepeat: QWord;
    end;
    FHoverHit: Integer;
    FLastCursor: HCURSOR;
    FHaveCursor: Boolean;
    // keyboard / activation
    FActive: HWND;
    FAttachedTid: DWORD;
    FAttachFailTid: DWORD;
    FKeyState: array[0..255] of Byte;   // logical state (our decisions)
    FApplied: array[0..255] of Byte;    // state given to the app (SetKeyboardState)
    FReleaseAt: QWord;                  // pending modifier release (tick), 0 = none
    FPressed: array of TWDPressedKey;
    procedure RefreshWindows;
    procedure FitWindow(H: HWND; IsNew: Boolean);
    function CacheIndex(H: HWND): Integer;
    function CacheHas(H: HWND): Boolean;
    procedure PaintWindow(var E: TWDWinCacheEntry; H: HWND);
    function TopLevelAt(X, Y: Integer): HWND;
    function ChildAt(AParent: HWND; X, Y: Integer): HWND;
    function WindowAt(X, Y: Integer; out ATop: HWND): HWND;
    function HitTest(var AWnd: HWND; X, Y: Integer): Integer;
    function CaptionButtonAt(ATop: HWND; X, Y, AHit: Integer): Integer;
    function OpenPopupMenu: HWND;
    procedure MenuBarClick(ATop: HWND; X, Y: Integer);
    function ScrollBarDown(ATarget: HWND; AHit, X, Y: Integer): Boolean;
    function ScrollPartAt(X, Y: Integer): Integer;
    procedure ScrollSend(ACode, APos: Integer);
    procedure ScrollDrag;
    procedure ScrollRepeat;
    procedure ScrollUp;
    procedure PopupMenuClick(APopup: HWND; X, Y: Integer);
    function MouseKeys: WPARAM;
    procedure PostClientMouse(AWnd: HWND; Msg: UINT; HiWord_: Word; X, Y: Integer);
    procedure PostNCMouse(AWnd: HWND; Msg: UINT; AHit, X, Y: Integer);
    procedure AttachTo(ATid: DWORD);
    procedure Activate(ATop: HWND);
    function KeyTarget(out ATid: DWORD): HWND;
    procedure UpdateKeyState(VK: Word; Down: Boolean);
    procedure ApplyKeyState;
    procedure FlushReleases(AWait: Boolean);
    procedure PostKey(ATarget: HWND; VK: Word; Ext, Down, Repeat_: Boolean;
      NoTranslate: Boolean = False);
    procedure PostChar(ATarget: HWND; Ch: LongWord);
    procedure DoDrag;
    function ButtonMsg(AButton: Integer; Down, Dbl: Boolean; out HiW: Word): UINT;
  public
    constructor Create(AHost: TWDWinHiddenHost; ALog: TWDLogProc); reintroduce;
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
  end;

{ X11 keysym -> virtual key (non-character keys). Ext = extended key flag. }
function WDKeySymToVK(AKeySym: LongWord; out VK: Word; out Ext: Boolean): Boolean;
{ X11 keysym -> Unicode code point (0 = not a character). }
function WDKeySymToChar(AKeySym: LongWord): LongWord;
{ Renders a cursor as RGBA (not premultiplied). }
function WDCursorToImage(ACursor: HCURSOR; out AImg: TWDCursorImage): Boolean;

{$ENDIF}

implementation

{$IFDEF WINDOWS}

uses
  Math, wd_utils, wd_simd, wd_dxgi;

const
  SWP_ASYNCWINDOWPOS_ = $4000;
  CAPTUREBLT_ = $40000000;
  BS_TYPEMASK = $0F;
  BS_GROUPBOX_ = $07;
  MIN_DRAG_W = 120;
  MIN_DRAG_H = 40;
  MAX_WIN_DIM = 8192;

{ ---------- helpers ---------- }

function DibCreate(var D: TWDDib; W, H: Integer): Boolean;
var
  BI: TBitmapInfo;
  P: Pointer;
begin
  Result := False;
  D := Default(TWDDib);
  if (W <= 0) or (H <= 0) then Exit;
  D.DC := CreateCompatibleDC(0);
  if D.DC = 0 then Exit;
  BI := Default(TBitmapInfo);
  BI.bmiHeader.biSize := SizeOf(BI.bmiHeader);
  BI.bmiHeader.biWidth := W;
  BI.bmiHeader.biHeight := -H;      // top-down
  BI.bmiHeader.biPlanes := 1;
  BI.bmiHeader.biBitCount := 32;
  BI.bmiHeader.biCompression := BI_RGB;
  P := nil;
  D.Bmp := CreateDIBSection(D.DC, BI, DIB_RGB_COLORS, P, 0, 0);
  if (D.Bmp = 0) or (P = nil) then begin
    DeleteDC(D.DC);
    D := Default(TWDDib);
    Exit;
  end;
  D.Bits := P;
  D.Old := SelectObject(D.DC, D.Bmp);
  D.W := W;
  D.H := H;
  Result := True;
end;

procedure DibFree(var D: TWDDib);
begin
  if D.DC <> 0 then begin
    SelectObject(D.DC, D.Old);
    DeleteDC(D.DC);
  end;
  if D.Bmp <> 0 then DeleteObject(D.Bmp);
  D := Default(TWDDib);
end;

function WindowClassIs(H: HWND; const AClass: String): Boolean;
var
  Cls: array[0..63] of Char;
begin
  Result := (GetClassNameA(H, @Cls[0], Length(Cls)) > 0) and
    SameText(PChar(@Cls[0]), AClass);
end;

function MakeLParamXY(X, Y: Integer): LPARAM; inline;
begin
  Result := LPARAM(DWORD(Word(SmallInt(X))) or (DWORD(Word(SmallInt(Y))) shl 16));
end;

function IsInRect(const R: TRect; X, Y: Integer): Boolean; inline;
begin
  Result := (X >= R.Left) and (X < R.Right) and (Y >= R.Top) and (Y < R.Bottom);
end;

function WDKeySymToVK(AKeySym: LongWord; out VK: Word; out Ext: Boolean): Boolean;
begin
  Result := True;
  Ext := False;
  VK := 0;
  case AKeySym of
    $FF08: VK := VK_BACK;
    $FF09: VK := VK_TAB;
    $FF0D: VK := VK_RETURN;
    $FF1B: VK := VK_ESCAPE;
    $FFFF: begin VK := VK_DELETE; Ext := True; end;
    $FF50: begin VK := VK_HOME; Ext := True; end;
    $FF51: begin VK := VK_LEFT; Ext := True; end;
    $FF52: begin VK := VK_UP; Ext := True; end;
    $FF53: begin VK := VK_RIGHT; Ext := True; end;
    $FF54: begin VK := VK_DOWN; Ext := True; end;
    $FF55: begin VK := VK_PRIOR; Ext := True; end;
    $FF56: begin VK := VK_NEXT; Ext := True; end;
    $FF57: begin VK := VK_END; Ext := True; end;
    $FF63: begin VK := VK_INSERT; Ext := True; end;
    $FFBE..$FFD5: VK := VK_F1 + (AKeySym - $FFBE);
    $FFE1: VK := VK_LSHIFT;
    $FFE2: VK := VK_RSHIFT;
    $FFE3: VK := VK_LCONTROL;
    $FFE4: begin VK := VK_RCONTROL; Ext := True; end;
    $FFE9: VK := VK_LMENU;
    $FFEA, $FE03: begin VK := VK_RMENU; Ext := True; end;  // Alt_R, AltGr
    $FFEB: begin VK := VK_LWIN; Ext := True; end;
    $FFEC: begin VK := VK_RWIN; Ext := True; end;
    $FFE5: VK := VK_CAPITAL;
    $FF7F: begin VK := VK_NUMLOCK; Ext := True; end;
    $FF14: VK := VK_SCROLL;
    $FF61: begin VK := VK_SNAPSHOT; Ext := True; end;
    $FF13: VK := VK_PAUSE;
    $FF67: begin VK := VK_APPS; Ext := True; end;
    $FFB0..$FFB9: VK := VK_NUMPAD0 + (AKeySym - $FFB0);
    $FF8D: begin VK := VK_RETURN; Ext := True; end;
    $FFAB: VK := VK_ADD;
    $FFAD: VK := VK_SUBTRACT;
    $FFAA: VK := VK_MULTIPLY;
    $FFAF: begin VK := VK_DIVIDE; Ext := True; end;
    $FFAE: VK := VK_DECIMAL;
  else
    Result := False;
  end;
end;

function WDKeySymToChar(AKeySym: LongWord): LongWord;
begin
  case AKeySym of
    $20..$7E, $A0..$FF: Result := AKeySym;
    $01000100..$0110FFFF: Result := AKeySym - $01000000;
  else
    Result := 0;
  end;
end;

function WDCursorToImage(ACursor: HCURSOR; out AImg: TWDCursorImage): Boolean;
var
  II: TWDIconInfo;
  BM: TBitmap;
  W, H, i, A, D, c: Integer;
  Blk, Wht: TWDDib;
  PB, PW, Dst: PByte;
  Inverted: Boolean;
begin
  Result := False;
  AImg := Default(TWDCursorImage);
  if ACursor = 0 then Exit;
  II := Default(TWDIconInfo);
  if not WD_GetIconInfo(ACursor, II) then Exit;
  try
    BM := Default(TBitmap);
    if II.hbmColor <> 0 then begin
      GetObject(II.hbmColor, SizeOf(BM), @BM);
      W := BM.bmWidth;
      H := BM.bmHeight;
    end else begin
      // monochrome: AND mask on top of XOR mask
      GetObject(II.hbmMask, SizeOf(BM), @BM);
      W := BM.bmWidth;
      H := BM.bmHeight div 2;
    end;
    if (W <= 0) or (H <= 0) or (W > 256) or (H > 256) then Exit;
    if not DibCreate(Blk, W, H) then Exit;
    if not DibCreate(Wht, W, H) then begin
      DibFree(Blk);
      Exit;
    end;
    try
      // draw over black and over white: the difference gives the alpha,
      // the black version the premultiplied colour; handles colour, alpha
      // and monochrome (AND/XOR) cursors alike
      FillChar(Blk.Bits^, W * H * 4, 0);
      FillChar(Wht.Bits^, W * H * 4, $FF);
      WD_DrawIconEx(Blk.DC, 0, 0, ACursor, W, H, 0, 0, DI_NORMAL);
      WD_DrawIconEx(Wht.DC, 0, 0, ACursor, W, H, 0, 0, DI_NORMAL);
      GdiFlush;
      AImg.Width := W;
      AImg.Height := H;
      AImg.HotX := II.xHotspot;
      AImg.HotY := II.yHotspot;
      SetLength(AImg.Pixels, W * H * 4);
      PB := Blk.Bits;
      PW := Wht.Bits;
      Dst := @AImg.Pixels[0];
      for i := 0 to W * H - 1 do begin
        // BGRA in the DIBs
        A := 0;
        Inverted := False;
        for c := 0 to 2 do begin
          D := Integer(PW[c]) - Integer(PB[c]);
          if D < 0 then Inverted := True;
          if 255 - D > A then A := 255 - D;
        end;
        if Inverted then begin
          // XOR pixel (e.g. the I-beam): shown opaque black
          Dst[0] := 0; Dst[1] := 0; Dst[2] := 0; Dst[3] := 255;
        end else begin
          if A > 255 then A := 255;
          if A > 0 then begin
            Dst[0] := Min255(Integer(PB[2]) * 255 div A);
            Dst[1] := Min255(Integer(PB[1]) * 255 div A);
            Dst[2] := Min255(Integer(PB[0]) * 255 div A);
          end else begin
            Dst[0] := 0; Dst[1] := 0; Dst[2] := 0;
          end;
          Dst[3] := A;
        end;
        Inc(PB, 4);
        Inc(PW, 4);
        Inc(Dst, 4);
      end;
      Result := True;
    finally
      DibFree(Blk);
      DibFree(Wht);
    end;
  finally
    if II.hbmMask <> 0 then DeleteObject(II.hbmMask);
    if II.hbmColor <> 0 then DeleteObject(II.hbmColor);
  end;
end;

type
  TDwmGetWindowAttribute = function(h: HWND; dwAttribute: DWORD;
    pvAttribute: Pointer; cbAttribute: DWORD): HRESULT; stdcall;

var
  GDwmLoaded: Boolean = False;
  GDwmGetWindowAttribute: TDwmGetWindowAttribute = nil;

const
  DWMWA_EXTENDED_FRAME_BOUNDS = 9;

{ Visible bounds of a top-level window (without the invisible resize
  border). False if DWM can't tell. }
function WDVisibleFrame(H: HWND; var R: TRect): Boolean;
var
  Lib: HMODULE;
  E: TRect;
begin
  Result := False;
  if not GDwmLoaded then begin
    GDwmLoaded := True;
    Lib := LoadLibrary('dwmapi.dll');
    if Lib <> 0 then
      Pointer(GDwmGetWindowAttribute) := GetProcAddress(Lib, 'DwmGetWindowAttribute');
  end;
  if not Assigned(GDwmGetWindowAttribute) then Exit;
  if GDwmGetWindowAttribute(H, DWMWA_EXTENDED_FRAME_BOUNDS, @E, SizeOf(E)) <> S_OK then
    Exit;
  if (E.Right <= E.Left) or (E.Bottom <= E.Top) then Exit;
  R := E;
  Result := True;
end;

{ ====================== TWDWinConsoleSource ====================== }

constructor TWDWinConsoleSource.Create(AHost: TWDWinConsoleHost; ALog: TWDLogProc);
begin
  inherited Create(ALog);
  FHost := AHost;
end;

destructor TWDWinConsoleSource.Destroy;
begin
  Close;
  inherited Destroy;
end;

function TWDWinConsoleSource.OpenCapture: Boolean;
var
  D: TWDDxgiCapture;
begin
  // DXGI Desktop Duplication: copies only what changed, nearly free on an
  // idle screen; GDI BitBlt copies the whole screen each frame (~39 ms for
  // 1920x966 in a VirtualBox VM). WEBDESKTOP_CAPTURE=gdi forces GDI.
  FreeAndNil(FDxgi);
  DibFree(FDib);
  if not SameText(SysUtils.GetEnvironmentVariable('WEBDESKTOP_CAPTURE'), 'gdi') then begin
    D := TWDDxgiCapture.Create(FLog);
    if D.Open(FVX, FVY, FW, FH) then begin
      FDxgi := D;
      Exit(True);
    end;
    Log('Captura DXGI indisponivel (' + D.LastError + '): usando GDI');
    D.Free;
  end;
  Result := DibCreate(FDib, FW, FH);
  if Result then Log('Captura GDI (BitBlt)')
  else Log('CreateDIBSection falhou');
end;

function TWDWinConsoleSource.Open(out AWidth, AHeight: Integer): Boolean;
begin
  Result := False;
  WDSetThreadDpiAware;
  if not QuerySize(AWidth, AHeight) then Exit;
  FW := AWidth;
  FH := AHeight;
  if not OpenCapture then Exit;
  Log(Format('Captura da tela real iniciada %dx%d (origem %d,%d)', [FW, FH, FVX, FVY]));
  Result := True;
end;

procedure TWDWinConsoleSource.Close;
begin
  if (FDib.DC <> 0) or (FDxgi <> nil) then ReleaseAll;
  FreeAndNil(FDxgi);
  DibFree(FDib);
end;

function TWDWinConsoleSource.QuerySize(out AWidth, AHeight: Integer): Boolean;
begin
  FVX := GetSystemMetrics(SM_XVIRTUALSCREEN);
  FVY := GetSystemMetrics(SM_YVIRTUALSCREEN);
  AWidth := GetSystemMetrics(SM_CXVIRTUALSCREEN);
  AHeight := GetSystemMetrics(SM_CYVIRTUALSCREEN);
  Result := (AWidth > 0) and (AHeight > 0);
end;

function TWDWinConsoleSource.SetCaptureSize(AWidth, AHeight: Integer): Boolean;
begin
  // monitors changed: start the capture again (DXGI or GDI)
  FW := AWidth;
  FH := AHeight;
  Result := OpenCapture;
end;

function TWDWinConsoleSource.Grab(Dst: PByte): Boolean;
var
  ScreenDC: HDC;
begin
  Result := False;
  if FDxgi <> nil then begin
    Result := TWDDxgiCapture(FDxgi).Grab(Dst);
    if Result then SwapRB_SetA(Dst, SizeInt(FW) * FH * 4, $FF);
    Exit;
  end;
  if FDib.DC = 0 then Exit;
  ScreenDC := GetDC(0);
  if ScreenDC = 0 then Exit;
  try
    // fails while the secure desktop (UAC, lock screen) is the input desktop
    Result := BitBlt(FDib.DC, 0, 0, FW, FH, ScreenDC, FVX, FVY, SRCCOPY or CAPTUREBLT_);
  finally
    ReleaseDC(0, ScreenDC);
  end;
  if not Result then Exit;
  GdiFlush;
  Move(FDib.Bits^, Dst^, SizeUInt(FW) * FH * 4);
  SwapRB_SetA(Dst, SizeInt(FW) * FH * 4, $FF);
end;

function TWDWinConsoleSource.QueryPointer(out X, Y: Integer): Boolean;
var
  P: TPoint;
begin
  Result := GetCursorPos(P);
  X := P.X - FVX;
  Y := P.Y - FVY;
end;

function TWDWinConsoleSource.CursorChanged(out ACursor: TWDCursorImage): Boolean;
var
  CI: TWDCursorInfo;
  Key: HCURSOR;
begin
  Result := False;
  ACursor := Default(TWDCursorImage);
  CI := Default(TWDCursorInfo);
  CI.cbSize := SizeOf(CI);
  if not WD_GetCursorInfo(CI) then Exit;
  if CI.flags and WD_CURSOR_SHOWING = 0 then Key := 0 else Key := CI.hCursor;
  if FHaveCursor and (Key = FLastCursor) then Exit;
  FLastCursor := Key;
  FHaveCursor := True;
  if Key = 0 then Exit(True);   // hidden: empty cursor
  Result := WDCursorToImage(Key, ACursor);
end;

procedure TWDWinConsoleSource.SendMouse(Flags: DWORD; Data: DWORD);
var
  I: TWDInput;
begin
  I := Default(TWDInput);
  I.itype := INPUT_MOUSE;
  I.mi.dwFlags := Flags;
  I.mi.mouseData := Data;
  WD_SendInput(1, @I, SizeOf(I));
end;

procedure TWDWinConsoleSource.InjectMotion(X, Y: Integer);
var
  I: TWDInput;
begin
  I := Default(TWDInput);
  I.itype := INPUT_MOUSE;
  // 0..65535 over the virtual screen
  I.mi.dx := MulDiv(X, 65535, Max(FW - 1, 1));
  I.mi.dy := MulDiv(Y, 65535, Max(FH - 1, 1));
  I.mi.dwFlags := MOUSEEVENTF_MOVE or MOUSEEVENTF_ABSOLUTE or MOUSEEVENTF_VIRTUALDESK;
  WD_SendInput(1, @I, SizeOf(I));
end;

procedure TWDWinConsoleSource.InjectButton(AButton: Integer; ADown: Boolean);
begin
  case AButton of
    4, 5, 6, 7:
      if ADown then
        case AButton of
          4: SendMouse(MOUSEEVENTF_WHEEL, DWORD(WD_WHEEL_DELTA));
          5: SendMouse(MOUSEEVENTF_WHEEL, DWORD(-WD_WHEEL_DELTA));
          6: SendMouse(MOUSEEVENTF_HWHEEL, DWORD(-WD_WHEEL_DELTA));
          7: SendMouse(MOUSEEVENTF_HWHEEL, DWORD(WD_WHEEL_DELTA));
        end;
    1, 2, 3, 8, 9:
      begin
        if ADown = (FButtons and (1 shl AButton) <> 0) then Exit;
        case AButton of
          1: if ADown then SendMouse(MOUSEEVENTF_LEFTDOWN, 0) else SendMouse(MOUSEEVENTF_LEFTUP, 0);
          2: if ADown then SendMouse(MOUSEEVENTF_MIDDLEDOWN, 0) else SendMouse(MOUSEEVENTF_MIDDLEUP, 0);
          3: if ADown then SendMouse(MOUSEEVENTF_RIGHTDOWN, 0) else SendMouse(MOUSEEVENTF_RIGHTUP, 0);
          8: if ADown then SendMouse(MOUSEEVENTF_XDOWN, WD_XBUTTON1) else SendMouse(MOUSEEVENTF_XUP, WD_XBUTTON1);
          9: if ADown then SendMouse(MOUSEEVENTF_XDOWN, WD_XBUTTON2) else SendMouse(MOUSEEVENTF_XUP, WD_XBUTTON2);
        end;
        if ADown then FButtons := FButtons or (1 shl AButton)
        else FButtons := FButtons and not (1 shl AButton);
      end;
  end;
end;

procedure TWDWinConsoleSource.SendKeyVK(VK: Word; Ext, Down: Boolean);
var
  I: TWDInput;
begin
  I := Default(TWDInput);
  I.itype := INPUT_KEYBOARD;
  I.ki.wVk := VK;
  I.ki.wScan := WD_MapVirtualKeyW(VK, WD_MAPVK_VK_TO_VSC);
  if Ext then I.ki.dwFlags := KEYEVENTF_EXTENDEDKEY;
  if not Down then I.ki.dwFlags := I.ki.dwFlags or KEYEVENTF_KEYUP;
  WD_SendInput(1, @I, SizeOf(I));
end;

procedure TWDWinConsoleSource.SendUnicode(Ch: LongWord; Down: Boolean);
var
  I: array[0..1] of TWDInput;
  N, k: Integer;
begin
  I[0] := Default(TWDInput);
  I[1] := Default(TWDInput);
  if Ch > $FFFF then begin
    Dec(Ch, $10000);
    I[0].ki.wScan := $D800 or (Ch shr 10);
    I[1].ki.wScan := $DC00 or (Ch and $3FF);
    N := 2;
  end else begin
    I[0].ki.wScan := Ch;
    N := 1;
  end;
  for k := 0 to N - 1 do begin
    I[k].itype := INPUT_KEYBOARD;
    I[k].ki.dwFlags := KEYEVENTF_UNICODE;
    if not Down then I[k].ki.dwFlags := I[k].ki.dwFlags or KEYEVENTF_KEYUP;
  end;
  WD_SendInput(N, @I[0], SizeOf(TWDInput));
end;

function TWDWinConsoleSource.ModifierDown(VK1, VK2: Word): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := 0 to High(FPressed) do
    if (FPressed[i].VK = VK1) or (FPressed[i].VK = VK2) then Exit(True);
end;

procedure TWDWinConsoleSource.InjectKey(AKeySym: LongWord; ADown: Boolean);
var
  VK: Word;
  Ext, Ctrl, Alt, Win: Boolean;
  Ch: LongWord;
  i, Idx: Integer;
  VS: SmallInt;
  P: TWDPressedKey;
  FgTid: DWORD;
begin
  Idx := -1;
  for i := 0 to High(FPressed) do
    if FPressed[i].KeySym = AKeySym then begin
      Idx := i;
      Break;
    end;

  if not ADown then begin
    if Idx < 0 then Exit;
    P := FPressed[Idx];
    Delete(FPressed, Idx, 1);
    if P.VK <> 0 then SendKeyVK(P.VK, P.Ext, False)
    else SendUnicode(P.Ch, False);
    Exit;
  end;

  if Idx >= 0 then begin
    // auto-repeat: same key again
    P := FPressed[Idx];
    if P.VK <> 0 then SendKeyVK(P.VK, P.Ext, True) else SendUnicode(P.Ch, True);
    Exit;
  end;

  P := Default(TWDPressedKey);
  P.KeySym := AKeySym;
  if WDKeySymToVK(AKeySym, VK, Ext) then begin
    P.VK := VK;
    P.Ext := Ext;
  end else begin
    Ch := WDKeySymToChar(AKeySym);
    if Ch = 0 then Exit;
    Ctrl := ModifierDown(VK_LCONTROL, VK_RCONTROL);
    Alt := ModifierDown(VK_LMENU, VK_RMENU);
    Win := ModifierDown(VK_LWIN, VK_RWIN);
    // shortcuts (Ctrl+C, Alt+F, Win+R) need the real virtual key; plain
    // text and AltGr (= Ctrl+Alt) characters go as Unicode
    if (Ctrl or Alt or Win) and not (Ctrl and Alt) and (Ch <= $FFFF) then begin
      FgTid := GetWindowThreadProcessId(GetForegroundWindow, nil);
      VS := WD_VkKeyScanExW(WideChar(Ch), WD_GetKeyboardLayout(FgTid));
      if (VS <> -1) and (Lo(VS) <> $FF) then P.VK := Lo(VS);
    end;
    if P.VK = 0 then P.Ch := Ch;
  end;
  SetLength(FPressed, Length(FPressed) + 1);
  FPressed[High(FPressed)] := P;
  if P.VK <> 0 then SendKeyVK(P.VK, P.Ext, True) else SendUnicode(P.Ch, True);
end;

procedure TWDWinConsoleSource.ReleaseAll;
var
  i: Integer;
begin
  for i := High(FPressed) downto 0 do
    if FPressed[i].VK <> 0 then SendKeyVK(FPressed[i].VK, FPressed[i].Ext, False)
    else SendUnicode(FPressed[i].Ch, False);
  FPressed := nil;
  for i := 1 to 9 do
    if FButtons and (1 shl i) <> 0 then InjectButton(i, False);
  FButtons := 0;
end;

{ ====================== TWDWinHiddenSource ====================== }

constructor TWDWinHiddenSource.Create(AHost: TWDWinHiddenHost; ALog: TWDLogProc);
begin
  inherited Create(ALog);
  FHost := AHost;
  FWins := TList.Create;
  FBackground := $FF3A4A5A;   // BGRA: dark slate
end;

destructor TWDWinHiddenSource.Destroy;
begin
  Close;
  FWins.Free;
  inherited Destroy;
end;

function TWDWinHiddenSource.Open(out AWidth, AHeight: Integer): Boolean;
var
  Msg: TMsg;
begin
  Result := False;
  AWidth := 0;
  AHeight := 0;
  FDesk := FHost.Desk;
  // must come before this thread owns any window or hook
  if not WD_SetThreadDesktop(FDesk) then begin
    Log('SetThreadDesktop falhou: ' + SysErrorMessage(GetLastError));
    Exit;
  end;
  WDSetThreadDpiAware;
  // a message queue is needed for AttachThreadInput
  PeekMessage(@Msg, 0, 0, 0, PM_NOREMOVE);
  FMyTid := GetCurrentThreadId;
  FHost.CurrentSize(FW, FH);
  if not DibCreate(FCanvas, FW, FH) then begin
    Log('CreateDIBSection falhou');
    Exit;
  end;
  FillChar(FKeyState, SizeOf(FKeyState), 0);
  FillChar(FApplied, SizeOf(FApplied), 0);
  // WEBDESKTOP_CAPTURE=printwindow: every window by PrintWindow(2) (compare)
  if not SameText(SysUtils.GetEnvironmentVariable('WEBDESKTOP_CAPTURE'), 'printwindow') then begin
    FShared := TWDSharedSurfaceReader.Create;
    if not TWDSharedSurfaceReader(FShared).Available then begin
      Log('Superficie compartilhada do DWM indisponivel (' +
        TWDSharedSurfaceReader(FShared).LastError + '): usando PrintWindow');
      FreeAndNil(FShared);
    end;
  end;
  if FShared <> nil then
    Log(Format('Captura do desktop oculto iniciada %dx%d (superficie do DWM + PrintWindow)', [FW, FH]))
  else
    Log(Format('Captura do desktop oculto iniciada %dx%d (PrintWindow)', [FW, FH]));
  AWidth := FW;
  AHeight := FH;
  Result := True;
end;

procedure TWDWinHiddenSource.Close;
var
  i: Integer;
begin
  if FCanvas.DC <> 0 then ReleaseAll;
  AttachTo(0);
  for i := 0 to High(FCache) do DibFree(FCache[i].Dib);
  FCache := nil;
  FreeAndNil(FShared);
  DibFree(FCanvas);
end;

function TWDWinHiddenSource.QuerySize(out AWidth, AHeight: Integer): Boolean;
begin
  FHost.CurrentSize(AWidth, AHeight);
  Result := (AWidth > 0) and (AHeight > 0);
end;

function TWDWinHiddenSource.SetCaptureSize(AWidth, AHeight: Integer): Boolean;
begin
  DibFree(FCanvas);
  FW := AWidth;
  FH := AHeight;
  Result := DibCreate(FCanvas, FW, FH);
end;

procedure TWDWinHiddenSource.RefreshWindows;
var
  All: TList;
  i: Integer;
  H: HWND;
  R: TRect;
begin
  All := TList.Create;
  try
    WDListWindows(FDesk, All);
    FWins.Clear;
    for i := 0 to All.Count - 1 do begin
      H := HWND(All[i]);
      if not IsWindowVisible(H) or IsIconic(H) then Continue;
      if not GetWindowRect(H, R) or (R.Right <= R.Left) or (R.Bottom <= R.Top) then
        Continue;
      // menu/tooltip drop shadows: layered windows that come out black
      if WindowClassIs(H, 'SysShadow') then Continue;
      FWins.Add(Pointer(H));
    end;
  finally
    All.Free;
  end;
end;

procedure TWDWinHiddenSource.FitWindow(H: HWND; IsNew: Boolean);
var
  R, N: TRect;
  L, T: Integer;
begin
  if not GetWindowRect(H, R) then Exit;
  if IsZoomed(H) then begin
    // maximised windows take the monitor's work area: fit them to the
    // canvas (keeping the off-screen resize border)
    L := Min(R.Left, 0);
    T := Min(R.Top, 0);
    N := Classes.Rect(L, T, FW - L, FH - T);
  end
  else if GetWindowLong(H, GWL_STYLE) and WS_CAPTION = WS_CAPTION then begin
    // keep the caption reachable when the canvas is smaller than the monitor
    N := R;
    if IsNew then begin
      // a window that just appeared (e.g. a dialog centred on the real
      // monitor): move it fully inside the canvas when it fits
      if (N.Right > FW) and (N.Right - N.Left <= FW) then OffsetRect(N, FW - N.Right, 0);
      if (N.Bottom > FH) and (N.Bottom - N.Top <= FH) then OffsetRect(N, 0, FH - N.Bottom);
      if N.Left < 0 then OffsetRect(N, -N.Left, 0);
    end;
    if N.Left > FW - 60 then OffsetRect(N, FW - 60 - N.Left, 0);
    if N.Right < 60 then OffsetRect(N, 60 - N.Right, 0);
    if N.Top > FH - 30 then OffsetRect(N, 0, FH - 30 - N.Top);
    if N.Top < 0 then OffsetRect(N, 0, -N.Top);
  end
  else
    Exit;
  if (N.Left <> R.Left) or (N.Top <> R.Top) or (N.Right <> R.Right) or
     (N.Bottom <> R.Bottom) then
    SetWindowPos(H, 0, N.Left, N.Top, N.Right - N.Left, N.Bottom - N.Top,
      SWP_NOZORDER or SWP_NOACTIVATE or SWP_NOOWNERZORDER or SWP_ASYNCWINDOWPOS_);
end;

function TWDWinHiddenSource.CacheHas(H: HWND): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := 0 to High(FCache) do
    if FCache[i].Wnd = H then Exit(True);
end;

function TWDWinHiddenSource.CacheIndex(H: HWND): Integer;
var
  i: Integer;
begin
  for i := 0 to High(FCache) do
    if FCache[i].Wnd = H then Exit(i);
  Result := Length(FCache);
  SetLength(FCache, Result + 1);
  FCache[Result] := Default(TWDWinCacheEntry);
  FCache[Result].Wnd := H;
end;

const
  WS_EX_NOREDIRECTIONBITMAP_ = $00200000;

function DCompChildProc(H: HWND; LP: LPARAM): BOOL; stdcall;
begin
  Result := True;
  if IsWindowVisible(H) and
     (GetWindowLong(H, GWL_EXSTYLE) and WS_EX_NOREDIRECTIONBITMAP_ <> 0) then begin
    PBoolean(LP)^ := True;
    Result := False;
  end;
end;

{ True if part of the window is drawn by DirectComposition (XAML islands of
  WinUI / Windows App SDK apps, e.g. the Windows 11 Notepad tab strip:
  visible children with WS_EX_NOREDIRECTIONBITMAP). That content is not in
  the window's redirection surface, so only PrintWindow(2) shows it. }
function HasDCompContent(H: HWND): Boolean;
begin
  Result := GetWindowLong(H, GWL_EXSTYLE) and WS_EX_NOREDIRECTIONBITMAP_ <> 0;
  if not Result then
    EnumChildWindows(H, @DCompChildProc, LPARAM(@Result));
end;

procedure TWDWinHiddenSource.PaintWindow(var E: TWDWinCacheEntry; H: HWND);
{ Per window, the cheapest way that gives the right image (measured in a
  VirtualBox VM):
    - window content from its DWM shared surface (DwmGetDxSharedSurface,
      ~0.7 ms), every frame;
    - the frame (title bar, borders, menu bar), which DWM draws itself and
      is not in that surface, from PrintWindow(PW_RENDERFULLCONTENT)
      (33-60 ms) only when it may have changed: new window, size,
      activation, menu mode, a tracked scroll bar of the window itself, or
      once a second; windows without a frame (menus, tooltips) never;
    - windows without a shared surface (DirectComposition / WinUI, e.g. the
      Windows 11 Notepad, whose tab strip is a XAML island: detected by
      visible children with WS_EX_NOREDIRECTIONBITMAP, checked at first and
      every second since islands appear after the window; or the surface
      call fails) and every window when the reader is unavailable:
      PrintWindow(PW_RENDERFULLCONTENT) every frame. }
var
  WI: TWDWindowInfo;
  GTI: TWDGUIThreadInfo;
  CR: TRect;
  Now_: QWord;
  Active, HasFrame, NeedFull, DidFull: Boolean;
  Res: TWDSharedResult;
begin
  if (E.Mode = 2) or (FShared = nil) then begin
    WD_PrintWindow(H, E.Dib.DC, WD_PW_RENDERFULLCONTENT);
    Exit;
  end;
  Now_ := GetTickCount64;
  if (E.Mode = 0) or (Now_ - E.LastDComp >= 1000) then begin
    E.LastDComp := Now_;
    if HasDCompContent(H) then begin
      E.Mode := 2;
      WD_PrintWindow(H, E.Dib.DC, WD_PW_RENDERFULLCONTENT);
      Exit;
    end;
  end;
  WI := Default(TWDWindowInfo);
  WI.cbSize := SizeOf(WI);
  if not WD_GetWindowInfo(H, WI) then begin
    WD_PrintWindow(H, E.Dib.DC, WD_PW_RENDERFULLCONTENT);
    Exit;
  end;
  // client rect in window (= bitmap = surface) coordinates
  CR := WI.rcClient;
  OffsetRect(CR, -WI.rcWindow.Left, -WI.rcWindow.Top);
  HasFrame := (CR.Left > 0) or (CR.Top > 0) or
    (CR.Right < WI.rcWindow.Right - WI.rcWindow.Left) or
    (CR.Bottom < WI.rcWindow.Bottom - WI.rcWindow.Top);
  Active := WI.dwWindowStatus and WD_WS_ACTIVECAPTION <> 0;
  NeedFull := HasFrame and ((E.LastFull = 0) or (Now_ - E.LastFull >= 1000) or
    (Active <> E.WasActive) or (FSB.Active and (FSB.Wnd = H)));
  if HasFrame and not NeedFull then begin
    GTI := Default(TWDGUIThreadInfo);
    GTI.cbSize := SizeOf(GTI);
    if WD_GetGUIThreadInfo(GetWindowThreadProcessId(H, nil), GTI) and
       (GTI.flags and WD_GUI_INMENUMODE <> 0) then
      NeedFull := True;   // the menu bar highlight is in the frame
  end;
  DidFull := False;
  if NeedFull then begin
    WD_PrintWindow(H, E.Dib.DC, WD_PW_RENDERFULLCONTENT);
    E.LastFull := Now_;
    E.WasActive := Active;
    DidFull := True;
  end;
  GdiFlush;   // GDI must be done with the bitmap before we write into it
  Res := TWDSharedSurfaceReader(FShared).CopyRect(H, CR, E.Dib.Bits, E.Dib.W, E.Dib.H);
  case Res of
    wsrOk:
      E.Mode := 1;
    wsrNoSurface:
      begin
        E.Mode := 2;
        if not DidFull then WD_PrintWindow(H, E.Dib.DC, WD_PW_RENDERFULLCONTENT);
      end;
    wsrRetry:
      if not DidFull then WD_PrintWindow(H, E.Dib.DC, WD_PW_RENDERFULLCONTENT);
  end;
end;

function TWDWinHiddenSource.Grab(Dst: PByte): Boolean;
var
  i, k, W, H: Integer;
  Wnd: HWND;
  R, V: TRect;
  Fresh: Boolean;
begin
  Result := False;
  if FCanvas.DC = 0 then Exit;
  FlushReleases(False);
  ScrollRepeat;
  RefreshWindows;
  for i := 0 to FWins.Count - 1 do
    FitWindow(HWND(FWins[i]), not CacheHas(HWND(FWins[i])));
  for i := 0 to High(FCache) do FCache[i].Seen := False;
  if FShared <> nil then TWDSharedSurfaceReader(FShared).BeginFrame;

  GdiFlush;
  FillDWord(FCanvas.Bits^, FW * FH, FBackground);
  // bottom to top
  for i := FWins.Count - 1 downto 0 do begin
    Wnd := HWND(FWins[i]);
    if not GetWindowRect(Wnd, R) then Continue;
    W := Min(R.Right - R.Left, MAX_WIN_DIM);
    H := Min(R.Bottom - R.Top, MAX_WIN_DIM);
    if (R.Left >= FW) or (R.Top >= FH) or (R.Right <= 0) or (R.Bottom <= 0) then begin
      // off canvas: keep its cache entry anyway
      k := CacheIndex(Wnd);
      FCache[k].Seen := True;
      Continue;
    end;
    k := CacheIndex(Wnd);
    FCache[k].Seen := True;
    Fresh := False;
    if (FCache[k].Dib.W <> W) or (FCache[k].Dib.H <> H) then begin
      DibFree(FCache[k].Dib);
      if not DibCreate(FCache[k].Dib, W, H) then Continue;
      Fresh := True;
    end;
    // a hung window would block PrintWindow: show its last image
    if Fresh or not WD_IsHungAppWindow(Wnd) then
      PaintWindow(FCache[k], Wnd);
    // only the visible frame: since Windows 10 the window rect includes an
    // invisible resize border that PrintWindow paints black
    V := R;
    if WDVisibleFrame(Wnd, V) then begin
      V.Left := Max(V.Left, R.Left);
      V.Top := Max(V.Top, R.Top);
      V.Right := Min(V.Right, R.Left + W);
      V.Bottom := Min(V.Bottom, R.Top + H);
    end else
      V := Classes.Rect(R.Left, R.Top, R.Left + W, R.Top + H);
    if (V.Right > V.Left) and (V.Bottom > V.Top) then
      BitBlt(FCanvas.DC, V.Left, V.Top, V.Right - V.Left, V.Bottom - V.Top,
        FCache[k].Dib.DC, V.Left - R.Left, V.Top - R.Top, SRCCOPY);
  end;
  if FShared <> nil then TWDSharedSurfaceReader(FShared).EndFrame;
  // windows that are gone
  for i := High(FCache) downto 0 do
    if not FCache[i].Seen then begin
      DibFree(FCache[i].Dib);
      Delete(FCache, i, 1);
    end;
  GdiFlush;
  Move(FCanvas.Bits^, Dst^, SizeUInt(FW) * FH * 4);
  SwapRB_SetA(Dst, SizeInt(FW) * FH * 4, $FF);
  Result := True;
end;

function TWDWinHiddenSource.QueryPointer(out X, Y: Integer): Boolean;
begin
  // nobody else moves the pointer of a hidden desktop
  X := FPtrX;
  Y := FPtrY;
  Result := True;
end;

function TWDWinHiddenSource.CursorChanged(out ACursor: TWDCursorImage): Boolean;
var
  Cur: HCURSOR;
  Hit: Integer;
  Id: PChar;
begin
  Result := False;
  ACursor := Default(TWDCursorImage);
  if FDragWnd <> 0 then Hit := FDragHit else Hit := FHoverHit;
  Id := IDC_ARROW;
  Cur := 0;
  case Hit of
    WD_HTLEFT, WD_HTRIGHT: Id := IDC_SIZEWE;
    WD_HTTOP, WD_HTBOTTOM: Id := IDC_SIZENS;
    WD_HTTOPLEFT, WD_HTBOTTOMRIGHT: Id := IDC_SIZENWSE;
    WD_HTTOPRIGHT, WD_HTBOTTOMLEFT: Id := IDC_SIZENESW;
    WD_HTCLIENT:
      if (FHoverWnd <> 0) and IsWindow(FHoverWnd) then
        Cur := HCURSOR(WD_GetClassLongPtrW(FHoverWnd, WD_GCLP_HCURSOR));
  end;
  if Cur = 0 then Cur := LoadCursor(0, Id);
  if FHaveCursor and (Cur = FLastCursor) then Exit;
  if not WDCursorToImage(Cur, ACursor) then Exit;
  FLastCursor := Cur;
  FHaveCursor := True;
  Result := True;
end;

function TWDWinHiddenSource.TopLevelAt(X, Y: Integer): HWND;
var
  i: Integer;
  H: HWND;
  R: TRect;
begin
  Result := 0;
  for i := 0 to FWins.Count - 1 do begin
    H := HWND(FWins[i]);
    if not IsWindow(H) or not IsWindowVisible(H) or IsIconic(H) then Continue;
    if GetWindowLong(H, GWL_EXSTYLE) and WS_EX_TRANSPARENT <> 0 then Continue;
    if GetWindowRect(H, R) and IsInRect(R, X, Y) then Exit(H);
  end;
end;

function TWDWinHiddenSource.ChildAt(AParent: HWND; X, Y: Integer): HWND;
var
  C: HWND;
  R: TRect;
  Cls: array[0..15] of Char;
begin
  // children in z-order (first = topmost); disabled ones pass the mouse to
  // the parent, like real input; group boxes are transparent
  Result := 0;
  C := GetWindow(AParent, GW_CHILD);
  while C <> 0 do begin
    if IsWindowVisible(C) and IsWindowEnabled(C) and GetWindowRect(C, R) and
       IsInRect(R, X, Y) then begin
      if (GetClassNameA(C, @Cls[0], Length(Cls)) > 0) and SameText(PChar(@Cls[0]), 'Button') and
         (GetWindowLong(C, GWL_STYLE) and BS_TYPEMASK = BS_GROUPBOX_) then
      else
        Exit(C);
    end;
    C := GetWindow(C, GW_HWNDNEXT);
  end;
end;

function TWDWinHiddenSource.WindowAt(X, Y: Integer; out ATop: HWND): HWND;
var
  C: HWND;
  Depth: Integer;
begin
  ATop := TopLevelAt(X, Y);
  Result := ATop;
  if Result = 0 then Exit;
  Depth := 0;
  repeat
    C := ChildAt(Result, X, Y);
    if C <> 0 then Result := C;
    Inc(Depth);
  until (C = 0) or (Depth > 32);
end;

function TWDWinHiddenSource.HitTest(var AWnd: HWND; X, Y: Integer): Integer;
var
  Res: DWORD_PTR;
  i: Integer;
  P: HWND;
begin
  Result := WD_HTCLIENT;
  for i := 1 to 8 do begin
    Res := 0;
    if WD_SendMessageTimeoutW(AWnd, WM_NCHITTEST, 0, MakeLParamXY(X, Y),
      WD_SMTO_ABORTIFHUNG, 100, @Res) = 0 then
      Exit(WD_HTCLIENT);
    Result := SmallInt(Word(Res));
    if Result <> WD_HTTRANSPARENT then Exit;
    // transparent: the parent gets it
    P := GetParent(AWnd);
    if (P = 0) or (GetWindowLong(AWnd, GWL_STYLE) and WS_CHILD = 0) then
      Exit(WD_HTCLIENT);
    AWnd := P;
  end;
end;

function TWDWinHiddenSource.CaptionButtonAt(ATop: HWND; X, Y, AHit: Integer): Integer;
const
  STATE_SYSTEM_INVISIBLE = $8000;
var
  TBI: TWDTitleBarInfo;
  Right, MidY, Lo_, Hi_, M, BtnW, Idx, N: Integer;
  Order: array[0..3] of Integer;

  function HitAt(AX: Integer): Integer;
  var
    Res: DWORD_PTR;
  begin
    Res := 0;
    if WD_SendMessageTimeoutW(ATop, WM_NCHITTEST, 0, MakeLParamXY(AX, MidY),
      WD_SMTO_ABORTIFHUNG, 100, @Res) = 0 then Exit(0);
    Result := SmallInt(Word(Res));
  end;

begin
  // The frame is DWM's (Windows 10/11 style). Windows 11 answers HTCAPTION
  // to WM_NCHITTEST over the maximize and minimize buttons (DWM draws
  // them); only HTCLOSE is reported. Measure the close button with the hit
  // test and derive the others from it.
  Result := AHit;
  if AHit <> WD_HTCAPTION then Exit;
  TBI := Default(TWDTitleBarInfo);
  TBI.cbSize := SizeOf(TBI);
  if not WD_GetTitleBarInfo(ATop, TBI) then Exit;
  if (Y < TBI.rcTitleBar.Top) or (Y >= TBI.rcTitleBar.Bottom) then Exit;
  Right := TBI.rcTitleBar.Right;
  MidY := (TBI.rcTitleBar.Top + TBI.rcTitleBar.Bottom) div 2;
  if (TBI.rgstate[5] and STATE_SYSTEM_INVISIBLE <> 0) or (HitAt(Right - 2) <> WD_HTCLOSE) then
    Exit;
  // leftmost x of the close button (binary search)
  Lo_ := Max(TBI.rcTitleBar.Left, Right - 200);
  Hi_ := Right - 2;
  while Lo_ < Hi_ do begin
    M := (Lo_ + Hi_) div 2;
    if HitAt(M) = WD_HTCLOSE then Hi_ := M else Lo_ := M + 1;
  end;
  BtnW := Right - Lo_;
  if (BtnW < 8) or (X >= Right) then Exit;
  // buttons from the right: close, maximize, minimize, help
  N := 0;
  Order[N] := WD_HTCLOSE; Inc(N);
  if TBI.rgstate[3] and STATE_SYSTEM_INVISIBLE = 0 then begin Order[N] := WD_HTMAXBUTTON; Inc(N); end;
  if TBI.rgstate[2] and STATE_SYSTEM_INVISIBLE = 0 then begin Order[N] := WD_HTMINBUTTON; Inc(N); end;
  if TBI.rgstate[4] and STATE_SYSTEM_INVISIBLE = 0 then begin Order[N] := WD_HTHELP; Inc(N); end;
  Idx := (Right - 1 - X) div BtnW;
  if Idx < N then Result := Order[Idx];
end;

{ Menus run a modal loop (in the app's thread) that reads the real mouse,
  so mouse clicks on menus are replayed as the equivalent keys, which that
  loop does read from the thread's queue. }

function TWDWinHiddenSource.OpenPopupMenu: HWND;
var
  i: Integer;
begin
  Result := 0;
  for i := 0 to FWins.Count - 1 do
    if WindowClassIs(HWND(FWins[i]), '#32768') then Exit(HWND(FWins[i]));
end;

procedure TWDWinHiddenSource.MenuBarClick(ATop: HWND; X, Y: Integer);
var
  M: HMENU;
  Idx, i: Integer;
begin
  M := WD_GetMenu(ATop);
  if M = 0 then Exit;
  Idx := WD_MenuItemFromPoint(ATop, M, Classes.Point(X, Y));
  if Idx < 0 then Exit;
  // like pressing Alt: menu bar with the first item selected; then move
  // to the clicked item and open it
  PostMessageW(ATop, WM_SYSCOMMAND, WD_SC_KEYMENU, 0);
  for i := 1 to Idx do begin
    PostKey(ATop, VK_RIGHT, True, True, False);
    PostKey(ATop, VK_RIGHT, True, False, False);
  end;
  PostKey(ATop, VK_DOWN, True, True, False);
  PostKey(ATop, VK_DOWN, True, False, False);
end;

procedure TWDWinHiddenSource.PopupMenuClick(APopup: HWND; X, Y: Integer);
var
  Res: DWORD_PTR;
  M: HMENU;
  Idx, Cur, N, i, Steps: Integer;
  St: UINT;
  VK: Word;
begin
  Res := 0;
  if WD_SendMessageTimeoutW(APopup, WD_MN_GETHMENU, 0, 0, WD_SMTO_ABORTIFHUNG,
    100, @Res) = 0 then Exit;
  M := HMENU(Res);
  if M = 0 then Exit;
  Idx := WD_MenuItemFromPoint(0, M, Classes.Point(X, Y));
  if Idx < 0 then Exit;
  St := WD_GetMenuState(M, Idx, WD_MF_BYPOSITION);
  if (St = UINT(-1)) or (St and WD_MF_SEPARATOR <> 0) or
     (St and (WD_MF_GRAYED or WD_MF_DISABLED) <> 0) then Exit;
  N := WD_GetMenuItemCount(M);
  Cur := -1;
  for i := 0 to N - 1 do
    if WD_GetMenuState(M, i, WD_MF_BYPOSITION) and WD_MF_HILITE <> 0 then begin
      Cur := i;
      Break;
    end;
  // arrow keys skip separators: count the items in between
  Steps := 0;
  if Cur < 0 then
    for i := 0 to Idx do begin
      if WD_GetMenuState(M, i, WD_MF_BYPOSITION) and WD_MF_SEPARATOR = 0 then Inc(Steps);
    end
  else if Idx > Cur then
    for i := Cur + 1 to Idx do begin
      if WD_GetMenuState(M, i, WD_MF_BYPOSITION) and WD_MF_SEPARATOR = 0 then Inc(Steps);
    end
  else
    for i := Idx to Cur - 1 do
      if WD_GetMenuState(M, i, WD_MF_BYPOSITION) and WD_MF_SEPARATOR = 0 then Dec(Steps);
  if Steps >= 0 then VK := VK_DOWN else VK := VK_UP;
  for i := 1 to Abs(Steps) do begin
    PostKey(APopup, VK, True, True, False);
    PostKey(APopup, VK, True, False, False);
  end;
  PostKey(APopup, VK_RETURN, False, True, False);
  PostKey(APopup, VK_RETURN, False, False, False);
end;

{ Scroll bars: DefWindowProc tracks a pressed scroll bar in a modal loop
  that reads the real mouse, so the tracking is done here: the part under
  the pointer comes from GetScrollBarInfo and the app gets the same
  WM_VSCROLL/WM_HSCROLL notifications (line/page with auto-repeat, thumb
  track/position, end scroll) that the real loop would send. }

function TWDWinHiddenSource.ScrollPartAt(X, Y: Integer): Integer;
var
  A, Len: Integer;
begin
  with FSB.Info do begin
    if FSB.Vert then begin
      A := Y - rcScrollBar.Top;
      Len := rcScrollBar.Bottom - rcScrollBar.Top;
    end else begin
      A := X - rcScrollBar.Left;
      Len := rcScrollBar.Right - rcScrollBar.Left;
    end;
    if A < dxyLineButton then Result := WD_SB_LINEUP
    else if A >= Len - dxyLineButton then Result := WD_SB_LINEDOWN
    else if A < xyThumbTop then Result := WD_SB_PAGEUP
    else if A < xyThumbBottom then Result := WD_SB_THUMBTRACK
    else Result := WD_SB_PAGEDOWN;
  end;
end;

procedure TWDWinHiddenSource.ScrollSend(ACode, APos: Integer);
var
  Msg: UINT;
begin
  if FSB.Vert then Msg := WM_VSCROLL else Msg := WM_HSCROLL;
  PostMessageW(FSB.Notify, Msg, WPARAM(Word(ACode)) or (WPARAM(Word(APos)) shl 16),
    LPARAM(FSB.Ctl));
end;

function TWDWinHiddenSource.ScrollBarDown(ATarget: HWND; AHit, X, Y: Integer): Boolean;
begin
  Result := False;
  FSB.Active := False;
  FSB.Wnd := ATarget;
  FSB.Ctl := 0;
  FSB.Notify := ATarget;
  case AHit of
    WD_HTVSCROLL:
      begin FSB.Obj := WD_OBJID_VSCROLL; FSB.Bar := WD_SB_VERT; FSB.Vert := True; end;
    WD_HTHSCROLL:
      begin FSB.Obj := WD_OBJID_HSCROLL; FSB.Bar := WD_SB_HORZ; FSB.Vert := False; end;
    WD_HTCLIENT:
      begin
        if not WindowClassIs(ATarget, 'ScrollBar') then Exit;
        FSB.Obj := WD_OBJID_CLIENT;
        FSB.Bar := WD_SB_CTL;
        FSB.Vert := GetWindowLong(ATarget, GWL_STYLE) and WD_SBS_VERT <> 0;
        FSB.Ctl := ATarget;
        FSB.Notify := GetParent(ATarget);
        if FSB.Notify = 0 then Exit;
      end;
  else
    Exit;
  end;
  // from here on the press belongs to the scroll bar, even a disabled one
  Result := True;
  FSB.Info := Default(TWDScrollBarInfo);
  FSB.Info.cbSize := SizeOf(FSB.Info);
  if not WD_GetScrollBarInfo(ATarget, FSB.Obj, FSB.Info) then Exit;
  if FSB.Info.rgstate[0] and (WD_STATE_SYSTEM_UNAVAILABLE or WD_STATE_SYSTEM_INVISIBLE) <> 0 then
    Exit;
  FSB.SI := Default(TWDScrollInfo);
  FSB.SI.cbSize := SizeOf(FSB.SI);
  FSB.SI.fMask := WD_SIF_ALL;
  if not WD_GetScrollInfo(ATarget, FSB.Bar, FSB.SI) then Exit;
  FSB.Part := ScrollPartAt(X, Y);
  if FSB.Vert then FSB.StartA := Y else FSB.StartA := X;
  FSB.LastPos := FSB.SI.nPos;
  FSB.Active := True;
  if FSB.Part <> WD_SB_THUMBTRACK then begin
    ScrollSend(FSB.Part, 0);
    FSB.NextRepeat := GetTickCount64 + 400;   // first auto-repeat delay
  end;
end;

procedure TWDWinHiddenSource.ScrollDrag;
var
  A, Len, Btn, ThumbLen, Track, NewTop, Range, Pos: Integer;
begin
  if (FSB.Part <> WD_SB_THUMBTRACK) or not IsWindow(FSB.Wnd) then Exit;
  with FSB.Info do begin
    if FSB.Vert then begin
      A := FPtrY;
      Len := rcScrollBar.Bottom - rcScrollBar.Top;
    end else begin
      A := FPtrX;
      Len := rcScrollBar.Right - rcScrollBar.Left;
    end;
    Btn := dxyLineButton;
    ThumbLen := xyThumbBottom - xyThumbTop;
    Track := Len - 2 * Btn - ThumbLen;
    if Track <= 0 then Exit;
    NewTop := EnsureRangeInt(xyThumbTop + (A - FSB.StartA), Btn, Btn + Track);
  end;
  // same mapping as Windows: the thumb covers nMax - nMin - (nPage - 1)
  Range := FSB.SI.nMax - FSB.SI.nMin - Max(Integer(FSB.SI.nPage) - 1, 0);
  if Range < 0 then Range := 0;
  Pos := FSB.SI.nMin + MulDiv(NewTop - Btn, Range, Track);
  if Pos = FSB.LastPos then Exit;
  FSB.LastPos := Pos;
  ScrollSend(WD_SB_THUMBTRACK, Pos);
end;

procedure TWDWinHiddenSource.ScrollRepeat;
begin
  if not FSB.Active or (FSB.Part = WD_SB_THUMBTRACK) then Exit;
  if GetTickCount64 < FSB.NextRepeat then Exit;
  if not IsWindow(FSB.Wnd) then begin
    FSB.Active := False;
    Exit;
  end;
  // the thumb moved: a page repeat stops when it reaches the pointer
  FSB.Info.cbSize := SizeOf(FSB.Info);
  if not WD_GetScrollBarInfo(FSB.Wnd, FSB.Obj, FSB.Info) then Exit;
  if ScrollPartAt(FPtrX, FPtrY) = FSB.Part then
    ScrollSend(FSB.Part, 0);
  FSB.NextRepeat := GetTickCount64 + 50;
end;

procedure TWDWinHiddenSource.ScrollUp;
begin
  if not FSB.Active then Exit;
  FSB.Active := False;
  if not IsWindow(FSB.Wnd) then Exit;
  if FSB.Part = WD_SB_THUMBTRACK then begin
    if FSB.LastPos = FSB.SI.nPos then Exit;   // a click on the thumb: nothing
    ScrollSend(WD_SB_THUMBPOSITION, FSB.LastPos);
  end;
  ScrollSend(WD_SB_ENDSCROLL, 0);
end;

function TWDWinHiddenSource.MouseKeys: WPARAM;
begin
  Result := 0;
  if FButtons and (1 shl 1) <> 0 then Result := Result or MK_LBUTTON;
  if FButtons and (1 shl 2) <> 0 then Result := Result or MK_MBUTTON;
  if FButtons and (1 shl 3) <> 0 then Result := Result or MK_RBUTTON;
  if FButtons and (1 shl 8) <> 0 then Result := Result or WD_MK_XBUTTON1;
  if FButtons and (1 shl 9) <> 0 then Result := Result or WD_MK_XBUTTON2;
  if FKeyState[VK_SHIFT] and $80 <> 0 then Result := Result or MK_SHIFT;
  if FKeyState[VK_CONTROL] and $80 <> 0 then Result := Result or MK_CONTROL;
end;

procedure TWDWinHiddenSource.PostClientMouse(AWnd: HWND; Msg: UINT;
  HiWord_: Word; X, Y: Integer);
var
  P: TPoint;
begin
  P := Classes.Point(X, Y);
  ScreenToClient(AWnd, P);
  PostMessageW(AWnd, Msg, MouseKeys or (WPARAM(HiWord_) shl 16), MakeLParamXY(P.X, P.Y));
end;

procedure TWDWinHiddenSource.PostNCMouse(AWnd: HWND; Msg: UINT; AHit, X, Y: Integer);
begin
  PostMessageW(AWnd, Msg, WPARAM(AHit), MakeLParamXY(X, Y));
end;

procedure TWDWinHiddenSource.AttachTo(ATid: DWORD);
begin
  if ATid = FAttachedTid then Exit;
  if FAttachedTid <> 0 then
    WD_AttachThreadInput(FMyTid, FAttachedTid, False);
  FAttachedTid := 0;
  if (ATid = 0) or (ATid = FMyTid) then Exit;
  if WD_AttachThreadInput(FMyTid, ATid, True) then begin
    FAttachedTid := ATid;
    // shared key state: what the app's GetKeyState/TranslateMessage see
    if not WD_SetKeyboardState(@FApplied[0]) then
      Log('SetKeyboardState falhou: ' + SysErrorMessage(GetLastError));
  end
  else if ATid <> FAttachFailTid then begin
    FAttachFailTid := ATid;
    Log(Format('AttachThreadInput(%d) falhou: %s',
      [ATid, SysErrorMessage(GetLastError)]));
  end;
end;

procedure TWDWinHiddenSource.Activate(ATop: HWND);
var
  Tid: DWORD;
begin
  if (ATop = 0) or not IsWindow(ATop) then Exit;
  Tid := GetWindowThreadProcessId(ATop, nil);
  if WD_IsHungAppWindow(ATop) then Exit;
  AttachTo(Tid);
  if FAttachedTid = Tid then begin
    BringWindowToTop(ATop);
    SetActiveWindow(ATop);
  end else
    SetWindowPos(ATop, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE or SWP_NOSIZE or
      SWP_NOACTIVATE or SWP_ASYNCWINDOWPOS_);
  FActive := ATop;
end;

function TWDWinHiddenSource.KeyTarget(out ATid: DWORD): HWND;
var
  GTI: TWDGUIThreadInfo;
begin
  Result := 0;
  ATid := 0;
  if (FActive = 0) or not IsWindow(FActive) or not IsWindowVisible(FActive) then begin
    FActive := 0;
    RefreshWindows;
    if FWins.Count > 0 then Activate(HWND(FWins[0]));
    if FActive = 0 then Exit;
  end;
  ATid := GetWindowThreadProcessId(FActive, nil);
  GTI := Default(TWDGUIThreadInfo);
  GTI.cbSize := SizeOf(GTI);
  if WD_GetGUIThreadInfo(ATid, GTI) then begin
    // a modal dialog of the same thread becomes the active window
    if (GTI.hwndActive <> 0) and IsWindowVisible(GTI.hwndActive) then
      FActive := GTI.hwndActive;
    if GTI.hwndFocus <> 0 then Exit(GTI.hwndFocus);
  end;
  Result := FActive;
end;

procedure TWDWinHiddenSource.UpdateKeyState(VK: Word; Down: Boolean);

  procedure SetVK(V: Word; D: Boolean);
  begin
    if D then FKeyState[V] := FKeyState[V] or $80
    else FKeyState[V] := FKeyState[V] and not $80;
  end;

begin
  SetVK(VK, Down);
  case VK of
    VK_LSHIFT, VK_RSHIFT:
      SetVK(VK_SHIFT, (FKeyState[VK_LSHIFT] or FKeyState[VK_RSHIFT]) and $80 <> 0);
    VK_LCONTROL, VK_RCONTROL:
      SetVK(VK_CONTROL, (FKeyState[VK_LCONTROL] or FKeyState[VK_RCONTROL]) and $80 <> 0);
    VK_LMENU, VK_RMENU:
      SetVK(VK_MENU, (FKeyState[VK_LMENU] or FKeyState[VK_RMENU]) and $80 <> 0);
  end;
  // Caps Lock is never toggled here: the browser already sends the final
  // characters, and a toggled state would make TranslateMessage invert them.
  //
  // The app reads the key state (GetKeyState) when it PROCESSES a posted
  // message, later than we post it. A modifier released right after a
  // shortcut (Ctrl down, B down, B up, Ctrl up arrive together) would be
  // released before the app sees the B. So modifier releases reach the app
  // ~100 ms later, and a new non-modifier key waits for pending releases
  // (otherwise Ctrl+B followed quickly by C would become Ctrl+C).
  case VK of
    VK_LSHIFT, VK_RSHIFT, VK_LCONTROL, VK_RCONTROL, VK_LMENU, VK_RMENU,
    VK_LWIN, VK_RWIN:
      if Down then begin
        FlushReleases(False);
        Move(FKeyState, FApplied, SizeOf(FKeyState));
        ApplyKeyState;
      end else
        FReleaseAt := GetTickCount64 + 100;
  else
    if Down then FlushReleases(True);
    FApplied[VK] := FKeyState[VK];
    ApplyKeyState;
  end;
end;

procedure TWDWinHiddenSource.ApplyKeyState;
begin
  if FAttachedTid <> 0 then WD_SetKeyboardState(@FApplied[0]);
end;

procedure TWDWinHiddenSource.FlushReleases(AWait: Boolean);
var
  Now_: QWord;
begin
  if FReleaseAt = 0 then Exit;
  Now_ := GetTickCount64;
  if Now_ < FReleaseAt then begin
    if not AWait then Exit;
    Sleep(FReleaseAt - Now_);
  end;
  FReleaseAt := 0;
  Move(FKeyState, FApplied, SizeOf(FKeyState));
  ApplyKeyState;
end;

procedure TWDWinHiddenSource.PostKey(ATarget: HWND; VK: Word; Ext, Down,
  Repeat_, NoTranslate: Boolean);
var
  Msg: UINT;
  WVK: Word;
  LP: LPARAM;
  Scan: UINT;
  Alt, Ctrl: Boolean;
begin
  // messages carry the generic modifier codes; left/right is in the scan
  // code and the extended bit
  case VK of
    VK_LSHIFT, VK_RSHIFT: WVK := VK_SHIFT;
    VK_LCONTROL, VK_RCONTROL: WVK := VK_CONTROL;
    VK_LMENU, VK_RMENU: WVK := VK_MENU;
  else
    WVK := VK;
  end;
  Scan := WD_MapVirtualKeyW(VK, WD_MAPVK_VK_TO_VSC);
  Alt := FKeyState[VK_MENU] and $80 <> 0;
  Ctrl := FKeyState[VK_CONTROL] and $80 <> 0;
  // Alt alone (not AltGr = Ctrl+Alt) makes system keys; also Alt's own up
  if (Alt and not Ctrl) or (WVK = VK_F10) or
     ((WVK = VK_MENU) and not Down and not Ctrl) then begin
    if Down then Msg := WM_SYSKEYDOWN else Msg := WM_SYSKEYUP;
  end else begin
    if Down then Msg := WM_KEYDOWN else Msg := WM_KEYUP;
  end;
  LP := 1 or LPARAM((Scan and $FF) shl 16);
  if Ext then LP := LP or (1 shl 24);
  if (Msg = WM_SYSKEYDOWN) or (Msg = WM_SYSKEYUP) then
    if Alt or (WVK = VK_MENU) then LP := LP or (1 shl 29);
  if not Down or Repeat_ then LP := LP or (1 shl 30);
  if not Down then LP := LP or LPARAM(DWORD(1) shl 31);
  // NoTranslate: the character goes as an explicit WM_CHAR right after it;
  // TranslateMessage gives no character for a key-down flagged as released
  // (bit 31), so it isn't duplicated and stays in order with the others
  if NoTranslate then LP := LP or LPARAM(DWORD(1) shl 31);
  PostMessageW(ATarget, Msg, WVK, LP);
end;

procedure TWDWinHiddenSource.PostChar(ATarget: HWND; Ch: LongWord);
begin
  if Ch > $FFFF then begin
    Dec(Ch, $10000);
    PostMessageW(ATarget, WM_CHAR, $D800 or (Ch shr 10), 1);
    PostMessageW(ATarget, WM_CHAR, $DC00 or (Ch and $3FF), 1);
  end else
    PostMessageW(ATarget, WM_CHAR, Ch, 1);
end;

procedure TWDWinHiddenSource.InjectKey(AKeySym: LongWord; ADown: Boolean);
var
  Target: HWND;
  Tid: DWORD;
  VK: Word;
  Ext, Ctrl, Alt, AltGr, Shift, UseVK: Boolean;
  Ch: LongWord;
  VS: SmallInt;
  Mods: Byte;
  i, Idx: Integer;
  P: TWDPressedKey;
begin
  Target := KeyTarget(Tid);
  if Target = 0 then Exit;
  AttachTo(Tid);

  Idx := -1;
  for i := 0 to High(FPressed) do
    if FPressed[i].KeySym = AKeySym then begin
      Idx := i;
      Break;
    end;

  if not ADown then begin
    if Idx < 0 then Exit;
    P := FPressed[Idx];
    Delete(FPressed, Idx, 1);
    if P.VK <> 0 then begin
      UpdateKeyState(P.VK, False);
      PostKey(Target, P.VK, P.Ext, False, False);
    end;
    Exit;
  end;

  if Idx >= 0 then begin
    // auto-repeat
    P := FPressed[Idx];
    if P.VK <> 0 then PostKey(Target, P.VK, P.Ext, True, True, P.Ch <> 0);
    if P.Ch <> 0 then PostChar(Target, P.Ch);
    Exit;
  end;

  P := Default(TWDPressedKey);
  P.KeySym := AKeySym;
  if WDKeySymToVK(AKeySym, VK, Ext) then begin
    P.VK := VK;
    P.Ext := Ext;
  end else begin
    Ch := WDKeySymToChar(AKeySym);
    if Ch = 0 then Exit;
    Ctrl := FKeyState[VK_CONTROL] and $80 <> 0;
    Alt := FKeyState[VK_MENU] and $80 <> 0;
    AltGr := Ctrl and Alt;
    Shift := FKeyState[VK_SHIFT] and $80 <> 0;
    UseVK := False;
    if Ch <= $FFFF then begin
      VS := WD_VkKeyScanExW(WideChar(Ch), WD_GetKeyboardLayout(Tid));
      if (VS <> -1) and (Lo(VS) <> $FF) then begin
        Mods := Hi(Word(VS));
        if (Ctrl or Alt) and not AltGr then
          UseVK := True     // shortcut: the key, whatever character it makes
        else
          // the app's layout makes exactly this character with the keys held
          UseVK := (((Mods and 1) <> 0) = Shift) and
                   (((Mods and 6) = 6) = AltGr) and ((Mods and 6) in [0, 6]);
        if UseVK then P.VK := Lo(VS);
      end;
    end;
    // text (not a shortcut): always an explicit WM_CHAR, plus the key
    // down/up when the app's layout has this character with the same
    // modifiers (OnKeyDown handlers, VK_SPACE on buttons)
    if not ((Ctrl or Alt) and not AltGr and UseVK) then P.Ch := Ch;
  end;
  SetLength(FPressed, Length(FPressed) + 1);
  FPressed[High(FPressed)] := P;
  if P.VK <> 0 then begin
    UpdateKeyState(P.VK, True);
    PostKey(Target, P.VK, P.Ext, True, False, P.Ch <> 0);
  end;
  if P.Ch <> 0 then PostChar(Target, P.Ch);
end;

function TWDWinHiddenSource.ButtonMsg(AButton: Integer; Down, Dbl: Boolean;
  out HiW: Word): UINT;
begin
  HiW := 0;
  case AButton of
    1: if Dbl then Result := WM_LBUTTONDBLCLK else if Down then Result := WM_LBUTTONDOWN else Result := WM_LBUTTONUP;
    2: if Dbl then Result := WM_MBUTTONDBLCLK else if Down then Result := WM_MBUTTONDOWN else Result := WM_MBUTTONUP;
    3: if Dbl then Result := WM_RBUTTONDBLCLK else if Down then Result := WM_RBUTTONDOWN else Result := WM_RBUTTONUP;
  else
    begin
      if AButton = 8 then HiW := WD_XBUTTON1 else HiW := WD_XBUTTON2;
      if Dbl then Result := WD_WM_XBUTTONDBLCLK
      else if Down then Result := WD_WM_XBUTTONDOWN else Result := WD_WM_XBUTTONUP;
    end;
  end;
end;

procedure TWDWinHiddenSource.DoDrag;
var
  R: TRect;
  DX, DY: Integer;
begin
  if not IsWindow(FDragWnd) then begin
    FDragWnd := 0;
    Exit;
  end;
  DX := FPtrX - FDragX;
  DY := FPtrY - FDragY;
  R := FDragRect;
  case FDragHit of
    WD_HTCAPTION: OffsetRect(R, DX, DY);
    WD_HTLEFT: Inc(R.Left, DX);
    WD_HTRIGHT: Inc(R.Right, DX);
    WD_HTTOP: Inc(R.Top, DY);
    WD_HTBOTTOM: Inc(R.Bottom, DY);
    WD_HTTOPLEFT: begin Inc(R.Left, DX); Inc(R.Top, DY); end;
    WD_HTTOPRIGHT: begin Inc(R.Right, DX); Inc(R.Top, DY); end;
    WD_HTBOTTOMLEFT: begin Inc(R.Left, DX); Inc(R.Bottom, DY); end;
    WD_HTBOTTOMRIGHT: begin Inc(R.Right, DX); Inc(R.Bottom, DY); end;
  end;
  if FDragHit <> WD_HTCAPTION then begin
    if R.Right - R.Left < MIN_DRAG_W then
      if FDragHit in [WD_HTLEFT, WD_HTTOPLEFT, WD_HTBOTTOMLEFT] then R.Left := R.Right - MIN_DRAG_W
      else R.Right := R.Left + MIN_DRAG_W;
    if R.Bottom - R.Top < MIN_DRAG_H then
      if FDragHit in [WD_HTTOP, WD_HTTOPLEFT, WD_HTTOPRIGHT] then R.Top := R.Bottom - MIN_DRAG_H
      else R.Bottom := R.Top + MIN_DRAG_H;
  end;
  SetWindowPos(FDragWnd, 0, R.Left, R.Top, R.Right - R.Left, R.Bottom - R.Top,
    SWP_NOZORDER or SWP_NOACTIVATE or SWP_NOOWNERZORDER or SWP_ASYNCWINDOWPOS_);
end;

procedure TWDWinHiddenSource.InjectMotion(X, Y: Integer);
var
  Target, Top: HWND;
  GTI: TWDGUIThreadInfo;
  Hit: Integer;
begin
  FPtrX := X;
  FPtrY := Y;
  if FDragWnd <> 0 then begin
    DoDrag;
    Exit;
  end;
  if FSB.Active then begin
    ScrollDrag;
    Exit;
  end;
  if FButtons <> 0 then begin
    if FNCDown then Exit;
    Target := FMouseTarget;
    if (Target <> 0) and IsWindow(Target) then begin
      // the app may have captured another window (SetCapture)
      GTI := Default(TWDGUIThreadInfo);
      GTI.cbSize := SizeOf(GTI);
      if WD_GetGUIThreadInfo(GetWindowThreadProcessId(Target, nil), GTI) and
         (GTI.hwndCapture <> 0) then
        Target := GTI.hwndCapture;
      PostClientMouse(Target, WM_MOUSEMOVE, 0, X, Y);
    end;
    Exit;
  end;
  Target := WindowAt(X, Y, Top);
  if Target = 0 then begin
    FHoverWnd := 0;
    FHoverHit := 0;
    Exit;
  end;
  Hit := HitTest(Target, X, Y);
  FHoverWnd := Target;
  FHoverHit := Hit;
  if Hit = WD_HTCLIENT then
    PostClientMouse(Target, WM_MOUSEMOVE, 0, X, Y)
  else
    PostNCMouse(Target, WM_NCMOUSEMOVE, Hit, X, Y);
end;

procedure TWDWinHiddenSource.InjectButton(AButton: Integer; ADown: Boolean);
var
  Target, Top, Popup: HWND;
  Hit, Delta: Integer;
  Bit: Word;
  Msg: UINT;
  HiW: Word;
  Dbl: Boolean;
  Now_: QWord;
  NCMsgDown, NCMsgUp: UINT;
begin
  // wheel: to the window under the pointer (DefWindowProc passes it up)
  if AButton in [4, 5, 6, 7] then begin
    if not ADown then Exit;
    RefreshWindows;
    Target := WindowAt(FPtrX, FPtrY, Top);
    if Target = 0 then Exit;
    case AButton of
      4: begin Msg := WM_MOUSEWHEEL; Delta := WD_WHEEL_DELTA; end;
      5: begin Msg := WM_MOUSEWHEEL; Delta := -WD_WHEEL_DELTA; end;
      6: begin Msg := WD_WM_MOUSEHWHEEL; Delta := -WD_WHEEL_DELTA; end;
    else
      begin Msg := WD_WM_MOUSEHWHEEL; Delta := WD_WHEEL_DELTA; end;
    end;
    PostMessageW(Target, Msg, MouseKeys or (WPARAM(Word(SmallInt(Delta))) shl 16),
      MakeLParamXY(FPtrX, FPtrY));
    Exit;
  end;
  if not (AButton in [1, 2, 3, 8, 9]) then Exit;
  Bit := 1 shl AButton;

  if ADown then begin
    if FButtons and Bit <> 0 then Exit;
    if FButtons = 0 then begin
      // first button: pick the target, activate, check the non-client area
      RefreshWindows;
      Target := WindowAt(FPtrX, FPtrY, Top);
      Popup := OpenPopupMenu;
      if Popup <> 0 then begin
        // a menu is open: click on it = choose the item, elsewhere = close it
        FButtons := FButtons or Bit;
        FNCDown := True;
        FNCTarget := 0;
        if (Top = Popup) or WindowClassIs(Top, '#32768') then begin
          if AButton = 1 then PopupMenuClick(Top, FPtrX, FPtrY);
        end else begin
          PostKey(Popup, VK_ESCAPE, False, True, False);
          PostKey(Popup, VK_ESCAPE, False, False, False);
          PostKey(Popup, VK_ESCAPE, False, True, False);
          PostKey(Popup, VK_ESCAPE, False, False, False);
        end;
        Exit;
      end;
      if Target = 0 then Exit;   // background
      if not IsWindowEnabled(Top) then begin
        // a modal dialog is open: bring it up instead
        Popup := WD_GetLastActivePopup(Top);
        if (Popup <> 0) and (Popup <> Top) then Activate(Popup);
        Exit;
      end;
      Activate(Top);
      Hit := HitTest(Target, FPtrX, FPtrY);
      if Target = Top then
        Hit := CaptionButtonAt(Top, FPtrX, FPtrY, Hit);
      if (AButton = 1) and ScrollBarDown(Target, Hit, FPtrX, FPtrY) then begin
        FButtons := FButtons or Bit;
        FNCDown := True;
        FNCTarget := 0;
        Exit;
      end;
      if (Hit = WD_HTMENU) and (AButton = 1) and (Target = Top) then begin
        FButtons := FButtons or Bit;
        FNCDown := True;
        FNCTarget := 0;
        MenuBarClick(Top, FPtrX, FPtrY);
        Exit;
      end;
      FNCDown := Hit <> WD_HTCLIENT;
      FButtons := FButtons or Bit;
      if FNCDown then begin
        FNCTarget := Target;
        FNCHit := Hit;
        if (AButton = 1) and (Target = Top) then
          case Hit of
            WD_HTCAPTION:
              begin
                Now_ := GetTickCount64;
                if (FLastClickWnd = Top) and (FLastClickBtn = -1) and
                   (Now_ - FLastClickTime <= GetDoubleClickTime) then begin
                  FLastClickWnd := 0;
                  if IsZoomed(Top) then
                    PostMessageW(Top, WM_SYSCOMMAND, SC_RESTORE, 0)
                  else
                    PostMessageW(Top, WM_SYSCOMMAND, SC_MAXIMIZE, 0);
                  Exit;
                end;
                FLastClickWnd := Top;
                FLastClickBtn := -1;
                FLastClickTime := Now_;
                if not IsZoomed(Top) then begin
                  FDragWnd := Top;
                  FDragHit := Hit;
                end;
              end;
            WD_HTLEFT..WD_HTBOTTOMRIGHT:
              if not IsZoomed(Top) then begin
                FDragWnd := Top;
                FDragHit := Hit;
              end;
            WD_HTCLOSE, WD_HTMAXBUTTON, WD_HTMINBUTTON, WD_HTHELP:
              begin
                FPendingNC := Top;
                FPendingHit := Hit;
              end;
          else
            PostNCMouse(Target, WM_NCLBUTTONDOWN, Hit, FPtrX, FPtrY);
          end
        else begin
          case AButton of
            1: NCMsgDown := WM_NCLBUTTONDOWN;
            2: NCMsgDown := WM_NCMBUTTONDOWN;
            3: NCMsgDown := WM_NCRBUTTONDOWN;
          else
            NCMsgDown := 0;
          end;
          if NCMsgDown <> 0 then PostNCMouse(Target, NCMsgDown, Hit, FPtrX, FPtrY);
        end;
        if FDragWnd <> 0 then begin
          FDragX := FPtrX;
          FDragY := FPtrY;
          GetWindowRect(FDragWnd, FDragRect);
        end;
        Exit;
      end;
      FMouseTarget := Target;
    end else begin
      FButtons := FButtons or Bit;
      if FNCDown then Exit;
      Target := FMouseTarget;
      if (Target = 0) or not IsWindow(Target) then Exit;
    end;

    // double click: same button, window and place, within the system time
    Now_ := GetTickCount64;
    Dbl := (GetClassLong(Target, GCL_STYLE) and CS_DBLCLKS <> 0) and
      (FLastClickWnd = Target) and (FLastClickBtn = AButton) and
      (Now_ - FLastClickTime <= GetDoubleClickTime) and
      (Abs(FPtrX - FLastClickX) <= GetSystemMetrics(SM_CXDOUBLECLK) div 2) and
      (Abs(FPtrY - FLastClickY) <= GetSystemMetrics(SM_CYDOUBLECLK) div 2);
    if Dbl then
      FLastClickWnd := 0
    else begin
      FLastClickWnd := Target;
      FLastClickBtn := AButton;
      FLastClickTime := Now_;
      FLastClickX := FPtrX;
      FLastClickY := FPtrY;
    end;
    FButtons := FButtons or Bit;  // MK_ flags include the new button
    Msg := ButtonMsg(AButton, True, Dbl, HiW);
    PostClientMouse(Target, Msg, HiW, FPtrX, FPtrY);
    Exit;
  end;

  // release
  if FButtons and Bit = 0 then Exit;
  FButtons := FButtons and not Bit;
  if FSB.Active then begin
    if AButton = 1 then ScrollUp;
    if FButtons = 0 then FNCDown := False;
    Exit;
  end;
  if FDragWnd <> 0 then begin
    if AButton = 1 then FDragWnd := 0;
    if FButtons = 0 then FNCDown := False;
    Exit;
  end;
  if FPendingNC <> 0 then begin
    if (AButton = 1) and IsWindow(FPendingNC) then begin
      Target := FPendingNC;
      Hit := HitTest(Target, FPtrX, FPtrY);
      Hit := CaptionButtonAt(Target, FPtrX, FPtrY, Hit);
      if Hit = FPendingHit then
        case Hit of
          WD_HTCLOSE: PostMessageW(FPendingNC, WM_SYSCOMMAND, SC_CLOSE, 0);
          WD_HTMAXBUTTON:
            if IsZoomed(FPendingNC) then
              PostMessageW(FPendingNC, WM_SYSCOMMAND, SC_RESTORE, 0)
            else
              PostMessageW(FPendingNC, WM_SYSCOMMAND, SC_MAXIMIZE, 0);
          // HTMINBUTTON: ignored, no taskbar to restore it from
        end;
    end;
    FPendingNC := 0;
    if FButtons = 0 then FNCDown := False;
    Exit;
  end;
  if FNCDown then begin
    case AButton of
      1: NCMsgUp := WM_NCLBUTTONUP;
      2: NCMsgUp := WM_NCMBUTTONUP;
      3: NCMsgUp := WM_NCRBUTTONUP;
    else
      NCMsgUp := 0;
    end;
    if (NCMsgUp <> 0) and IsWindow(FNCTarget) then
      PostNCMouse(FNCTarget, NCMsgUp, FNCHit, FPtrX, FPtrY);
    if FButtons = 0 then FNCDown := False;
    Exit;
  end;
  Target := FMouseTarget;
  if (Target <> 0) and IsWindow(Target) then begin
    Msg := ButtonMsg(AButton, False, False, HiW);
    PostClientMouse(Target, Msg, HiW, FPtrX, FPtrY);
  end;
  if FButtons = 0 then FMouseTarget := 0;
end;

procedure TWDWinHiddenSource.ReleaseAll;
var
  i: Integer;
  Target: HWND;
  Tid: DWORD;
begin
  if Length(FPressed) > 0 then begin
    Target := KeyTarget(Tid);
    for i := High(FPressed) downto 0 do
      if FPressed[i].VK <> 0 then begin
        UpdateKeyState(FPressed[i].VK, False);
        if Target <> 0 then PostKey(Target, FPressed[i].VK, FPressed[i].Ext, False, False);
      end;
    FPressed := nil;
  end;
  FillChar(FKeyState, SizeOf(FKeyState), 0);
  FillChar(FApplied, SizeOf(FApplied), 0);
  FReleaseAt := 0;
  ApplyKeyState;
  for i := 1 to 9 do
    if FButtons and (1 shl i) <> 0 then InjectButton(i, False);
  FButtons := 0;
  if FSB.Active then ScrollUp;
  FDragWnd := 0;
  FPendingNC := 0;
  FNCDown := False;
  FMouseTarget := 0;
end;

{$ENDIF}

end.
