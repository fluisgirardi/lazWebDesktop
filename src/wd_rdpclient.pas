unit wd_rdpclient;

{ Embedded Remote Desktop client for the Terminal Services backend
  (wd_tshost). Hosts the RDP ActiveX control of Windows (mstscax.dll,
  MsRdpClient9+ "NotSafeForScripting") in this process, so no external
  program, agent or SYSTEM service is needed.

  - The control lives on its own STA thread with a message loop (COM
    apartment rule): every call into it happens on that thread. Other
    threads talk to it through window messages on the host window
    (WM_WD_RESIZE, WM_WD_CURSOR) or plain posted input messages.
  - The host window is a top-level popup on the server's desktop, cloaked
    by DWM (DWMWA_CLOAK) and layered with alpha 0 + WS_EX_TRANSPARENT: it is
    never seen nor clicked on the server's screen, but for the control it is
    a visible window, so it keeps rendering. Measured on Windows Server 2022
    (see docs/WINDOWS_PORT.md, M5): on a desktop made with CreateDesktop
    Connect fails with E_OUTOFMEMORY; a hidden (not WS_VISIBLE) or
    off-screen window connects but paints nothing.
  - Image: PrintWindow(host, dc, 0) - the control paints its back buffer,
    ~0 ms for 1024x700.
  - Input: mouse messages posted to the control's input window (class
    IHWindowClass). Keys are queued to the RDP thread (PostKey): plain keys
    go as key messages to the input window (scan code in lParam, which the
    control sends to the server); while a modifier is held, through the
    control's SendKeys with the modifiers in the same call (see PostKey).
  - Resize: IMsRdpClient9.UpdateSessionDisplaySettings (display control
    channel, Windows 8.1 / Server 2012 R2 and later servers).
  - The OLE container (site, in-place frame, event sink) is written by hand
    with the interfaces of FPC's ActiveX unit; the control's own interfaces
    are used through late binding (OleVariant), except IMsTscNonScriptable
    (ClearTextPassword), which is not a dispatch interface. }

{$mode objfpc}{$H+}

interface

{$IFDEF WINDOWS}

uses
  Classes, SysUtils, Windows, ActiveX, ComObj, Variants, SyncObjs;

const
  WM_WD_RESIZE = WM_APP + 101;   // wParam = width, lParam = height
  WM_WD_CURSOR = WM_APP + 102;   // result = HCURSOR of the remote pointer
  WM_WD_KEY = WM_APP + 103;      // wParam = scan code or (VK shl 16), lParam = 1 down

type
  TWDRdpLogProc = procedure(const Msg: String) of object;

  { TWDRdpClient }

  TWDRdpClient = class
  private
    FThread: TThread;
    FLog: TWDRdpLogProc;
    FLoginEvent: TEventObject;
    FLock: TRTLCriticalSection;
    FHostWnd, FInputWnd: HWND;
    FHkl: HKL;
    FWidth, FHeight: Integer;
    FLoggedIn, FDisconnected: Boolean;
    FDiscReason: Integer;
    FLastError: String;
    procedure DoLog(const S: String);
    procedure SetError(const S: String);
  public
    Server: String;
    Port: Integer;
    Domain, UserName, Password: String;
    { Remote initial program (honoured only where the server allows it:
      RD Session Host role; Windows Server in administration mode ignores it). }
    StartProgram, WorkDir: String;
    constructor Create(ALog: TWDRdpLogProc);
    destructor Destroy; override;
    { Starts the client and waits for the logon (or a failure). The password
      is handed to the control and wiped here. }
    function Connect(AWidth, AHeight: Integer; ATimeoutMs: Integer = 60000): Boolean;
    { Disconnects (the Windows session stays, disconnected) and frees the
      control. Any thread. }
    procedure Disconnect;
    function Connected: Boolean;
    { Asks the server for a new desktop size (asynchronous). }
    function Resize(AWidth, AHeight: Integer): Boolean;
    procedure GetSize(out AWidth, AHeight: Integer);
    { Paints the remote desktop into DC (top-left at 0,0). Any thread. }
    function Paint(DC: HDC): Boolean;
    { Current remote pointer shape (0 = unknown/hidden). Any thread. }
    function QueryCursor: HCURSOR;
    { Sends a key (VK + scan code, $E0xx = extended) to the server. Queued
      to the RDP thread (in order with the mouse messages posted to
      InputWindow). There, plain keys go as key messages to the input
      window; while a modifier (Shift, Ctrl, Alt, Win) is held the key goes
      through the control's SendKeys together with the held modifiers. Any
      thread. Measured on Server 2022: modifiers in key messages are lost
      (the control keeps its own modifier state), and SendKeys re-syncs
      them before every call and drops some scan codes ("=" $0D). }
    procedure PostKey(AVK, AScan: Word; ADown: Boolean);
    property HostWindow: HWND read FHostWnd;
    property InputWindow: HWND read FInputWnd;
    { Keyboard layout the control announced to the server (= its thread's). }
    property KeyboardLayout: HKL read FHkl;
    property DisconnectReason: Integer read FDiscReason;
    property LastError: String read FLastError;
  end;

{$ENDIF}

implementation

{$IFDEF WINDOWS}

uses
  wd_winapi;

const
  // newest first; 9 is the first with UpdateSessionDisplaySettings
  RDP_CLSIDS: array[0..2] of TGUID = (
    '{1DF7C823-B2D4-4B54-975A-F2AC5D7CF8B8}',  // MsRdpClient11NotSafeForScripting
    '{A0C63C30-F08D-4AB4-907C-34905D770C7D}',  // MsRdpClient10NotSafeForScripting
    '{8B918B82-7985-4C24-89DF-C33AD2BBFBCD}'); // MsRdpClient9NotSafeForScripting
  DIID_IMsTscAxEvents: TGUID = '{336D5562-EFA8-482E-8CB3-C5C0FC7A7DB6}';
  HOST_CLASS = 'WDRdpHostWindow';
  DWMWA_CLOAK = 13;
  WS_EX_LAYERED_ = $00080000;
  WS_EX_NOACTIVATE_ = $08000000;
  LWA_ALPHA_ = 2;

type
  IMsTscNonScriptable = interface(IUnknown)
    ['{C1E6743A-41C1-4A74-832A-0DD06C1C7A0E}']
    function Set_ClearTextPassword(const P: WideString): HRESULT; stdcall;
    // the rest of the vtable, in order (to reach SendKeys below)
    function Set_PortablePassword(const P: WideString): HRESULT; stdcall;
    function Get_PortablePassword(out P: WideString): HRESULT; stdcall;
    function Set_PortableSalt(const P: WideString): HRESULT; stdcall;
    function Get_PortableSalt(out P: WideString): HRESULT; stdcall;
    function Set_BinaryPassword(const P: WideString): HRESULT; stdcall;
    function Get_BinaryPassword(out P: WideString): HRESULT; stdcall;
    function Set_BinarySalt(const P: WideString): HRESULT; stdcall;
    function Get_BinarySalt(out P: WideString): HRESULT; stdcall;
    function ResetPassword: HRESULT; stdcall;
  end;

  IMsRdpClientNonScriptable = interface(IMsTscNonScriptable)
    ['{2F079C4C-87B2-4AFD-97AB-20CDB43038AE}']
    function NotifyRedirectDeviceChange(wp: WPARAM; lp: LPARAM): HRESULT; stdcall;
    { pbArrayKeyUp: VARIANT_BOOL per key; plKeyData: scan code per key
      ($100 or code = extended key) }
    function SendKeys(numKeys: Integer; pbArrayKeyUp: PWordBool;
      plKeyData: PInteger): HRESULT; stdcall;
  end;

  { the control's event dispinterface: an IDispatch with its IID, so that
    the connection point accepts our sink }
  IWDRdpEvents = interface(IDispatch)
    ['{336D5562-EFA8-482E-8CB3-C5C0FC7A7DB6}']
  end;

  TWDRdpThread = class;

  { TWDRdpSite - OLE client site + in-place site/frame + event sink }

  TWDRdpSite = class(TInterfacedObject, IOleClientSite, IOleInPlaceSite,
    IOleInPlaceFrame, IWDRdpEvents)
  private
    FOwner: TWDRdpThread;
  public
    constructor Create(AOwner: TWDRdpThread);
    // IOleClientSite
    function SaveObject: HResult; stdcall;
    function GetMoniker(dwAssign: Longint; dwWhichMoniker: Longint; out mk: IMoniker): HResult; stdcall;
    function GetContainer(out container: IOleContainer): HResult; stdcall;
    function ShowObject: HResult; stdcall;
    function OnShowWindow(fShow: BOOL): HResult; stdcall;
    function RequestNewObjectLayout: HResult; stdcall;
    // IOleWindow
    function GetWindow(out wnd: HWnd): HResult; stdcall;
    function ContextSensitiveHelp(fEnterMode: BOOL): HResult; stdcall;
    // IOleInPlaceSite
    function CanInPlaceActivate: HResult; stdcall;
    function OnInPlaceActivate: HResult; stdcall;
    function OnUIActivate: HResult; stdcall;
    function GetWindowContext(out ppframe: IOleInPlaceFrame; out ppdoc: IOleInPlaceUIWindow;
      lprcposrect: LPRECT; lprccliprect: LPRECT; lpframeinfo: LPOLEINPLACEFRAMEINFO): HResult; stdcall;
    function Scroll(scrollExtant: TSIZE): HResult; stdcall;
    function OnUIDeactivate(fUndoable: BOOL): HResult; stdcall;
    function OnInPlaceDeactivate: HResult; stdcall;
    function DiscardUndoState: HResult; stdcall;
    function DeactivateAndUndo: HResult; stdcall;
    function OnPosRectChange(lprcPosRect: LPRect): HResult; stdcall;
    // IOleInPlaceUIWindow
    function GetBorder(out rectBorder: TRect): HResult; stdcall;
    function RequestBorderSpace(const borderwidths: TRect): HResult; stdcall;
    function SetBorderSpace(const borderwidths: TRect): HResult; stdcall;
    function SetActiveObject(const activeObject: IOleInPlaceActiveObject; pszObjName: POleStr): HResult; stdcall;
    // IOleInPlaceFrame
    function InsertMenus(hmenuShared: HMenu; var menuWidths: TOleMenuGroupWidths): HResult; stdcall;
    function SetMenu(hmenuShared: HMenu; holemenu: HMenu; hwndActiveObject: HWnd): HResult; stdcall;
    function RemoveMenus(hmenuShared: HMenu): HResult; stdcall;
    function SetStatusText(pszStatusText: POleStr): HResult; stdcall;
    function EnableModeless(fEnable: BOOL): HResult; stdcall;
    function TranslateAccelerator(var msg: TMsg; wID: Word): HResult; stdcall;
    // IDispatch (events)
    function GetTypeInfoCount(out count: longint): HResult; stdcall;
    function GetTypeInfo(Index, LocaleID: longint; out TypeInfo): HResult; stdcall;
    function GetIDsOfNames(const iid: TGUID; names: Pointer; NameCount, LocaleID: LongInt;
      DispIDs: Pointer): HResult; stdcall;
    function Invoke(DispID: LongInt; const iid: TGUID; LocaleID: longint; Flags: Word;
      var params; VarResult, ExcepInfo, ArgErr: pointer): HResult; stdcall;
  end;

  { TWDRdpThread }

  TWDRdpThread = class(TThread)
  private
    FClient: TWDRdpClient;
    FWnd: HWND;
    FW, FH: Integer;
    FSite: TWDRdpSite;
    FSiteRef: IUnknown;
    FUnk: IUnknown;
    FCtl: OleVariant;
    FKeys: IMsRdpClientNonScriptable;
    FMods: array[0..255] of Boolean;   // modifiers held (RDP thread only)
    FPassword: UnicodeString;
    procedure Run;
    procedure Pump;
    function FindInputWindow: HWND;
    procedure OnLoginComplete;
    procedure OnDisconnected(AReason: Integer);
    procedure DoResize(AW, AH: Integer);
    function DoCursor: HCURSOR;
    procedure DoKey(AVK, AScan: Word; ADown: Boolean);
  protected
    procedure Execute; override;
  public
    constructor Create(AClient: TWDRdpClient; AW, AH: Integer; const APassword: UnicodeString);
  end;

function DwmSetWindowAttribute(h: HWND; attr: DWORD; p: Pointer; cb: DWORD): HRESULT;
  stdcall; external 'dwmapi.dll';
function SetLayeredWindowAttributes_(h: HWND; crKey: COLORREF; bAlpha: Byte;
  dwFlags: DWORD): BOOL; stdcall; external 'user32.dll' name 'SetLayeredWindowAttributes';

procedure WipeUnicode(var S: UnicodeString);
begin
  if S <> '' then begin
    UniqueString(S);
    FillChar(S[1], Length(S) * SizeOf(WideChar), 0);
  end;
  S := '';
end;

procedure WipeAnsi(var S: String);
begin
  if S <> '' then begin
    UniqueString(S);
    FillChar(S[1], Length(S), 0);
  end;
  S := '';
end;

{ ---------- host window ---------- }


function HostWndProc(h: HWND; m: UINT; wp: WPARAM; lp: LPARAM): LRESULT; stdcall;
var
  T: TWDRdpThread;
begin
  T := TWDRdpThread(Pointer(GetWindowLongPtrW(h, GWLP_USERDATA)));
  if T <> nil then
    case m of
      WM_WD_RESIZE:
        begin
          T.DoResize(Integer(wp), Integer(lp));
          Exit(0);
        end;
      WM_WD_CURSOR:
        Exit(LRESULT(T.DoCursor));
      WM_WD_KEY:
        begin
          T.DoKey(Word(wp shr 16), Word(wp and $FFFF), lp <> 0);
          Exit(0);
        end;
      WM_MOUSEACTIVATE:
        Exit(MA_NOACTIVATE);
    end;
  Result := DefWindowProcW(h, m, wp, lp);
end;

var
  GClassLock: TRTLCriticalSection;
  GClassRegistered: Boolean = False;

procedure RegisterHostClass;
var
  WC: TWndClassExW;
begin
  EnterCriticalSection(GClassLock);
  try
    if GClassRegistered then Exit;
    WC := Default(TWndClassExW);
    WC.cbSize := SizeOf(WC);
    WC.lpfnWndProc := @HostWndProc;
    WC.hInstance := HInstance;
    WC.lpszClassName := HOST_CLASS;
    WC.hbrBackground := GetStockObject(BLACK_BRUSH);
    WC.hCursor := LoadCursor(0, IDC_ARROW);
    GClassRegistered := RegisterClassExW(WC) <> 0;
  finally
    LeaveCriticalSection(GClassLock);
  end;
end;

{ ---------- TWDRdpSite ---------- }

constructor TWDRdpSite.Create(AOwner: TWDRdpThread);
begin
  inherited Create;
  FOwner := AOwner;
end;

function TWDRdpSite.SaveObject: HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.GetMoniker(dwAssign: Longint; dwWhichMoniker: Longint; out mk: IMoniker): HResult; stdcall;
begin mk := nil; Result := E_NOTIMPL; end;

function TWDRdpSite.GetContainer(out container: IOleContainer): HResult; stdcall;
begin container := nil; Result := E_NOINTERFACE; end;

function TWDRdpSite.ShowObject: HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.OnShowWindow(fShow: BOOL): HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.RequestNewObjectLayout: HResult; stdcall;
begin Result := E_NOTIMPL; end;

function TWDRdpSite.GetWindow(out wnd: HWnd): HResult; stdcall;
begin wnd := FOwner.FWnd; Result := S_OK; end;

function TWDRdpSite.ContextSensitiveHelp(fEnterMode: BOOL): HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.CanInPlaceActivate: HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.OnInPlaceActivate: HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.OnUIActivate: HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.GetWindowContext(out ppframe: IOleInPlaceFrame; out ppdoc: IOleInPlaceUIWindow;
  lprcposrect: LPRECT; lprccliprect: LPRECT; lpframeinfo: LPOLEINPLACEFRAMEINFO): HResult; stdcall;
begin
  ppframe := Self;
  ppdoc := nil;
  if lprcposrect <> nil then lprcposrect^ := Classes.Rect(0, 0, FOwner.FW, FOwner.FH);
  if lprccliprect <> nil then lprccliprect^ := Classes.Rect(0, 0, FOwner.FW, FOwner.FH);
  if lpframeinfo <> nil then begin
    lpframeinfo^.fMDIApp := False;
    lpframeinfo^.hwndFrame := FOwner.FWnd;
    lpframeinfo^.haccel := 0;
    lpframeinfo^.cAccelEntries := 0;
  end;
  Result := S_OK;
end;

function TWDRdpSite.Scroll(scrollExtant: TSIZE): HResult; stdcall;
begin Result := S_FALSE; end;

function TWDRdpSite.OnUIDeactivate(fUndoable: BOOL): HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.OnInPlaceDeactivate: HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.DiscardUndoState: HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.DeactivateAndUndo: HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.OnPosRectChange(lprcPosRect: LPRect): HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.GetBorder(out rectBorder: TRect): HResult; stdcall;
begin Result := INPLACE_E_NOTOOLSPACE; end;

function TWDRdpSite.RequestBorderSpace(const borderwidths: TRect): HResult; stdcall;
begin Result := INPLACE_E_NOTOOLSPACE; end;

function TWDRdpSite.SetBorderSpace(const borderwidths: TRect): HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.SetActiveObject(const activeObject: IOleInPlaceActiveObject;
  pszObjName: POleStr): HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.InsertMenus(hmenuShared: HMenu; var menuWidths: TOleMenuGroupWidths): HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.SetMenu(hmenuShared: HMenu; holemenu: HMenu; hwndActiveObject: HWnd): HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.RemoveMenus(hmenuShared: HMenu): HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.SetStatusText(pszStatusText: POleStr): HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.EnableModeless(fEnable: BOOL): HResult; stdcall;
begin Result := S_OK; end;

function TWDRdpSite.TranslateAccelerator(var msg: TMsg; wID: Word): HResult; stdcall;
begin Result := S_FALSE; end;

function TWDRdpSite.GetTypeInfoCount(out count: longint): HResult; stdcall;
begin count := 0; Result := S_OK; end;

function TWDRdpSite.GetTypeInfo(Index, LocaleID: longint; out TypeInfo): HResult; stdcall;
begin Result := E_NOTIMPL; end;

function TWDRdpSite.GetIDsOfNames(const iid: TGUID; names: Pointer; NameCount,
  LocaleID: LongInt; DispIDs: Pointer): HResult; stdcall;
begin Result := E_NOTIMPL; end;

{ Integer argument AIdx (0 = first declared) of an event. }
function EventArgInt(const DP: TDispParams; AIdx: Integer): Integer;
var
  V: PVariantArg;
begin
  Result := 0;
  if (AIdx < 0) or (AIdx >= Integer(DP.cArgs)) then Exit;
  // arguments come in reverse order
  V := @PVariantArgList(DP.rgvarg)^[Integer(DP.cArgs) - 1 - AIdx];
  case V^.vt of
    VT_I2: Result := V^.iVal;
    VT_UI4: Result := Integer(V^.ulVal);
    VT_BOOL: Result := Ord(V^.vbool);
  else
    Result := V^.lVal;
  end;
end;

function TWDRdpSite.Invoke(DispID: LongInt; const iid: TGUID; LocaleID: longint;
  Flags: Word; var params; VarResult, ExcepInfo, ArgErr: pointer): HResult; stdcall;
var
  DP: TDispParams absolute params;
  C: TWDRdpClient;
begin
  Result := S_OK;
  C := FOwner.FClient;
  try
    case DispID of
      2: C.DoLog('RDP: conectado');
      3: FOwner.OnLoginComplete;
      4: FOwner.OnDisconnected(EventArgInt(DP, 0));
      10: C.DoLog(Format('RDP: erro fatal %d', [EventArgInt(DP, 0)]));
      11: C.DoLog(Format('RDP: aviso %d', [EventArgInt(DP, 0)]));
      12:
        begin
          EnterCriticalSection(C.FLock);
          C.FWidth := EventArgInt(DP, 0);
          C.FHeight := EventArgInt(DP, 1);
          LeaveCriticalSection(C.FLock);
        end;
      17: C.DoLog(Format('RDP: reconectando (motivo %d, tentativa %d)',
            [EventArgInt(DP, 0), EventArgInt(DP, 1)]));
      22: // OnLogonError
        case EventArgInt(DP, 0) of
          -5: begin
                // LOGON_MSG_BUMP_OPTIONS: the server shows "pick a user to
                // disconnect" (connection limit): nobody here can answer it
                C.SetError('Limit of simultaneous Windows sessions reached (without ' +
                  'the Remote Desktop Session Host role Windows Server allows only ' +
                  '2 sessions, the console one included): close another session');
                C.FLoginEvent.SetEvent;
              end;
          -6: begin
                // LOGON_MSG_NO_PERMISSION
                C.SetError('The account is not allowed to log on remotely ' +
                  '(group Remote Desktop Users)');
                C.FLoginEvent.SetEvent;
              end;
        end;
    end;
  except
    // never let an exception cross the COM boundary
  end;
end;

{ ---------- TWDRdpThread ---------- }

constructor TWDRdpThread.Create(AClient: TWDRdpClient; AW, AH: Integer;
  const APassword: UnicodeString);
begin
  FClient := AClient;
  FW := AW;
  FH := AH;
  FPassword := APassword;
  FreeOnTerminate := False;
  inherited Create(False);
end;

procedure TWDRdpThread.Execute;
begin
  try
    Run;
  except
    on E: Exception do
      FClient.SetError('RDP client: ' + E.Message);
  end;
  WipeUnicode(FPassword);
  FClient.FLoginEvent.SetEvent;  // never leave Connect waiting
end;

procedure TWDRdpThread.Pump;
var
  M: TMsg;
begin
  while PeekMessageW(M, 0, 0, 0, PM_REMOVE) do begin
    TranslateMessage(M);
    DispatchMessageW(M);
  end;
end;

function EnumFindInput(h: HWND; lp: LPARAM): BOOL; stdcall;
var
  Cls: array[0..63] of WideChar;
begin
  Result := True;
  if (GetClassNameW(h, @Cls[0], Length(Cls)) > 0) and
     (WideString(PWideChar(@Cls[0])) = 'IHWindowClass') then begin
    PHandle(lp)^ := h;
    Result := False;
  end;
end;

function TWDRdpThread.FindInputWindow: HWND;
begin
  Result := 0;
  EnumChildWindows(FWnd, @EnumFindInput, LPARAM(@Result));
end;

procedure TWDRdpThread.OnLoginComplete;
begin
  FClient.FInputWnd := FindInputWindow;
  FClient.FLoggedIn := True;
  FClient.DoLog('RDP: logon concluido');
  FClient.FLoginEvent.SetEvent;
end;

procedure TWDRdpThread.OnDisconnected(AReason: Integer);
var
  Txt: String;
begin
  FClient.FDiscReason := AReason;
  Txt := '';
  try
    Txt := String(FCtl.GetErrorDescription(AReason, FCtl.ExtendedDisconnectReason));
  except
  end;
  if not FClient.FLoggedIn then
    FClient.SetError(Format('RDP connection refused (code %d): %s', [AReason, Txt]))
  else if not Terminated then
    FClient.DoLog(Format('RDP: desconectado (codigo %d): %s', [AReason, Txt]));
  FClient.FDisconnected := True;
  FClient.FLoginEvent.SetEvent;
end;

procedure TWDRdpThread.DoResize(AW, AH: Integer);
var
  R: TRect;
  IPO: IOleInPlaceObject;
begin
  if FUnk = nil then Exit;
  FW := AW;
  FH := AH;
  SetWindowPos(FWnd, 0, 0, 0, AW, AH, SWP_NOZORDER or SWP_NOACTIVATE or SWP_NOMOVE);
  R := Classes.Rect(0, 0, AW, AH);
  if Supports(FUnk, IOleInPlaceObject, IPO) then
    IPO.SetObjectRects(@R, @R);
  try
    // desktop size, physical size in mm (0 = keep), orientation, scale 100%
    FCtl.UpdateSessionDisplaySettings(AW, AH, 0, 0, 0, 100, 100);
  except
    on E: Exception do
      FClient.DoLog('RDP: redimensionamento recusado: ' + E.Message);
  end;
end;

function TWDRdpThread.DoCursor: HCURSOR;
var
  IH: HWND;
begin
  // the control sets the remote pointer in answer to WM_SETCURSOR on its
  // input window; GetCursor on this (the window's) thread then returns it.
  // The host is never the foreground window, so the real cursor of the
  // server's screen is not affected.
  Result := 0;
  IH := FClient.FInputWnd;
  if IH = 0 then Exit;
  SendMessageW(IH, WM_SETCURSOR, WPARAM(IH), MakeLong(HTCLIENT, WM_MOUSEMOVE));
  Result := GetCursor;
end;

procedure TWDRdpThread.DoKey(AVK, AScan: Word; ADown: Boolean);
const
  MODS: array[0..7] of Byte = (VK_LSHIFT, VK_RSHIFT, VK_LCONTROL, VK_RCONTROL,
    VK_LMENU, VK_RMENU, VK_LWIN, VK_RWIN);
  MOD_SCANS: array[0..7] of Integer = ($2A, $36, $1D, $11D, $38, $138, $15B, $15C);
var
  i, N: Integer;
  IsMod, AnyMod: Boolean;
  Ups: array[0..8] of WordBool;
  Data: array[0..8] of Integer;
  LP: LPARAM;
  IH: HWND;
begin
  if not FClient.FLoggedIn or FClient.FDisconnected then Exit;
  IsMod := False;
  AnyMod := False;
  for i := 0 to High(MODS) do begin
    if AVK = MODS[i] then begin
      FMods[AVK] := ADown;
      IsMod := True;
    end;
    if FMods[MODS[i]] then AnyMod := True;
  end;
  IH := FClient.FInputWnd;
  if not IsMod and not AnyMod and (IH <> 0) then begin
    // plain key: a key message straight to the input window (synchronous,
    // same thread: keeps the order). SendKeys loses some keys ("=").
    LP := 1 or (LPARAM(AScan and $FF) shl 16);
    if AScan and $FF00 <> 0 then LP := LP or (LPARAM(1) shl 24);
    if not ADown then LP := LP or (LPARAM(3) shl 30);
    if ADown then SendMessageW(IH, WM_KEYDOWN, AVK, LP)
    else SendMessageW(IH, WM_KEYUP, AVK, LP);
    Exit;
  end;
  if FKeys = nil then Exit;
  // With modifiers: the control takes them from its own state, not from
  // key messages, and re-syncs them before every SendKeys call (measured:
  // Shift down and O in separate calls give "o", in one call "O"), so each
  // call carries the modifiers held.
  N := 0;
  if not IsMod then
    for i := 0 to High(MODS) do
      if FMods[MODS[i]] then begin
        Ups[N] := False;
        Data[N] := MOD_SCANS[i];
        Inc(N);
      end;
  Ups[N] := not ADown;
  Data[N] := AScan and $FF;
  if AScan and $FF00 <> 0 then Data[N] := Data[N] or $100;
  Inc(N);
  FKeys.SendKeys(N, @Ups[0], @Data[0]);
end;

procedure TWDRdpThread.Run;
var
  Ole: IOleObject;
  CPC: IConnectionPointContainer;
  CP: IConnectionPoint;
  NS: IMsTscNonScriptable;
  Cookie: DWORD;
  R: TRect;
  hr: HRESULT;
  i: Integer;
  Cloak: DWORD;
  Adv: OleVariant;
  Deadline: QWord;
  Requested: Boolean;
begin
  hr := OleInitialize(nil);
  if Failed(hr) then begin
    FClient.SetError(Format('OleInitialize failed: %x', [hr]));
    Exit;
  end;
  Ole := nil;
  try
    WDSetThreadDpiAware;
    FClient.FHkl := GetKeyboardLayout(0);
    RegisterHostClass;
    FWnd := CreateWindowExW(WS_EX_TOOLWINDOW or WS_EX_NOACTIVATE_ or WS_EX_LAYERED_ or
      WS_EX_TRANSPARENT, HOST_CLASS, 'WebDesktop RDP', WS_POPUP or WS_CLIPCHILDREN,
      0, 0, FW, FH, 0, 0, HInstance, nil);
    if FWnd = 0 then begin
      FClient.SetError('CreateWindowEx failed: ' + SysErrorMessage(GetLastError));
      Exit;
    end;
    SetWindowLongPtrW(FWnd, GWLP_USERDATA, LONG_PTR(Pointer(Self)));
    // invisible to the user and to the mouse, but "visible" for the control
    SetLayeredWindowAttributes_(FWnd, 0, 0, LWA_ALPHA_);
    Cloak := 1;
    DwmSetWindowAttribute(FWnd, DWMWA_CLOAK, @Cloak, SizeOf(Cloak));
    ShowWindow(FWnd, SW_SHOWNOACTIVATE);
    FClient.FHostWnd := FWnd;

    hr := E_FAIL;
    for i := 0 to High(RDP_CLSIDS) do begin
      hr := CoCreateInstance(RDP_CLSIDS[i], nil, CLSCTX_INPROC_SERVER, IUnknown, FUnk);
      if Succeeded(hr) then Break;
    end;
    if Failed(hr) then begin
      FClient.SetError(Format('RDP control (mstscax.dll, MsRdpClient9 or ' +
        'newer) not available: %x', [hr]));
      Exit;
    end;

    FSite := TWDRdpSite.Create(Self);
    FSiteRef := FSite as IOleClientSite;
    Ole := FUnk as IOleObject;
    Ole.SetClientSite(FSite as IOleClientSite);
    R := Classes.Rect(0, 0, FW, FH);
    hr := Ole.DoVerb(OLEIVERB_INPLACEACTIVATE, nil, FSite as IOleClientSite, 0, FWnd, R);
    if Failed(hr) then begin
      FClient.SetError(Format('Activation of the RDP control failed: %x', [hr]));
      Exit;
    end;
    Cookie := 0;
    if Supports(FUnk, IConnectionPointContainer, CPC) and
       Succeeded(CPC.FindConnectionPoint(DIID_IMsTscAxEvents, CP)) then
      CP.Advise(FSite as IWDRdpEvents, Cookie);

    FCtl := FUnk as IDispatch;
    FCtl.Server := WideString(FClient.Server);
    if FClient.Domain <> '' then FCtl.Domain := WideString(FClient.Domain);
    FCtl.UserName := WideString(FClient.UserName);
    FCtl.DesktopWidth := FW;
    FCtl.DesktopHeight := FH;
    FCtl.ColorDepth := 32;
    Adv := FCtl.AdvancedSettings9;
    if FClient.Port > 0 then Adv.RDPPort := FClient.Port;
    Adv.AuthenticationLevel := 0;        // loopback/self-signed: no warning dialog
    Adv.EnableCredSspSupport := True;    // NLA
    Adv.SmartSizing := False;
    Adv.ContainerHandledFullScreen := 1;
    Adv.EnableAutoReconnect := True;
    Adv.RedirectClipboard := False;
    Adv.RedirectDrives := False;
    Adv.RedirectPrinters := False;
    Adv.AudioRedirectionMode := 2;       // no audio
    if FClient.StartProgram <> '' then begin
      // (writes through a property chain don't reach the object with FPC's
      // late binding: always through a variable)
      Adv := FCtl.SecuredSettings3;
      Adv.StartProgram := WideString(FClient.StartProgram);
      if FClient.WorkDir <> '' then Adv.WorkDir := WideString(FClient.WorkDir);
    end;
    Adv := Unassigned;
    NS := FUnk as IMsTscNonScriptable;
    NS.Set_ClearTextPassword(FPassword);
    NS := nil;
    Supports(FUnk, IMsRdpClientNonScriptable, FKeys);
    WipeUnicode(FPassword);
    FCtl.Connect;

    // message loop until asked to stop
    Requested := False;
    Deadline := 0;
    repeat
      MsgWaitForMultipleObjects(0, nil^, False, 50, QS_ALLINPUT);
      Pump;
      if Terminated and not Requested then begin
        Requested := True;
        Deadline := GetTickCount64 + 5000;
        if not FClient.FDisconnected then
          try
            FCtl.Disconnect;
          except
          end;
      end;
    until Requested and (FClient.FDisconnected or (GetTickCount64 > Deadline));

    if (CP <> nil) and (Cookie <> 0) then CP.Unadvise(Cookie);
    CP := nil;
    CPC := nil;
  finally
    FClient.FInputWnd := 0;
    FClient.FHostWnd := 0;
    if Ole <> nil then begin
      Ole.Close(OLECLOSE_NOSAVE);
      Ole.SetClientSite(nil);
      Ole := nil;
    end;
    FKeys := nil;
    FCtl := Unassigned;
    FUnk := nil;
    if FWnd <> 0 then begin
      SetWindowLongPtrW(FWnd, GWLP_USERDATA, 0);
      DestroyWindow(FWnd);
      FWnd := 0;
    end;
    Pump;
    FSiteRef := nil;
    OleUninitialize;
  end;
end;

{ ---------- TWDRdpClient ---------- }

constructor TWDRdpClient.Create(ALog: TWDRdpLogProc);
begin
  inherited Create;
  FLog := ALog;
  InitCriticalSection(FLock);
  FLoginEvent := TEventObject.Create(nil, True, False, '');
  Server := '127.0.0.2';
end;

destructor TWDRdpClient.Destroy;
begin
  Disconnect;
  WipeAnsi(Password);
  FLoginEvent.Free;
  DoneCriticalSection(FLock);
  inherited Destroy;
end;

procedure TWDRdpClient.DoLog(const S: String);
begin
  if Assigned(FLog) then FLog(S);
end;

procedure TWDRdpClient.SetError(const S: String);
begin
  EnterCriticalSection(FLock);
  try
    if FLastError = '' then FLastError := S;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

function TWDRdpClient.Connect(AWidth, AHeight: Integer; ATimeoutMs: Integer): Boolean;
var
  Pw: UnicodeString;
begin
  if FThread <> nil then Exit(Connected);
  FWidth := AWidth;
  FHeight := AHeight;
  Pw := UnicodeString(Password);
  WipeAnsi(Password);
  FLoginEvent.ResetEvent;
  FThread := TWDRdpThread.Create(Self, AWidth, AHeight, Pw);
  WipeUnicode(Pw);
  if FLoginEvent.WaitFor(ATimeoutMs) <> wrSignaled then
    SetError('Timed out waiting for the RDP logon');
  Result := FLoggedIn and not FDisconnected;
  if Result then FLastError := ''
  else if FLastError = '' then SetError('RDP logon failed');
end;

procedure TWDRdpClient.Disconnect;
var
  H: HWND;
begin
  if FThread = nil then Exit;
  FThread.Terminate;
  H := FHostWnd;
  if H <> 0 then PostMessageW(H, WM_NULL, 0, 0);  // wake the loop
  FThread.WaitFor;
  FreeAndNil(FThread);
end;

function TWDRdpClient.Connected: Boolean;
begin
  Result := (FThread <> nil) and FLoggedIn and not FDisconnected;
end;

function TWDRdpClient.Resize(AWidth, AHeight: Integer): Boolean;
var
  H: HWND;
begin
  H := FHostWnd;
  Result := Connected and (H <> 0) and
    PostMessageW(H, WM_WD_RESIZE, WPARAM(AWidth), LPARAM(AHeight));
end;

procedure TWDRdpClient.GetSize(out AWidth, AHeight: Integer);
begin
  EnterCriticalSection(FLock);
  try
    AWidth := FWidth;
    AHeight := FHeight;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

function TWDRdpClient.Paint(DC: HDC): Boolean;
var
  H: HWND;
begin
  H := FHostWnd;
  // PrintWindow sends WM_PRINT to the RDP thread: the control paints its
  // back buffer
  Result := (H <> 0) and WD_PrintWindow(H, DC, 0);
end;

procedure TWDRdpClient.PostKey(AVK, AScan: Word; ADown: Boolean);
var
  H: HWND;
begin
  H := FHostWnd;
  if (H <> 0) and (AScan <> 0) then
    PostMessageW(H, WM_WD_KEY, WPARAM(AScan) or (WPARAM(AVK) shl 16), Ord(ADown));
end;

function TWDRdpClient.QueryCursor: HCURSOR;
var
  H: HWND;
  R: DWORD_PTR;
begin
  Result := 0;
  H := FHostWnd;
  if (H = 0) or not Connected then Exit;
  R := 0;
  if SendMessageTimeoutW(H, WM_WD_CURSOR, 0, 0, SMTO_ABORTIFHUNG or SMTO_BLOCK,
    200, @R) <> 0 then
    Result := HCURSOR(R);
end;

initialization
  InitCriticalSection(GClassLock);
finalization
  DoneCriticalSection(GClassLock);

{$ENDIF}

end.
