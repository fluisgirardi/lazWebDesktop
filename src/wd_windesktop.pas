unit wd_windesktop;

{ Windows desktop hosts (see wd_backend and docs/WINDOWS_PORT.md).

  TWDWinHostBase - what both Windows backends share:
    - session processes are started with CreateProcessW on the session's
      desktop (STARTUPINFO.lpDesktop; TProcess can't do that), directly (no
      shell: if the command needs one, write "cmd.exe /c ...");
    - every process of a session lives in ONE job object with
      KILL_ON_JOB_CLOSE: Stop terminates the whole tree, and if the server
      dies (crash, Task Manager, debugger stop) Windows closes the job handle
      and kills the session's processes by itself;
    - Stop first posts WM_CLOSE to the session's windows and waits a little,
      then terminates the job;
    - isolation (IsolateEnvironment): environment whitelist with what Windows
      programs need, TEMP/TMP per session, and USERPROFILE/APPDATA/
      LOCALAPPDATA/HOMEDRIVE/HOMEPATH under HomeDir when it is set. Programs
      that ask the shell for known folders (SHGetKnownFolderPath) ignore those
      variables: this is partial isolation, everything runs as the same OS
      user;
    - runtime dir %LOCALAPPDATA%\webdesktop\runtime\<serverpid>-<n> (owner
      file with the server's PID and creation time; CleanupStale removes the
      dirs of servers that no longer exist).

  TWDWinConsoleHost (bkWinConsole) - the real interactive desktop
    (WinSta0\Default): one session only, resolution = the monitors.

  TWDWinHiddenHost (bkWinHiddenDesktop) - one CreateDesktop desktop per
    session ("WinSta0\wd-<pid>-<n>"); the image is composed window by window
    (wd_capture_win), so its size is free (Resize just changes the canvas). }

{$mode objfpc}{$H+}

interface

{$IFDEF WINDOWS}

uses
  Classes, SysUtils, Windows, wd_backend, wd_winapi;

type

  { TWDWinProcess }

  TWDWinProcess = class(TWDSessionProcess)
  private
    FHandle: THandle;
    FPid: DWORD;
  public
    destructor Destroy; override;
    function Running: Boolean; override;
    function ExitCode: Integer; override;
    function ProcessId: Cardinal; override;
    property Handle: THandle read FHandle;
    property Pid: DWORD read FPid;
  end;

  { TWDWinHostBase }

  TWDWinHostBase = class(TWDDesktopHost)
  private
    FJob: THandle;
    FApps: TList;  // TWDWinProcess
    FAppsLock: TRTLCriticalSection;
    FRuntimeDir: String;
    FTempDir: String;
    function PrepareHome: Boolean;
    function BuildEnvironment: TStringList;
    function ActiveJobProcesses: Integer;
    procedure CloseWindowsGracefully(TimeoutMs: Integer);
  protected
    FIndex: Integer;          // unique number of this host in the process
    FSizeLock: TRTLCriticalSection;
    FStarted: Boolean;
    { "WinSta0\Default", "WinSta0\wd-..." }
    function DesktopPath: String; virtual; abstract;
    { Top-level windows of the session's desktop (any process). }
    procedure ListDesktopWindows(AList: TList); virtual; abstract;
    function StartDesktop: Boolean; virtual;
    procedure StopDesktop; virtual;
  public
    constructor Create; override;
    destructor Destroy; override;
    function Start: Boolean; override;
    procedure Stop; override;
    function Running: Boolean; override;
    function DisplayName: String; override;
    function LaunchApp(const ACommandLine: String;
      AExtraEnv: TStrings = nil): TWDSessionProcess; override;
    function AnyAppRunning: Boolean; override;
    procedure CurrentSize(out AWidth, AHeight: Integer); override;
    class function CleanupStale(ALog: TStrings = nil): Integer; override;
    { %LOCALAPPDATA%\webdesktop\runtime\ }
    class function RuntimeBase: String;
    property RuntimeDir: String read FRuntimeDir;
    property Job: THandle read FJob;
  end;

  { TWDWinConsoleHost }

  TWDWinConsoleHost = class(TWDWinHostBase)
  protected
    function DesktopPath: String; override;
    procedure ListDesktopWindows(AList: TList); override;
    function StartDesktop: Boolean; override;
  public
    function SupportsResize: Boolean; override;
    class function MaxInstances: Integer; override;
    procedure CurrentSize(out AWidth, AHeight: Integer); override;
    function CreateFrameSource(ALog: TWDLogProc): TWDFrameSource; override;
  end;

  { TWDWinHiddenHost }

  TWDWinHiddenHost = class(TWDWinHostBase)
  private
    FDesk: HDESK;
    FDeskName: String;
  protected
    function DesktopPath: String; override;
    procedure ListDesktopWindows(AList: TList); override;
    function StartDesktop: Boolean; override;
    procedure StopDesktop; override;
  public
    function Running: Boolean; override;
    function Resize(AWidth, AHeight: Integer): Boolean; override;
    function CreateFrameSource(ALog: TWDLogProc): TWDFrameSource; override;
    property Desk: HDESK read FDesk;
  end;

{ Top-level windows of a desktop, top to bottom (z-order). }
procedure WDListWindows(ADesk: HDESK; AList: TList);

{$ENDIF}

implementation

{$IFDEF WINDOWS}

uses
  wd_utils, wd_capture_win;

const
  { Server variables inherited by the apps in isolated mode. Without
    SystemRoot/windir, Winsock and COM fail in the child. }
  ENV_KEEP: array[0..32] of String = (
    'SystemRoot', 'windir', 'ComSpec', 'PATH', 'PATHEXT', 'SystemDrive',
    'ProgramFiles', 'ProgramFiles(x86)', 'ProgramW6432',
    'CommonProgramFiles', 'CommonProgramFiles(x86)', 'CommonProgramW6432',
    'ProgramData', 'ALLUSERSPROFILE', 'PUBLIC',
    'NUMBER_OF_PROCESSORS', 'PROCESSOR_ARCHITECTURE', 'PROCESSOR_IDENTIFIER',
    'PROCESSOR_LEVEL', 'PROCESSOR_REVISION', 'OS',
    'USERNAME', 'USERDOMAIN', 'USERDOMAIN_ROAMINGPROFILE', 'COMPUTERNAME',
    'LOGONSERVER', 'USERPROFILE', 'APPDATA', 'LOCALAPPDATA', 'HOMEDRIVE',
    'HOMEPATH', 'TZ', 'PSModulePath');

var
  GHostCounter: LongInt = 0;

function OwnCreationTime: QWord;
begin
  Result := WDProcessCreationTime(GetCurrentProcessId);
end;

{ TWDWinProcess }

destructor TWDWinProcess.Destroy;
begin
  if FHandle <> 0 then CloseHandle(FHandle);
  inherited Destroy;
end;

function TWDWinProcess.Running: Boolean;
begin
  Result := (FHandle <> 0) and (WaitForSingleObject(FHandle, 0) = WAIT_TIMEOUT);
end;

function TWDWinProcess.ProcessId: Cardinal;
begin
  Result := FPid;
end;

function TWDWinProcess.ExitCode: Integer;
var
  C: DWORD;
begin
  Result := -1;
  if (FHandle <> 0) and GetExitCodeProcess(FHandle, C) then Result := Integer(C);
end;

{ window enumeration }

function EnumCollect(h: HWND; lp: LPARAM): BOOL; stdcall;
begin
  TList(Pointer(lp)).Add(Pointer(h));
  Result := True;
end;

procedure WDListWindows(ADesk: HDESK; AList: TList);
begin
  AList.Clear;
  if ADesk = 0 then
    WD_EnumWindows(@EnumCollect, LPARAM(Pointer(AList)))
  else
    WD_EnumDesktopWindows(ADesk, @EnumCollect, LPARAM(Pointer(AList)));
end;

{ TWDWinHostBase }

constructor TWDWinHostBase.Create;
begin
  inherited Create;
  FApps := TList.Create;
  InitCriticalSection(FAppsLock);
  InitCriticalSection(FSizeLock);
  FIndex := InterLockedIncrement(GHostCounter);
end;

destructor TWDWinHostBase.Destroy;
begin
  Stop;
  FApps.Free;
  DoneCriticalSection(FAppsLock);
  DoneCriticalSection(FSizeLock);
  inherited Destroy;
end;

class function TWDWinHostBase.RuntimeBase: String;
begin
  Result := SysUtils.GetEnvironmentVariable('LOCALAPPDATA');
  if Result = '' then Result := GetTempDir(False);
  Result := IncludeTrailingPathDelimiter(Result) + 'webdesktop\runtime\';
end;

function TWDWinHostBase.StartDesktop: Boolean;
begin
  Result := True;
end;

procedure TWDWinHostBase.StopDesktop;
begin
end;

function TWDWinHostBase.PrepareHome: Boolean;
begin
  Result := True;
  if FHomeDir = '' then Exit;
  FHomeDir := ExcludeTrailingPathDelimiter(ExpandFileName(FHomeDir));
  if not ForceDirectories(FHomeDir) then begin
    FLastError := 'Could not create the HOME ' + FHomeDir;
    Exit(False);
  end;
  ForceDirectories(FHomeDir + '\AppData\Roaming');
  ForceDirectories(FHomeDir + '\AppData\Local');
end;

function TWDWinHostBase.Start: Boolean;
var
  Lim: TWDJobExtendedLimit;
  SL: TStringList;
begin
  Result := False;
  FLastError := '';
  if FStarted then Exit(True);

  if (FMaxWidth < FWidth) or (FMaxHeight < FHeight) then begin
    FMaxWidth := FWidth;
    FMaxHeight := FHeight;
  end;

  FRuntimeDir := RuntimeBase + Format('%d-%d', [GetCurrentProcessId, FIndex]) + '\';
  if not ForceDirectories(FRuntimeDir) then begin
    FLastError := 'Could not create ' + FRuntimeDir;
    FRuntimeDir := '';
    Exit;
  end;
  SL := TStringList.Create;
  try
    SL.Add(IntToStr(GetCurrentProcessId));
    SL.Add(IntToStr(OwnCreationTime));
    try
      SL.SaveToFile(FRuntimeDir + 'owner');
    except
    end;
  finally
    SL.Free;
  end;
  FTempDir := FRuntimeDir + 'tmp';
  ForceDirectories(FTempDir);

  FJob := WD_CreateJobObjectW(nil, nil);
  if FJob = 0 then begin
    FLastError := 'CreateJobObject failed: ' + SysErrorMessage(GetLastError);
    Stop;
    Exit;
  end;
  Lim := Default(TWDJobExtendedLimit);
  Lim.BasicLimitInformation.LimitFlags := WD_JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
  if not WD_SetInformationJobObject(FJob, WD_JobObjectExtendedLimitInformation,
    @Lim, SizeOf(Lim)) then begin
    FLastError := 'SetInformationJobObject failed: ' + SysErrorMessage(GetLastError);
    Stop;
    Exit;
  end;

  if not PrepareHome or not StartDesktop then begin
    Stop;
    Exit;
  end;
  FStarted := True;
  Result := True;
end;

function TWDWinHostBase.ActiveJobProcesses: Integer;
var
  Acc: TWDJobBasicAccounting;
begin
  Result := 0;
  if FJob = 0 then Exit;
  Acc := Default(TWDJobBasicAccounting);
  if WD_QueryInformationJobObject(FJob, WD_JobObjectBasicAccountingInformation,
    @Acc, SizeOf(Acc), nil) then
    Result := Acc.ActiveProcesses;
end;

procedure TWDWinHostBase.CloseWindowsGracefully(TimeoutMs: Integer);
var
  L: TList;
  i, Waited: Integer;
  Pid, LastPid: DWORD;
  HP: THandle;
  InJob, LastInJob: BOOL;
  H: HWND;
  Posted: Boolean;
begin
  if (FJob = 0) or (ActiveJobProcesses = 0) then Exit;
  L := TList.Create;
  try
    ListDesktopWindows(L);
    LastPid := 0;
    LastInJob := False;
    Posted := False;
    for i := 0 to L.Count - 1 do begin
      H := HWND(L[i]);
      if not IsWindowVisible(H) then Continue;
      Pid := 0;
      GetWindowThreadProcessId(H, @Pid);
      if Pid = 0 then Continue;
      if Pid <> LastPid then begin
        LastPid := Pid;
        LastInJob := False;
        HP := WD_OpenProcess(WD_PROCESS_QUERY_LIMITED_INFORMATION, False, Pid);
        if HP <> 0 then begin
          InJob := False;
          if WD_IsProcessInJob(HP, FJob, InJob) then LastInJob := InJob;
          CloseHandle(HP);
        end;
      end;
      if LastInJob then begin
        PostMessage(H, WM_CLOSE, 0, 0);
        Posted := True;
      end;
    end;
  finally
    L.Free;
  end;
  if not Posted then Exit;
  Waited := 0;
  while (Waited < TimeoutMs) and (ActiveJobProcesses > 0) do begin
    Sleep(50);
    Inc(Waited, 50);
  end;
end;

procedure TWDWinHostBase.Stop;
var
  i: Integer;
  P: TWDWinProcess;
begin
  // 1) ask nicely, 2) kill the whole job (every process the apps started)
  CloseWindowsGracefully(2000);
  if FJob <> 0 then begin
    WD_TerminateJobObject(FJob, 1);
    EnterCriticalSection(FAppsLock);
    try
      for i := 0 to FApps.Count - 1 do begin
        P := TWDWinProcess(FApps[i]);
        if P.Handle <> 0 then WaitForSingleObject(P.Handle, 2000);
      end;
    finally
      LeaveCriticalSection(FAppsLock);
    end;
    CloseHandle(FJob);
    FJob := 0;
  end;
  EnterCriticalSection(FAppsLock);
  try
    for i := FApps.Count - 1 downto 0 do
      TWDWinProcess(FApps[i]).Free;
    FApps.Clear;
  finally
    LeaveCriticalSection(FAppsLock);
  end;
  StopDesktop;
  FStarted := False;
  if FRuntimeDir <> '' then begin
    RemoveTree(FRuntimeDir);
    FRuntimeDir := '';
  end;
end;

function TWDWinHostBase.Running: Boolean;
begin
  Result := FStarted;
end;

function TWDWinHostBase.DisplayName: String;
begin
  Result := DesktopPath;
end;

procedure TWDWinHostBase.CurrentSize(out AWidth, AHeight: Integer);
begin
  EnterCriticalSection(FSizeLock);
  try
    AWidth := FWidth;
    AHeight := FHeight;
  finally
    LeaveCriticalSection(FSizeLock);
  end;
end;

function TWDWinHostBase.BuildEnvironment: TStringList;
var
  i, k: Integer;
  S, N: String;
  W, H: Integer;
begin
  Result := TStringList.Create;
  Result.CaseSensitive := False;  // Windows variable names
  for i := 1 to GetEnvironmentVariableCount do begin
    S := GetEnvironmentString(i);
    if not FIsolate then begin
      Result.Add(S);
      Continue;
    end;
    N := Copy(S, 1, Pos('=', S) - 1);
    for k := 0 to High(ENV_KEEP) do
      if SameText(N, ENV_KEEP[k]) then begin
        Result.Add(S);
        Break;
      end;
  end;
  if FIsolate and (FTempDir <> '') then begin
    Result.Values['TEMP'] := FTempDir;
    Result.Values['TMP'] := FTempDir;
  end;
  if FHomeDir <> '' then begin
    Result.Values['USERPROFILE'] := FHomeDir;
    Result.Values['APPDATA'] := FHomeDir + '\AppData\Roaming';
    Result.Values['LOCALAPPDATA'] := FHomeDir + '\AppData\Local';
    Result.Values['HOME'] := FHomeDir;
    N := ExtractFileDrive(FHomeDir);
    if (Length(N) = 2) and (N[2] = ':') then begin
      Result.Values['HOMEDRIVE'] := N;
      Result.Values['HOMEPATH'] := Copy(FHomeDir, 3, MaxInt);
    end;
  end;
  CurrentSize(W, H);
  Result.Values['WEBDESKTOP_DESKTOP'] := DesktopPath;
  Result.Values['WEBDESKTOP_WIDTH'] := IntToStr(W);
  Result.Values['WEBDESKTOP_HEIGHT'] := IntToStr(H);
  for i := 0 to FExtraEnv.Count - 1 do
    Result.Values[FExtraEnv.Names[i]] := FExtraEnv.ValueFromIndex[i];
end;

function EnvBlock(Env: TStringList): UnicodeString;
var
  i: Integer;
begin
  // sorted (case-insensitively, as Windows keeps it), each "N=V" #0, then #0
  Env.Sort;
  Result := '';
  for i := 0 to Env.Count - 1 do
    if Env[i] <> '' then
      Result := Result + UnicodeString(Env[i]) + #0;
  Result := Result + #0;
end;

function TWDWinHostBase.LaunchApp(const ACommandLine: String;
  AExtraEnv: TStrings): TWDSessionProcess;
var
  Env: TStringList;
  Block, Cmd, Desk, Dir: UnicodeString;
  SI: TWDStartupInfoW;
  PI: TWDProcessInformation;
  i: Integer;
  WP: TWDWinProcess;
  Flags: DWORD;
  PDir: PWideChar;
  AssignErr: String;
begin
  Result := nil;
  if not Running or (Trim(ACommandLine) = '') then Exit;
  Env := BuildEnvironment;
  try
    if Assigned(AExtraEnv) then
      for i := 0 to AExtraEnv.Count - 1 do
        Env.Values[AExtraEnv.Names[i]] := AExtraEnv.ValueFromIndex[i];
    Block := EnvBlock(Env);
  finally
    Env.Free;
  end;

  Cmd := UnicodeString(ACommandLine);
  UniqueString(Cmd);  // CreateProcessW may write to the command line buffer
  Desk := UnicodeString(DesktopPath);
  PDir := nil;
  if (FHomeDir <> '') and DirectoryExists(FHomeDir) then begin
    Dir := UnicodeString(FHomeDir);
    PDir := PWideChar(Dir);
  end;

  SI := Default(TWDStartupInfoW);
  SI.cb := SizeOf(SI);
  SI.lpDesktop := PWideChar(Desk);
  SI.dwFlags := WD_STARTF_USESHOWWINDOW;
  SI.wShowWindow := SW_SHOWNORMAL;
  PI := Default(TWDProcessInformation);
  // new console: otherwise console programs would share the server's
  Flags := WD_CREATE_SUSPENDED or WD_CREATE_UNICODE_ENVIRONMENT or
    WD_CREATE_NEW_PROCESS_GROUP or WD_CREATE_NEW_CONSOLE;
  if not WD_CreateProcessW(nil, PWideChar(Cmd), nil, nil, False, Flags,
    PWideChar(Block), PDir, SI, PI) then begin
    FLastError := 'Could not run "' + ACommandLine + '": ' +
      SysErrorMessage(GetLastError);
    Exit;
  end;
  AssignErr := '';
  if not WD_AssignProcessToJobObject(FJob, PI.hProcess) then
    AssignErr := SysErrorMessage(GetLastError);
  ResumeThread(PI.hThread);
  CloseHandle(PI.hThread);
  if AssignErr <> '' then
    // still usable, but Stop/crash won't take its children along
    FLastError := 'AssignProcessToJobObject failed: ' + AssignErr;

  WP := TWDWinProcess.Create;
  WP.FHandle := PI.hProcess;
  WP.FPid := PI.dwProcessId;
  EnterCriticalSection(FAppsLock);
  try
    FApps.Add(WP);
  finally
    LeaveCriticalSection(FAppsLock);
  end;
  Result := WP;
end;

function TWDWinHostBase.AnyAppRunning: Boolean;
var
  i: Integer;
begin
  Result := False;
  EnterCriticalSection(FAppsLock);
  try
    for i := 0 to FApps.Count - 1 do
      if TWDWinProcess(FApps[i]).Running then Exit(True);
  finally
    LeaveCriticalSection(FAppsLock);
  end;
end;

class function TWDWinHostBase.CleanupStale(ALog: TStrings): Integer;
var
  Base, Dir: String;
  SR: TSearchRec;
  SL: TStringList;
  OwnerPid: DWORD;
  OwnerTime, Now_: QWord;
begin
  // The processes of a dead server were killed by Windows (job object with
  // KILL_ON_JOB_CLOSE) and its hidden desktops went away with them; only the
  // runtime dirs are left.
  Result := 0;
  Base := RuntimeBase;
  if FindFirst(Base + '*', faDirectory, SR) <> 0 then Exit;
  SL := TStringList.Create;
  try
    repeat
      if (SR.Name = '.') or (SR.Name = '..') or (SR.Attr and faDirectory = 0) then
        Continue;
      Dir := Base + SR.Name + '\';
      OwnerPid := StrToIntDef(Copy(SR.Name, 1, Pos('-', SR.Name) - 1), 0);
      OwnerTime := 0;
      SL.Clear;
      try
        SL.LoadFromFile(Dir + 'owner');
        if SL.Count >= 2 then begin
          OwnerPid := StrToIntDef(SL[0], OwnerPid);
          OwnerTime := StrToQWordDef(SL[1], 0);
        end;
      except
      end;
      if OwnerPid = 0 then Continue;
      if OwnerPid = GetCurrentProcessId then Continue;
      Now_ := WDProcessCreationTime(OwnerPid);
      if Now_ = High(QWord) then Continue;            // alive, can't inspect
      if (Now_ <> 0) and ((OwnerTime = 0) or (Now_ = OwnerTime)) then
        Continue;                                     // owner still alive
      RemoveTree(Dir);
      Inc(Result);
      if Assigned(ALog) then
        ALog.Add(Format('Sessao orfa limpa: %s do processo %d', [SR.Name, OwnerPid]));
    until FindNext(SR) <> 0;
  finally
    SysUtils.FindClose(SR);
    SL.Free;
  end;
end;

{ TWDWinConsoleHost }

function TWDWinConsoleHost.DesktopPath: String;
begin
  Result := 'WinSta0\Default';
end;

procedure TWDWinConsoleHost.ListDesktopWindows(AList: TList);
begin
  WDListWindows(0, AList);
end;

function TWDWinConsoleHost.StartDesktop: Boolean;
var
  W, H: Integer;
begin
  WDSetDpiAware;
  CurrentSize(W, H);
  Result := True;
end;

function TWDWinConsoleHost.SupportsResize: Boolean;
begin
  Result := False;
end;

class function TWDWinConsoleHost.MaxInstances: Integer;
begin
  Result := 1;
end;

procedure TWDWinConsoleHost.CurrentSize(out AWidth, AHeight: Integer);
begin
  // the whole virtual screen (all monitors)
  AWidth := GetSystemMetrics(SM_CXVIRTUALSCREEN);
  AHeight := GetSystemMetrics(SM_CYVIRTUALSCREEN);
  if (AWidth <= 0) or (AHeight <= 0) then begin
    AWidth := GetSystemMetrics(SM_CXSCREEN);
    AHeight := GetSystemMetrics(SM_CYSCREEN);
  end;
  EnterCriticalSection(FSizeLock);
  FWidth := AWidth;
  FHeight := AHeight;
  LeaveCriticalSection(FSizeLock);
end;

function TWDWinConsoleHost.CreateFrameSource(ALog: TWDLogProc): TWDFrameSource;
begin
  Result := TWDWinConsoleSource.Create(Self, ALog);
end;

{ TWDWinHiddenHost }

function TWDWinHiddenHost.DesktopPath: String;
begin
  Result := 'WinSta0\' + FDeskName;
end;

procedure TWDWinHiddenHost.ListDesktopWindows(AList: TList);
begin
  if FDesk <> 0 then WDListWindows(FDesk, AList) else AList.Clear;
end;

function TWDWinHiddenHost.StartDesktop: Boolean;
begin
  Result := False;
  FDeskName := Format('wd-%d-%d', [GetCurrentProcessId, FIndex]);
  FDesk := WD_CreateDesktopW(PWideChar(UnicodeString(FDeskName)), nil, nil, 0,
    WD_DESKTOP_ALL, nil);
  if FDesk = 0 then begin
    FLastError := 'CreateDesktop failed: ' + SysErrorMessage(GetLastError);
    Exit;
  end;
  Result := True;
end;

procedure TWDWinHiddenHost.StopDesktop;
begin
  // the desktop object disappears once no handle/thread/process uses it
  if FDesk <> 0 then begin
    WD_CloseDesktop(FDesk);
    FDesk := 0;
  end;
end;

function TWDWinHiddenHost.Running: Boolean;
begin
  Result := FStarted and (FDesk <> 0);
end;

function TWDWinHiddenHost.Resize(AWidth, AHeight: Integer): Boolean;
var
  MW, MH: Integer;
begin
  MW := FMaxWidth;
  MH := FMaxHeight;
  if MW <= 0 then MW := FWidth;
  if MH <= 0 then MH := FHeight;
  if (AWidth < 1) or (AHeight < 1) or (AWidth > MW) or (AHeight > MH) then begin
    FLastError := Format('Size %dx%d outside the limit %dx%d', [AWidth, AHeight, MW, MH]);
    Exit(False);
  end;
  // just the compositor's canvas: the capture thread picks it up
  EnterCriticalSection(FSizeLock);
  try
    FWidth := AWidth;
    FHeight := AHeight;
  finally
    LeaveCriticalSection(FSizeLock);
  end;
  Result := True;
end;

function TWDWinHiddenHost.CreateFrameSource(ALog: TWDLogProc): TWDFrameSource;
begin
  Result := TWDWinHiddenSource.Create(Self, ALog);
end;

{$ENDIF}

end.
