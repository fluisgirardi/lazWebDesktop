unit wd_winapi;

{ Win32 declarations used by the Windows backends (wd_windesktop,
  wd_capture_win). Declared here with our own names/records instead of the
  ones in FPC's Windows unit: those vary between FPC versions (overloads,
  var vs pointer parameters, missing job object API). Windows only. }

{$mode objfpc}{$H+}
{$PACKRECORDS C}

interface

{$IFDEF WINDOWS}

uses
  Windows;

const
  // SendInput
  INPUT_MOUSE    = 0;
  INPUT_KEYBOARD = 1;

  MOUSEEVENTF_MOVE        = $0001;
  MOUSEEVENTF_LEFTDOWN    = $0002;
  MOUSEEVENTF_LEFTUP      = $0004;
  MOUSEEVENTF_RIGHTDOWN   = $0008;
  MOUSEEVENTF_RIGHTUP     = $0010;
  MOUSEEVENTF_MIDDLEDOWN  = $0020;
  MOUSEEVENTF_MIDDLEUP    = $0040;
  MOUSEEVENTF_XDOWN       = $0080;
  MOUSEEVENTF_XUP         = $0100;
  MOUSEEVENTF_WHEEL       = $0800;
  MOUSEEVENTF_HWHEEL      = $1000;
  MOUSEEVENTF_VIRTUALDESK = $4000;
  MOUSEEVENTF_ABSOLUTE    = $8000;

  KEYEVENTF_EXTENDEDKEY = $0001;
  KEYEVENTF_KEYUP       = $0002;
  KEYEVENTF_UNICODE     = $0004;
  KEYEVENTF_SCANCODE    = $0008;

  WD_XBUTTON1 = $0001;
  WD_XBUTTON2 = $0002;
  WD_WHEEL_DELTA = 120;

  // window messages / hit test values not in every FPC version
  WD_WM_MOUSEHWHEEL   = $020E;
  WD_WM_XBUTTONDOWN   = $020B;
  WD_WM_XBUTTONUP     = $020C;
  WD_WM_XBUTTONDBLCLK = $020D;
  WD_MK_XBUTTON1 = $0020;
  WD_MK_XBUTTON2 = $0040;

  WD_HTTRANSPARENT = -1;
  WD_HTCLIENT      = 1;
  WD_HTCAPTION     = 2;
  WD_HTSYSMENU     = 3;
  WD_HTMENU        = 5;
  WD_HTHSCROLL     = 6;
  WD_HTVSCROLL     = 7;
  WD_HTMINBUTTON   = 8;
  WD_HTMAXBUTTON   = 9;
  WD_HTLEFT        = 10;
  WD_HTRIGHT       = 11;
  WD_HTTOP         = 12;
  WD_HTTOPLEFT     = 13;
  WD_HTTOPRIGHT    = 14;
  WD_HTBOTTOM      = 15;
  WD_HTBOTTOMLEFT  = 16;
  WD_HTBOTTOMRIGHT = 17;
  WD_HTBORDER      = 18;
  WD_HTCLOSE       = 20;
  WD_HTHELP        = 21;

  WD_CWP_SKIPINVISIBLE   = $0001;
  WD_CWP_SKIPDISABLED    = $0002;
  WD_CWP_SKIPTRANSPARENT = $0004;

  WD_GA_ROOT = 2;

  WD_PW_CLIENTONLY        = $0001;
  WD_PW_RENDERFULLCONTENT = $0002;

  WD_WS_ACTIVECAPTION = $0001;
  WD_GUI_INMENUMODE = $0004;

  WD_CURSOR_SHOWING = $0001;

  WD_GCLP_HCURSOR = -12;

  WD_SMTO_ABORTIFHUNG = $0002;

  WD_MAPVK_VK_TO_VSC = 0;

  // menus
  WD_MN_GETHMENU = $01E1;
  WD_MF_BYPOSITION = $0400;
  WD_MF_GRAYED = $0001;
  WD_MF_DISABLED = $0002;
  WD_MF_HILITE = $0080;
  WD_MF_SEPARATOR = $0800;
  WD_SC_KEYMENU = $F100;

  // scroll bars
  WD_OBJID_CLIENT  = LONG($FFFFFFFC);
  WD_OBJID_VSCROLL = LONG($FFFFFFFB);
  WD_OBJID_HSCROLL = LONG($FFFFFFFA);
  WD_SB_HORZ = 0;
  WD_SB_VERT = 1;
  WD_SB_CTL  = 2;
  WD_SBS_VERT = $0001;
  WD_SIF_ALL = $0017;
  WD_SB_LINEUP = 0;
  WD_SB_LINEDOWN = 1;
  WD_SB_PAGEUP = 2;
  WD_SB_PAGEDOWN = 3;
  WD_SB_THUMBPOSITION = 4;
  WD_SB_THUMBTRACK = 5;
  WD_SB_ENDSCROLL = 8;
  WD_STATE_SYSTEM_UNAVAILABLE = $0001;
  WD_STATE_SYSTEM_INVISIBLE = $8000;

  // CreateDesktop access
  WD_DESKTOP_ALL = $01FF or $000F0000 {STANDARD_RIGHTS_REQUIRED};

  // CreateProcess
  WD_CREATE_SUSPENDED           = $00000004;
  WD_CREATE_NEW_CONSOLE         = $00000010;
  WD_CREATE_NEW_PROCESS_GROUP   = $00000200;
  WD_CREATE_UNICODE_ENVIRONMENT = $00000400;
  WD_STARTF_USESHOWWINDOW = $00000001;

  WD_PROCESS_QUERY_LIMITED_INFORMATION = $1000;
  WD_STILL_ACTIVE = 259;

  // Job objects
  WD_JobObjectBasicAccountingInformation = 1;
  WD_JobObjectExtendedLimitInformation = 9;
  WD_JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = $00002000;

  // DPI awareness contexts (pseudo handles)
  WD_DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = THandle(-4);

type
  TWDMouseInput = record
    dx, dy: LONG;
    mouseData: DWORD;
    dwFlags: DWORD;
    time: DWORD;
    dwExtraInfo: ULONG_PTR;
  end;

  TWDKeybdInput = record
    wVk: WORD;
    wScan: WORD;
    dwFlags: DWORD;
    time: DWORD;
    dwExtraInfo: ULONG_PTR;
  end;

  TWDInput = record
    itype: DWORD;
    case Integer of
      0: (mi: TWDMouseInput);
      1: (ki: TWDKeybdInput);
  end;
  PWDInput = ^TWDInput;

  TWDCursorInfo = record
    cbSize: DWORD;
    flags: DWORD;
    hCursor: HCURSOR;
    ptScreenPos: TPoint;
  end;

  TWDIconInfo = record
    fIcon: BOOL;
    xHotspot: DWORD;
    yHotspot: DWORD;
    hbmMask: HBITMAP;
    hbmColor: HBITMAP;
  end;

  TWDGUIThreadInfo = record
    cbSize: DWORD;
    flags: DWORD;
    hwndActive: HWND;
    hwndFocus: HWND;
    hwndCapture: HWND;
    hwndMenuOwner: HWND;
    hwndMoveSize: HWND;
    hwndCaret: HWND;
    rcCaret: TRect;
  end;

  TWDTitleBarInfo = record
    cbSize: DWORD;
    rcTitleBar: TRect;
    rgstate: array[0..5] of DWORD;  // 2 min, 3 max, 4 help, 5 close
  end;

  TWDScrollBarInfo = record
    cbSize: DWORD;
    rcScrollBar: TRect;
    dxyLineButton: Integer;
    xyThumbTop: Integer;
    xyThumbBottom: Integer;
    reserved: Integer;
    rgstate: array[0..5] of DWORD;
  end;

  TWDScrollInfo = record
    cbSize: UINT;
    fMask: UINT;
    nMin, nMax: Integer;
    nPage: UINT;
    nPos: Integer;
    nTrackPos: Integer;
  end;

  TWDWindowInfo = record
    cbSize: DWORD;
    rcWindow: TRect;
    rcClient: TRect;
    dwStyle: DWORD;
    dwExStyle: DWORD;
    dwWindowStatus: DWORD;
    cxWindowBorders: UINT;
    cyWindowBorders: UINT;
    atomWindowType: Word;
    wCreatorVersion: Word;
  end;

  TWDStartupInfoW = record
    cb: DWORD;
    lpReserved: PWideChar;
    lpDesktop: PWideChar;
    lpTitle: PWideChar;
    dwX, dwY, dwXSize, dwYSize: DWORD;
    dwXCountChars, dwYCountChars: DWORD;
    dwFillAttribute: DWORD;
    dwFlags: DWORD;
    wShowWindow: WORD;
    cbReserved2: WORD;
    lpReserved2: PByte;
    hStdInput, hStdOutput, hStdError: THandle;
  end;

  TWDProcessInformation = record
    hProcess: THandle;
    hThread: THandle;
    dwProcessId: DWORD;
    dwThreadId: DWORD;
  end;

  TWDJobBasicLimit = record
    PerProcessUserTimeLimit: Int64;
    PerJobUserTimeLimit: Int64;
    LimitFlags: DWORD;
    MinimumWorkingSetSize: SIZE_T;
    MaximumWorkingSetSize: SIZE_T;
    ActiveProcessLimit: DWORD;
    Affinity: ULONG_PTR;
    PriorityClass: DWORD;
    SchedulingClass: DWORD;
  end;

  TWDIoCounters = record
    ReadOperationCount, WriteOperationCount, OtherOperationCount: QWord;
    ReadTransferCount, WriteTransferCount, OtherTransferCount: QWord;
  end;

  TWDJobExtendedLimit = record
    BasicLimitInformation: TWDJobBasicLimit;
    IoInfo: TWDIoCounters;
    ProcessMemoryLimit: SIZE_T;
    JobMemoryLimit: SIZE_T;
    PeakProcessMemoryUsed: SIZE_T;
    PeakJobMemoryUsed: SIZE_T;
  end;

  TWDJobBasicAccounting = record
    TotalUserTime, TotalKernelTime: Int64;
    ThisPeriodTotalUserTime, ThisPeriodTotalKernelTime: Int64;
    TotalPageFaultCount: DWORD;
    TotalProcesses: DWORD;
    ActiveProcesses: DWORD;
    TotalTerminatedProcesses: DWORD;
  end;

  TWDEnumWindowsProc = function(h: HWND; lp: LPARAM): BOOL; stdcall;

// user32
function WD_SendInput(cInputs: UINT; pInputs: PWDInput; cbSize: Integer): UINT; stdcall;
  external 'user32.dll' name 'SendInput';
function WD_GetCursorInfo(var pci: TWDCursorInfo): BOOL; stdcall;
  external 'user32.dll' name 'GetCursorInfo';
function WD_GetIconInfo(hIcon: HICON; var piconinfo: TWDIconInfo): BOOL; stdcall;
  external 'user32.dll' name 'GetIconInfo';
function WD_DrawIconEx(hdc: HDC; xLeft, yTop: Integer; hIcon: HICON;
  cxWidth, cyWidth: Integer; istepIfAniCur: UINT; hbrFlickerFreeDraw: HBRUSH;
  diFlags: UINT): BOOL; stdcall; external 'user32.dll' name 'DrawIconEx';
function WD_PrintWindow(h: HWND; hdcBlt: HDC; nFlags: UINT): BOOL; stdcall;
  external 'user32.dll' name 'PrintWindow';
function WD_GetGUIThreadInfo(idThread: DWORD; var pgui: TWDGUIThreadInfo): BOOL; stdcall;
  external 'user32.dll' name 'GetGUIThreadInfo';
function WD_CreateDesktopW(lpszDesktop, lpszDevice: PWideChar; pDevmode: Pointer;
  dwFlags: DWORD; dwDesiredAccess: DWORD; lpsa: Pointer): HDESK; stdcall;
  external 'user32.dll' name 'CreateDesktopW';
function WD_CloseDesktop(hDesktop: HDESK): BOOL; stdcall;
  external 'user32.dll' name 'CloseDesktop';
function WD_SetThreadDesktop(hDesktop: HDESK): BOOL; stdcall;
  external 'user32.dll' name 'SetThreadDesktop';
function WD_EnumDesktopWindows(hDesktop: HDESK; lpfn: TWDEnumWindowsProc;
  lParam: LPARAM): BOOL; stdcall; external 'user32.dll' name 'EnumDesktopWindows';
function WD_EnumWindows(lpfn: TWDEnumWindowsProc; lParam: LPARAM): BOOL; stdcall;
  external 'user32.dll' name 'EnumWindows';
function WD_ChildWindowFromPointEx(hwndParent: HWND; pt: TPoint; uFlags: UINT): HWND; stdcall;
  external 'user32.dll' name 'ChildWindowFromPointEx';
function WD_GetAncestor(h: HWND; gaFlags: UINT): HWND; stdcall;
  external 'user32.dll' name 'GetAncestor';
function WD_GetClassLongPtrW(h: HWND; nIndex: Integer): ULONG_PTR; stdcall;
  external 'user32.dll' name {$IFDEF WIN64}'GetClassLongPtrW'{$ELSE}'GetClassLongW'{$ENDIF};
function WD_SendMessageTimeoutW(h: HWND; Msg: UINT; wp: WPARAM; lp: LPARAM;
  fuFlags, uTimeout: UINT; lpdwResult: PDWORD_PTR): LRESULT; stdcall;
  external 'user32.dll' name 'SendMessageTimeoutW';
function WD_IsHungAppWindow(h: HWND): BOOL; stdcall;
  external 'user32.dll' name 'IsHungAppWindow';
function WD_AttachThreadInput(idAttach, idAttachTo: DWORD; fAttach: BOOL): BOOL; stdcall;
  external 'user32.dll' name 'AttachThreadInput';
function WD_SetKeyboardState(lpKeyState: PByte): BOOL; stdcall;
  external 'user32.dll' name 'SetKeyboardState';
function WD_VkKeyScanExW(ch: WideChar; dwhkl: HKL): SHORT; stdcall;
  external 'user32.dll' name 'VkKeyScanExW';
function WD_GetKeyboardLayout(idThread: DWORD): HKL; stdcall;
  external 'user32.dll' name 'GetKeyboardLayout';
function WD_MapVirtualKeyW(uCode, uMapType: UINT): UINT; stdcall;
  external 'user32.dll' name 'MapVirtualKeyW';
function WD_GetTitleBarInfo(h: HWND; var pti: TWDTitleBarInfo): BOOL; stdcall;
  external 'user32.dll' name 'GetTitleBarInfo';
function WD_MenuItemFromPoint(h: HWND; hMenu: HMENU; ptScreen: TPoint): Integer; stdcall;
  external 'user32.dll' name 'MenuItemFromPoint';
function WD_GetMenu(h: HWND): HMENU; stdcall;
  external 'user32.dll' name 'GetMenu';
function WD_GetMenuItemCount(hMenu: HMENU): Integer; stdcall;
  external 'user32.dll' name 'GetMenuItemCount';
function WD_GetMenuState(hMenu: HMENU; uId, uFlags: UINT): UINT; stdcall;
  external 'user32.dll' name 'GetMenuState';
function WD_GetScrollBarInfo(h: HWND; idObject: LONG; var psbi: TWDScrollBarInfo): BOOL; stdcall;
  external 'user32.dll' name 'GetScrollBarInfo';
function WD_GetScrollInfo(h: HWND; nBar: Integer; var lpsi: TWDScrollInfo): BOOL; stdcall;
  external 'user32.dll' name 'GetScrollInfo';
function WD_GetWindowInfo(h: HWND; var pwi: TWDWindowInfo): BOOL; stdcall;
  external 'user32.dll' name 'GetWindowInfo';
function WD_GetLastActivePopup(h: HWND): HWND; stdcall;
  external 'user32.dll' name 'GetLastActivePopup';

// kernel32
function WD_CreateProcessW(lpApplicationName: PWideChar; lpCommandLine: PWideChar;
  lpProcessAttributes, lpThreadAttributes: Pointer; bInheritHandles: BOOL;
  dwCreationFlags: DWORD; lpEnvironment: Pointer; lpCurrentDirectory: PWideChar;
  const lpStartupInfo: TWDStartupInfoW;
  var lpProcessInformation: TWDProcessInformation): BOOL; stdcall;
  external 'kernel32.dll' name 'CreateProcessW';
function WD_CreateJobObjectW(lpJobAttributes: Pointer; lpName: PWideChar): THandle; stdcall;
  external 'kernel32.dll' name 'CreateJobObjectW';
function WD_SetInformationJobObject(hJob: THandle; JobObjectInfoClass: Integer;
  lpJobObjectInfo: Pointer; cbJobObjectInfoLength: DWORD): BOOL; stdcall;
  external 'kernel32.dll' name 'SetInformationJobObject';
function WD_QueryInformationJobObject(hJob: THandle; JobObjectInfoClass: Integer;
  lpJobObjectInfo: Pointer; cbJobObjectInfoLength: DWORD;
  lpReturnLength: PDWORD): BOOL; stdcall;
  external 'kernel32.dll' name 'QueryInformationJobObject';
function WD_AssignProcessToJobObject(hJob, hProcess: THandle): BOOL; stdcall;
  external 'kernel32.dll' name 'AssignProcessToJobObject';
function WD_TerminateJobObject(hJob: THandle; uExitCode: UINT): BOOL; stdcall;
  external 'kernel32.dll' name 'TerminateJobObject';
function WD_IsProcessInJob(ProcessHandle, JobHandle: THandle; var Result_: BOOL): BOOL; stdcall;
  external 'kernel32.dll' name 'IsProcessInJob';
function WD_OpenProcess(dwDesiredAccess: DWORD; bInheritHandle: BOOL;
  dwProcessId: DWORD): THandle; stdcall; external 'kernel32.dll' name 'OpenProcess';
function WD_GetProcessTimes(hProcess: THandle; var lpCreationTime, lpExitTime,
  lpKernelTime, lpUserTime: TFileTime): BOOL; stdcall;
  external 'kernel32.dll' name 'GetProcessTimes';

{ Per-monitor DPI awareness for the process and the calling thread (Windows
  10 1703+; falls back to SetProcessDPIAware). Without it the screen capture
  and the injected coordinates are scaled on high-DPI monitors. }
procedure WDSetDpiAware;
procedure WDSetThreadDpiAware;

{ Creation time of a running process; 0 if it doesn't exist (or exited),
  High(QWord) if it exists but can't be queried. Distinguishes a live
  process from a new one that reused the PID. }
function WDProcessCreationTime(APid: DWORD): QWord;

{$ENDIF}

implementation

{$IFDEF WINDOWS}

type
  TSetProcessDpiAwarenessContext = function(value: THandle): BOOL; stdcall;
  TSetThreadDpiAwarenessContext = function(value: THandle): THandle; stdcall;
  TSetProcessDPIAware = function: BOOL; stdcall;

procedure WDSetDpiAware;
var
  U: HMODULE;
  P: TSetProcessDpiAwarenessContext;
  Old: TSetProcessDPIAware;
begin
  U := GetModuleHandle('user32.dll');
  if U = 0 then Exit;
  Pointer(P) := GetProcAddress(U, 'SetProcessDpiAwarenessContext');
  if Assigned(P) then begin
    // fails harmlessly if the manifest (or an earlier call) already set it
    P(WD_DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    Exit;
  end;
  Pointer(Old) := GetProcAddress(U, 'SetProcessDPIAware');
  if Assigned(Old) then Old();
end;

procedure WDSetThreadDpiAware;
var
  U: HMODULE;
  P: TSetThreadDpiAwarenessContext;
begin
  U := GetModuleHandle('user32.dll');
  if U = 0 then Exit;
  Pointer(P) := GetProcAddress(U, 'SetThreadDpiAwarenessContext');
  if Assigned(P) then P(WD_DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
end;

function WDProcessCreationTime(APid: DWORD): QWord;
var
  H: THandle;
  C, E, K, U: TFileTime;
  Code: DWORD;
begin
  Result := 0;
  H := WD_OpenProcess(WD_PROCESS_QUERY_LIMITED_INFORMATION, False, APid);
  if H = 0 then begin
    // exists but we may not open it (other user / protected): treat as alive
    if GetLastError = ERROR_ACCESS_DENIED then Result := High(QWord);
    Exit;
  end;
  try
    if GetExitCodeProcess(H, Code) and (Code <> WD_STILL_ACTIVE) then Exit;
    if WD_GetProcessTimes(H, C, E, K, U) then
      Result := QWord(C.dwHighDateTime) shl 32 or C.dwLowDateTime
    else
      Result := High(QWord);
  finally
    CloseHandle(H);
  end;
end;

{$ENDIF}

end.
