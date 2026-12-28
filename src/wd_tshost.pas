unit wd_tshost;

{ Terminal Services backend (bkWinTerminalServices), see wd_backend and
  docs/WINDOWS_PORT.md (M5).

  Each web session is a REAL Windows session (Remote Desktop Services):
  the server logs the user on over RDP with an RDP client embedded in this
  process (wd_rdpclient, the mstscax ActiveX control) and streams what that
  client shows. Everything a normal RDP session has works: own desktop,
  explorer, DWM, clipboard, the user's real profile and permissions (the
  session runs as the user's Windows account, not as the server's).

  - Credentials: SystemUser/SystemDomain/SystemPassword of the host (filled
    from TWDAuthInfo, e.g. by TWDWindowsAuthenticator). The password is
    handed to the RDP control and wiped.
  - Server: RdpServer (default 127.0.0.2 = this machine; 127.0.0.1 is
    refused by the RDP client as "the console"), RdpPort.
  - Session programs (SessionCommand, LaunchApp): Windows Server without the
    RD Session Host role ignores the client's initial program, so they are
    started through the Task Scheduler with the user's interactive token
    (they open inside the user's RDP session, like a logon task). Needs the
    server to run elevated (Administrator) and a local RdpServer. The
    process is then found in the session (by name, new PID) and watched:
    when the SessionCommand exits the web session ends (logout), as on the
    other backends. Limits: WEBDESKTOP_* variables, IsolateEnvironment and
    HomeDir don't apply (real Windows profile); the desktop shell
    (explorer) runs too. Without SessionCommand the main "process" is the
    RDP connection itself: signing out of Windows ends the web session.
  - Stop: the Windows session is logged off (RdpLogoffOnClose, default) or
    just disconnected (it can be resumed by the next login of that user).
  - Stale cleanup: a state file per session (owner PID + creation time +
    Windows session id + user) lets CleanupStale log off sessions left by a
    server that died.
  - One Windows session per Windows account: two web sessions of the same
    account share (take over) the same Windows session. Without the RDSH
    role Windows allows 2 simultaneous remote sessions.

  Input: keys go as scan codes (the RDP client sends scan codes; the remote
  session translates them with the keyboard layout the client announced =
  the server's). Characters are mapped with VkKeyScanEx in that layout and
  Shift/AltGr are pressed/released around the key when the character needs
  it; characters that layout can't type are dropped (the control has no
  Unicode input). See wd_rdpclient for how modifiers reach the control. }

{$mode objfpc}{$H+}

interface

{$IFDEF WINDOWS}

uses
  Classes, SysUtils, Windows, wd_backend, wd_rdpclient;

type
  TWDTSHost = class;

  { The RDP connection seen as a process: running while connected. }
  TWDTSConnProcess = class(TWDSessionProcess)
  private
    FHost: TWDTSHost;
  public
    function Running: Boolean; override;
    function ExitCode: Integer; override;
  end;

  { A program started inside the Windows session (Task Scheduler). }
  TWDTSProcess = class(TWDSessionProcess)
  private
    FHost: TWDTSHost;
    FHandle: THandle;   // 0 = not found: follows the connection
    FPid: DWORD;
  public
    destructor Destroy; override;
    function Running: Boolean; override;
    function ExitCode: Integer; override;
    function ProcessId: Cardinal; override;
    property Pid: DWORD read FPid;
  end;

  { TWDTSHost }

  TWDTSHost = class(TWDDesktopHost)
  private
    FClient: TWDRdpClient;
    FServer: String;
    FPort: Integer;
    FLogoff: Boolean;
    FWtsId: DWORD;
    FHaveWts: Boolean;
    FIndex: Integer;
    FStateFile: String;
    FConn: TWDTSConnProcess;
    FMain: TWDSessionProcess;
    FApps: TList;  // TWDTSProcess
    FAppsLock: TRTLCriticalSection;
    FTaskSeq: Integer;
    procedure ClientLog(const Msg: String);
    function IsLocalServer: Boolean;
    function AccountName: String;
    function FindWtsSession: Boolean;
    procedure WriteStateFile;
  public
    constructor Create; override;
    destructor Destroy; override;
    procedure ApplyOptions(const AOptions: TWDHostOptions); override;
    function Start: Boolean; override;
    procedure Stop; override;
    function Running: Boolean; override;
    function DisplayName: String; override;
    function LaunchApp(const ACommandLine: String;
      AExtraEnv: TStrings = nil): TWDSessionProcess; override;
    function AnyAppRunning: Boolean; override;
    function MainProcess: TWDSessionProcess; override;
    function Resize(AWidth, AHeight: Integer): Boolean; override;
    procedure CurrentSize(out AWidth, AHeight: Integer); override;
    function CreateFrameSource(ALog: TWDLogProc): TWDFrameSource; override;
    class function CleanupStale(ALog: TStrings = nil): Integer; override;
    { %LOCALAPPDATA%\webdesktop\rdp\ }
    class function StateBase: String;
    property Client: TWDRdpClient read FClient;
    { Windows session id (valid when HasWtsSession). }
    property WtsSessionId: DWORD read FWtsId;
    property HasWtsSession: Boolean read FHaveWts;
  end;

{$ENDIF}

implementation

{$IFDEF WINDOWS}

uses
  Math, StrUtils, Process, wd_winapi, wd_simd, wd_capture_win;

const
  WTS_CURRENT_SERVER_HANDLE = 0;
  WTSUserName = 5;
  WTSDomainName = 7;
  WTSActive = 0;
  WTSDisconnected = 4;
  TH32CS_SNAPPROCESS = $00000002;
  SYNCHRONIZE_ = $00100000;
  MAPVK_VK_TO_VSC_EX = 4;
  MIN_RDP_SIZE = 200;
  MAX_RDP_SIZE = 8192;

type
  TWTSSessionInfoW = record
    SessionId: DWORD;
    pWinStationName: PWideChar;
    State: DWORD;
  end;
  PWTSSessionInfoW = ^TWTSSessionInfoW;

  TWDProcessEntry32W = record
    dwSize: DWORD;
    cntUsage: DWORD;
    th32ProcessID: DWORD;
    th32DefaultHeapID: ULONG_PTR;
    th32ModuleID: DWORD;
    cntThreads: DWORD;
    th32ParentProcessID: DWORD;
    pcPriClassBase: LONG;
    dwFlags: DWORD;
    szExeFile: array[0..MAX_PATH - 1] of WideChar;
  end;

function WTSEnumerateSessionsW(hServer: THandle; Reserved, Version: DWORD;
  var ppSessionInfo: PWTSSessionInfoW; var pCount: DWORD): BOOL; stdcall;
  external 'wtsapi32.dll';
function WTSQuerySessionInformationW(hServer: THandle; SessionId: DWORD;
  WTSInfoClass: Integer; var ppBuffer: PWideChar; var pBytesReturned: DWORD): BOOL;
  stdcall; external 'wtsapi32.dll';
procedure WTSFreeMemory(pMemory: Pointer); stdcall; external 'wtsapi32.dll';
function WTSLogoffSession(hServer: THandle; SessionId: DWORD; bWait: BOOL): BOOL;
  stdcall; external 'wtsapi32.dll';
function WD_CreateToolhelp32Snapshot(dwFlags, th32ProcessID: DWORD): THandle; stdcall;
  external 'kernel32.dll' name 'CreateToolhelp32Snapshot';
function WD_Process32FirstW(hSnapshot: THandle; var lppe: TWDProcessEntry32W): BOOL; stdcall;
  external 'kernel32.dll' name 'Process32FirstW';
function WD_Process32NextW(hSnapshot: THandle; var lppe: TWDProcessEntry32W): BOOL; stdcall;
  external 'kernel32.dll' name 'Process32NextW';
function WD_ProcessIdToSessionId(dwProcessId: DWORD; var pSessionId: DWORD): BOOL; stdcall;
  external 'kernel32.dll' name 'ProcessIdToSessionId';
function WD_MapVirtualKeyExW(uCode, uMapType: UINT; dwhkl: HKL): UINT; stdcall;
  external 'user32.dll' name 'MapVirtualKeyExW';
function WD_SearchPathW(lpPath, lpFileName, lpExtension: PWideChar; nBufferLength: DWORD;
  lpBuffer: PWideChar; lpFilePart: Pointer): DWORD; stdcall;
  external 'kernel32.dll' name 'SearchPathW';

var
  GHostCounter: LongInt = 0;

{ ---------- WTS helpers ---------- }

function WtsQueryString(AId: DWORD; AClass: Integer): String;
var
  P: PWideChar;
  N: DWORD;
begin
  Result := '';
  P := nil;
  N := 0;
  if WTSQuerySessionInformationW(WTS_CURRENT_SERVER_HANDLE, AId, AClass, P, N) then begin
    if P <> nil then Result := String(UnicodeString(P));
    WTSFreeMemory(P);
  end;
end;

{ Windows session of AUser (any domain when ADomain = ''), preferring an
  active RDP session. }
function WtsFindUserSession(const AUser, ADomain: String; out AId: DWORD;
  out AState: DWORD): Boolean;
var
  Info, P: PWTSSessionInfoW;
  Count, i: DWORD;
  Station: String;
  Best: Integer;
  Score: Integer;
begin
  Result := False;
  AId := 0;
  AState := 0;
  Info := nil;
  Count := 0;
  if not WTSEnumerateSessionsW(WTS_CURRENT_SERVER_HANDLE, 0, 1, Info, Count) then Exit;
  try
    Best := -1;
    P := Info;
    for i := 1 to Count do begin
      if SameText(WtsQueryString(P^.SessionId, WTSUserName), AUser) and
         ((ADomain = '') or SameText(WtsQueryString(P^.SessionId, WTSDomainName), ADomain)) then begin
        Station := String(UnicodeString(P^.pWinStationName));
        Score := 0;
        if P^.State = WTSActive then Inc(Score, 2);
        if Pos('RDP-TCP#', UpperCase(Station)) = 1 then Inc(Score, 1);
        if Score > Best then begin
          Best := Score;
          AId := P^.SessionId;
          AState := P^.State;
          Result := True;
        end;
      end;
      Inc(P);
    end;
  finally
    WTSFreeMemory(Info);
  end;
end;

function WtsSessionUser(AId: DWORD; out AState: DWORD): String;
var
  Info, P: PWTSSessionInfoW;
  Count, i: DWORD;
begin
  Result := '';
  AState := High(DWORD);
  Info := nil;
  Count := 0;
  if not WTSEnumerateSessionsW(WTS_CURRENT_SERVER_HANDLE, 0, 1, Info, Count) then Exit;
  try
    P := Info;
    for i := 1 to Count do begin
      if P^.SessionId = AId then begin
        AState := P^.State;
        Result := WtsQueryString(AId, WTSUserName);
        Exit;
      end;
      Inc(P);
    end;
  finally
    WTSFreeMemory(Info);
  end;
end;

{ ---------- process helpers ---------- }

{ PIDs of processes named AExe (lower case, with extension) in session ASid. }
procedure ListSessionProcesses(const AExe: String; ASid: DWORD; AList: TList);
var
  Snap: THandle;
  E: TWDProcessEntry32W;
  S: DWORD;
begin
  AList.Clear;
  Snap := WD_CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if Snap = INVALID_HANDLE_VALUE then Exit;
  try
    E := Default(TWDProcessEntry32W);
    E.dwSize := SizeOf(E);
    if WD_Process32FirstW(Snap, E) then
      repeat
        if LowerCase(String(UnicodeString(PWideChar(@E.szExeFile[0])))) = AExe then begin
          S := High(DWORD);
          if WD_ProcessIdToSessionId(E.th32ProcessID, S) and (S = ASid) then
            AList.Add(Pointer(PtrUInt(E.th32ProcessID)));
        end;
      until not WD_Process32NextW(Snap, E);
  finally
    CloseHandle(Snap);
  end;
end;

{ "prog args", "\"C:\Program Files\x.exe\" args" -> program + arguments }
procedure SplitCommandLine(const ACmd: String; out AExe, AArgs: String);
var
  S: String;
  i: Integer;
begin
  S := Trim(ACmd);
  AExe := '';
  AArgs := '';
  if S = '' then Exit;
  if S[1] = '"' then begin
    i := PosEx('"', S, 2);
    if i = 0 then i := Length(S) + 1;
    AExe := Copy(S, 2, i - 2);
    AArgs := Trim(Copy(S, i + 1, MaxInt));
  end else begin
    i := Pos(' ', S);
    if i = 0 then i := Length(S) + 1;
    AExe := Copy(S, 1, i - 1);
    AArgs := Trim(Copy(S, i + 1, MaxInt));
  end;
end;

function ResolveExe(const AExe: String): String;
var
  Buf: array[0..MAX_PATH] of WideChar;
  N: DWORD;
begin
  Result := AExe;
  if (Pos('\', AExe) > 0) or (Pos('/', AExe) > 0) then Exit;
  N := WD_SearchPathW(nil, PWideChar(UnicodeString(AExe)), '.exe', Length(Buf), @Buf[0], nil);
  if (N > 0) and (N < Length(Buf)) then Result := String(UnicodeString(PWideChar(@Buf[0])));
end;

{ ---------- TWDTSConnProcess ---------- }

function TWDTSConnProcess.Running: Boolean;
begin
  Result := FHost.Running;
end;

function TWDTSConnProcess.ExitCode: Integer;
begin
  if FHost.FClient <> nil then Result := FHost.FClient.DisconnectReason
  else Result := 0;
end;

{ ---------- TWDTSProcess ---------- }

destructor TWDTSProcess.Destroy;
begin
  if FHandle <> 0 then CloseHandle(FHandle);
  inherited Destroy;
end;

function TWDTSProcess.Running: Boolean;
begin
  if FHandle = 0 then Result := FHost.Running
  else Result := WaitForSingleObject(FHandle, 0) = WAIT_TIMEOUT;
end;

function TWDTSProcess.ProcessId: Cardinal;
begin
  Result := FPid;
end;

function TWDTSProcess.ExitCode: Integer;
var
  C: DWORD;
begin
  Result := -1;
  if (FHandle <> 0) and GetExitCodeProcess(FHandle, C) then Result := Integer(C);
end;

{ ---------- TWDTSHost ---------- }

constructor TWDTSHost.Create;
begin
  inherited Create;
  FIsolate := False;
  FServer := '127.0.0.2';
  FLogoff := True;
  FApps := TList.Create;
  InitCriticalSection(FAppsLock);
  FIndex := InterLockedIncrement(GHostCounter);
end;

destructor TWDTSHost.Destroy;
begin
  Stop;
  FApps.Free;
  DoneCriticalSection(FAppsLock);
  inherited Destroy;
end;

procedure TWDTSHost.ApplyOptions(const AOptions: TWDHostOptions);
begin
  if AOptions.RdpServer <> '' then FServer := AOptions.RdpServer;
  FPort := AOptions.RdpPort;
  FLogoff := AOptions.RdpLogoffOnClose;
end;

class function TWDTSHost.StateBase: String;
begin
  Result := SysUtils.GetEnvironmentVariable('LOCALAPPDATA');
  if Result = '' then Result := GetTempDir(False);
  Result := IncludeTrailingPathDelimiter(Result) + 'webdesktop\rdp\';
end;

procedure TWDTSHost.ClientLog(const Msg: String);
begin
  Log(Msg);
end;

function TWDTSHost.IsLocalServer: Boolean;
var
  S: String;
begin
  S := LowerCase(Trim(FServer));
  Result := (Copy(S, 1, 4) = '127.') or (S = 'localhost') or (S = '::1') or
    SameText(S, SysUtils.GetEnvironmentVariable('COMPUTERNAME'));
end;

function TWDTSHost.AccountName: String;
begin
  if (FSystemDomain = '') or (FSystemDomain = '.') or
     SameText(FSystemDomain, SysUtils.GetEnvironmentVariable('COMPUTERNAME')) then
    Result := FSystemUser
  else
    Result := FSystemDomain + '\' + FSystemUser;
end;

function TWDTSHost.FindWtsSession: Boolean;
var
  i: Integer;
  St: DWORD;
  Dom: String;
begin
  Result := False;
  if not IsLocalServer then Exit;
  Dom := FSystemDomain;
  if Dom = '.' then Dom := '';
  for i := 1 to 30 do begin
    if WtsFindUserSession(FSystemUser, Dom, FWtsId, St) and (St = WTSActive) then
      Exit(True);
    Sleep(100);
  end;
  Result := WtsFindUserSession(FSystemUser, Dom, FWtsId, St);
end;

procedure TWDTSHost.WriteStateFile;
var
  SL: TStringList;
begin
  if not FHaveWts then Exit;
  if not ForceDirectories(StateBase) then Exit;
  FStateFile := StateBase + Format('%d-%d.session', [GetCurrentProcessId, FIndex]);
  SL := TStringList.Create;
  try
    SL.Add(IntToStr(GetCurrentProcessId));
    SL.Add(IntToStr(WDProcessCreationTime(GetCurrentProcessId)));
    SL.Add(IntToStr(FWtsId));
    SL.Add(FSystemUser);
    try
      SL.SaveToFile(FStateFile);
    except
      FStateFile := '';
    end;
  finally
    SL.Free;
  end;
end;

function TWDTSHost.Start: Boolean;
var
  W, H: Integer;
begin
  Result := False;
  FLastError := '';
  if FClient <> nil then Exit(Running);
  if FSystemUser = '' then begin
    FLastError := 'The win-ts backend needs the user''s Windows credentials ' +
      '(SystemUser/SystemPassword, e.g. TWDWindowsAuthenticator)';
    Exit;
  end;
  W := EnsureRange(FWidth and not 1, MIN_RDP_SIZE, MAX_RDP_SIZE);
  H := EnsureRange(FHeight, MIN_RDP_SIZE, MAX_RDP_SIZE);
  FWidth := W;
  FHeight := H;

  FClient := TWDRdpClient.Create(@ClientLog);
  FClient.Server := FServer;
  FClient.Port := FPort;
  FClient.Domain := FSystemDomain;
  FClient.UserName := FSystemUser;
  FClient.Password := FSystemPassword;
  WDWipeString(FSystemPassword);
  if not FClient.Connect(W, H) then begin
    FLastError := FClient.LastError;
    FreeAndNil(FClient);
    Exit;
  end;
  FHaveWts := FindWtsSession;
  WriteStateFile;
  FConn := TWDTSConnProcess.Create;
  FConn.FHost := Self;
  if FSessionCommand <> '' then begin
    FMain := LaunchApp(FSessionCommand);
    if FMain = nil then begin
      Stop;
      Exit;
    end;
  end else
    FMain := FConn;
  Result := True;
end;

procedure TWDTSHost.Stop;
var
  i: Integer;
begin
  if FHaveWts and FLogoff and (FClient <> nil) then
    WTSLogoffSession(WTS_CURRENT_SERVER_HANDLE, FWtsId, False);
  if FClient <> nil then begin
    FClient.Disconnect;
    FreeAndNil(FClient);
  end;
  FMain := nil;
  EnterCriticalSection(FAppsLock);
  try
    for i := FApps.Count - 1 downto 0 do
      TWDTSProcess(FApps[i]).Free;
    FApps.Clear;
  finally
    LeaveCriticalSection(FAppsLock);
  end;
  FreeAndNil(FConn);
  FHaveWts := False;
  if FStateFile <> '' then begin
    SysUtils.DeleteFile(FStateFile);
    FStateFile := '';
  end;
end;

function TWDTSHost.Running: Boolean;
begin
  Result := (FClient <> nil) and FClient.Connected;
end;

function TWDTSHost.DisplayName: String;
begin
  Result := 'rdp://' + FServer + '/' + AccountName;
  if FHaveWts then Result := Result + Format(' (session %d)', [FWtsId]);
end;

function XmlEscape(const S: String): String;
var
  i: Integer;
begin
  Result := '';
  for i := 1 to Length(S) do
    case S[i] of
      '&': Result := Result + '&amp;';
      '<': Result := Result + '&lt;';
      '>': Result := Result + '&gt;';
      '"': Result := Result + '&quot;';
    else
      Result := Result + S[i];
    end;
end;

{ Runs schtasks.exe with AArgs (hidden), waits; False + AOut on failure. }
function RunSchTasks(const AArgs: array of String; out AOut: String): Boolean;
var
  P: TProcess;
  i: Integer;
  SL: TStringList;
begin
  AOut := '';
  P := TProcess.Create(nil);
  SL := TStringList.Create;
  try
    P.Executable := 'schtasks.exe';
    for i := 0 to High(AArgs) do P.Parameters.Add(AArgs[i]);
    P.Options := [poUsePipes, poStderrToOutPut, poNoConsole, poWaitOnExit];
    P.ShowWindow := swoHIDE;
    try
      P.Execute;
      SL.LoadFromStream(P.Output);
      AOut := Trim(SL.Text);
      Result := P.ExitCode = 0;
    except
      on E: Exception do begin
        AOut := E.Message;
        Result := False;
      end;
    end;
  finally
    SL.Free;
    P.Free;
  end;
end;

function TWDTSHost.LaunchApp(const ACommandLine: String;
  AExtraEnv: TStrings): TWDSessionProcess;
var
  Exe, Args, ExeName, TaskName, Account, XmlFile, Xml, Outp: String;
  Before, After: TList;
  i, Tries: Integer;
  Pid: DWORD;
  P: TWDTSProcess;
  FS: TFileStream;
  W: UnicodeString;
  Bom: Word;
begin
  Result := nil;
  FLastError := '';
  if not Running then begin
    FLastError := 'RDP session not connected';
    Exit;
  end;
  if not FHaveWts then begin
    FLastError := 'Programs can only be started with a local RdpServer ' +
      '(Windows session not found)';
    Exit;
  end;
  SplitCommandLine(ACommandLine, Exe, Args);
  if Exe = '' then begin
    FLastError := 'Empty command';
    Exit;
  end;
  Exe := ResolveExe(Exe);
  ExeName := LowerCase(ExtractFileName(Exe));
  if ExtractFileExt(ExeName) = '' then ExeName := ExeName + '.exe';
  Account := FSystemDomain;
  if (Account = '') or (Account = '.') then
    Account := SysUtils.GetEnvironmentVariable('COMPUTERNAME');
  Account := Account + '\' + FSystemUser;
  TaskName := Format('WebDesktop-%d-%d-%d', [GetCurrentProcessId, FIndex,
    InterLockedIncrement(FTaskSeq)]);

  // A task with the user's interactive token runs inside the user's
  // logged-on session (registering it for another user needs administrator
  // rights). Registered with schtasks.exe, not the Task Scheduler COM API:
  // measured, inside this process (with a live RDP connection) the COM API
  // fails with ERROR_NONE_MAPPED for the account, while the same calls in
  // another process work.
  Xml := '<?xml version="1.0" encoding="UTF-16"?>'#13#10 +
    '<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">'#13#10 +
    '  <RegistrationInfo><Description>WebDesktop: ' + XmlEscape(ACommandLine) +
      '</Description></RegistrationInfo>'#13#10 +
    '  <Principals><Principal id="Author"><UserId>' + XmlEscape(Account) +
      '</UserId><LogonType>InteractiveToken</LogonType>' +
      '<RunLevel>LeastPrivilege</RunLevel></Principal></Principals>'#13#10 +
    '  <Settings><MultipleInstancesPolicy>Parallel</MultipleInstancesPolicy>' +
      '<DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>' +
      '<StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>' +
      '<ExecutionTimeLimit>PT0S</ExecutionTimeLimit><Hidden>true</Hidden>' +
      '<Priority>7</Priority></Settings>'#13#10 +
    '  <Actions Context="Author"><Exec><Command>' + XmlEscape(Exe) + '</Command>';
  if Args <> '' then Xml := Xml + '<Arguments>' + XmlEscape(Args) + '</Arguments>';
  Xml := Xml + '</Exec></Actions>'#13#10'</Task>'#13#10;
  if not ForceDirectories(StateBase) then begin
    FLastError := 'Could not create ' + StateBase;
    Exit;
  end;
  XmlFile := StateBase + TaskName + '.xml';
  try
    FS := TFileStream.Create(XmlFile, fmCreate);
    try
      Bom := $FEFF;
      FS.WriteBuffer(Bom, 2);
      W := UnicodeString(Xml);
      if W <> '' then FS.WriteBuffer(W[1], Length(W) * SizeOf(WideChar));
    finally
      FS.Free;
    end;
  except
    on E: Exception do begin
      FLastError := 'Could not write ' + XmlFile + ': ' + E.Message;
      Exit;
    end;
  end;

  Pid := 0;
  Before := TList.Create;
  After := TList.Create;
  try
    ListSessionProcesses(ExeName, FWtsId, Before);
    if not RunSchTasks(['/Create', '/TN', TaskName, '/XML', XmlFile, '/F'], Outp) then begin
      FLastError := Format('Could not start "%s" in the Windows session of %s (the server ' +
        'must run as administrator): %s', [ACommandLine, Account, Outp]);
      Exit;
    end;
    try
      if not RunSchTasks(['/Run', '/TN', TaskName], Outp) then begin
        FLastError := Format('Could not start "%s" in the Windows session of %s: %s',
          [ACommandLine, Account, Outp]);
        Exit;
      end;
      // find the new process in the session
      Tries := 0;
      while (Pid = 0) and (Tries < 50) do begin
        Sleep(100);
        Inc(Tries);
        ListSessionProcesses(ExeName, FWtsId, After);
        for i := 0 to After.Count - 1 do
          if Before.IndexOf(After[i]) < 0 then begin
            Pid := DWORD(PtrUInt(After[i]));
            Break;
          end;
      end;
    finally
      // deleting the task doesn't stop the program it started
      RunSchTasks(['/Delete', '/TN', TaskName, '/F'], Outp);
    end;
  finally
    SysUtils.DeleteFile(XmlFile);
    Before.Free;
    After.Free;
  end;

  P := TWDTSProcess.Create;
  P.FHost := Self;
  P.FPid := Pid;
  if Pid <> 0 then
    P.FHandle := WD_OpenProcess(SYNCHRONIZE_ or WD_PROCESS_QUERY_LIMITED_INFORMATION, False, Pid);
  if P.FHandle = 0 then
    FLastError := Format('"%s" started, but the process was not found in session %d: ' +
      'the web session follows the RDP connection', [ACommandLine, FWtsId]);
  EnterCriticalSection(FAppsLock);
  try
    FApps.Add(P);
  finally
    LeaveCriticalSection(FAppsLock);
  end;
  Result := P;
end;

function TWDTSHost.AnyAppRunning: Boolean;
var
  i: Integer;
begin
  Result := Running;
  if Result then Exit;
  EnterCriticalSection(FAppsLock);
  try
    for i := 0 to FApps.Count - 1 do
      if TWDTSProcess(FApps[i]).Running then Exit(True);
  finally
    LeaveCriticalSection(FAppsLock);
  end;
end;

function TWDTSHost.MainProcess: TWDSessionProcess;
begin
  Result := FMain;
end;

function TWDTSHost.Resize(AWidth, AHeight: Integer): Boolean;
var
  MW, MH: Integer;
begin
  MW := FMaxWidth;
  MH := FMaxHeight;
  if MW <= 0 then MW := MAX_RDP_SIZE;
  if MH <= 0 then MH := MAX_RDP_SIZE;
  // the display control channel wants an even width
  AWidth := EnsureRange(AWidth and not 1, MIN_RDP_SIZE, Min(MW, MAX_RDP_SIZE));
  AHeight := EnsureRange(AHeight, MIN_RDP_SIZE, Min(MH, MAX_RDP_SIZE));
  Result := (FClient <> nil) and FClient.Resize(AWidth, AHeight);
  if Result then begin
    FWidth := AWidth;
    FHeight := AHeight;
  end else
    FLastError := 'RDP session not connected';
end;

procedure TWDTSHost.CurrentSize(out AWidth, AHeight: Integer);
begin
  if FClient <> nil then FClient.GetSize(AWidth, AHeight)
  else begin
    AWidth := FWidth;
    AHeight := FHeight;
  end;
end;

class function TWDTSHost.CleanupStale(ALog: TStrings): Integer;
var
  Base: String;
  SR: TSearchRec;
  SL: TStringList;
  OwnerPid, Sid, St: DWORD;
  OwnerTime, Now_: QWord;
  U: String;
begin
  Result := 0;
  Base := StateBase;
  if FindFirst(Base + '*.session', faAnyFile, SR) <> 0 then Exit;
  SL := TStringList.Create;
  try
    repeat
      SL.Clear;
      try
        SL.LoadFromFile(Base + SR.Name);
      except
        Continue;
      end;
      if SL.Count < 4 then Continue;
      OwnerPid := StrToIntDef(SL[0], 0);
      OwnerTime := StrToQWordDef(SL[1], 0);
      Sid := StrToIntDef(SL[2], -1);
      if (OwnerPid = 0) or (OwnerPid = GetCurrentProcessId) then Continue;
      Now_ := WDProcessCreationTime(OwnerPid);
      if Now_ = High(QWord) then Continue;
      if (Now_ <> 0) and ((OwnerTime = 0) or (Now_ = OwnerTime)) then Continue;
      // owner is gone: its RDP connection died with it and the Windows
      // session was left disconnected
      U := WtsSessionUser(Sid, St);
      if SameText(U, SL[3]) and (St = WTSDisconnected) then begin
        WTSLogoffSession(WTS_CURRENT_SERVER_HANDLE, Sid, False);
        if Assigned(ALog) then
          ALog.Add(Format('Sessao RDP orfa encerrada: sessao Windows %d de %s (processo %d)',
            [Sid, U, OwnerPid]));
      end;
      SysUtils.DeleteFile(Base + SR.Name);
      Inc(Result);
    until FindNext(SR) <> 0;
  finally
    SysUtils.FindClose(SR);
    SL.Free;
  end;
end;

{ ====================== frame source ====================== }

type
  TWDTSPressed = record
    KeySym: LongWord;
    VK: Word;
    Sc: Word;          // scan code, $E0xx = extended
    Need: Byte;        // VkKeyScan shift state (characters), $FF = none
    Ch: LongWord;
  end;

  { TWDTSSource }

  TWDTSSource = class(TWDFrameSource)
  private
    FHost: TWDTSHost;
    FClient: TWDRdpClient;
    FDC: HDC;
    FBmp: HBITMAP;
    FOld: HGDIOBJ;
    FBits: PByte;
    FW, FH: Integer;
    FPtrX, FPtrY: Integer;
    FButtons: Word;
    FHeld: array[0..255] of Boolean;
    FPressed: array of TWDTSPressed;
    FLastCursor: HCURSOR;
    FHaveCursor: Boolean;
    FWarned: TList;   // characters already reported as missing
    function CreateDib(W, H: Integer): Boolean;
    procedure FreeDib;
    function Target: HWND;
    function MouseKeys: WPARAM;
    function ScanOf(VK: Word; Ext: Boolean): Word;
    procedure PostScan(VK, Sc: Word; Down: Boolean; Rep: Boolean = False);
    procedure SendChar(const P: TWDTSPressed; Rep: Boolean);
    procedure WarnNoChar(Ch: LongWord);
  public
    constructor Create(AHost: TWDTSHost; ALog: TWDLogProc); reintroduce;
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

function TWDTSHost.CreateFrameSource(ALog: TWDLogProc): TWDFrameSource;
begin
  Result := TWDTSSource.Create(Self, ALog);
end;

function MakeLParamXY(X, Y: Integer): LPARAM; inline;
begin
  Result := LPARAM(DWORD(Word(SmallInt(X))) or (DWORD(Word(SmallInt(Y))) shl 16));
end;

constructor TWDTSSource.Create(AHost: TWDTSHost; ALog: TWDLogProc);
begin
  inherited Create(ALog);
  FHost := AHost;
  FClient := AHost.FClient;
  FWarned := TList.Create;
end;

destructor TWDTSSource.Destroy;
begin
  Close;
  FWarned.Free;
  inherited Destroy;
end;

function TWDTSSource.CreateDib(W, H: Integer): Boolean;
var
  BI: TBitmapInfo;
  P: Pointer;
begin
  FreeDib;
  Result := False;
  if (W <= 0) or (H <= 0) then Exit;
  FDC := CreateCompatibleDC(0);
  if FDC = 0 then Exit;
  BI := Default(TBitmapInfo);
  BI.bmiHeader.biSize := SizeOf(BI.bmiHeader);
  BI.bmiHeader.biWidth := W;
  BI.bmiHeader.biHeight := -H;   // top-down
  BI.bmiHeader.biPlanes := 1;
  BI.bmiHeader.biBitCount := 32;
  BI.bmiHeader.biCompression := BI_RGB;
  P := nil;
  FBmp := CreateDIBSection(FDC, BI, DIB_RGB_COLORS, P, 0, 0);
  if (FBmp = 0) or (P = nil) then begin
    FreeDib;
    Exit;
  end;
  FBits := P;
  FOld := SelectObject(FDC, FBmp);
  FW := W;
  FH := H;
  Result := True;
end;

procedure TWDTSSource.FreeDib;
begin
  if FDC <> 0 then begin
    SelectObject(FDC, FOld);
    DeleteDC(FDC);
  end;
  if FBmp <> 0 then DeleteObject(FBmp);
  FDC := 0;
  FBmp := 0;
  FOld := 0;
  FBits := nil;
end;

function TWDTSSource.Open(out AWidth, AHeight: Integer): Boolean;
begin
  Result := QuerySize(AWidth, AHeight) and CreateDib(AWidth, AHeight);
  if Result then
    Log(Format('Captura da sessao RDP %s iniciada %dx%d', [FHost.DisplayName, AWidth, AHeight]));
end;

procedure TWDTSSource.Close;
begin
  if FDC <> 0 then ReleaseAll;
  FreeDib;
end;

function TWDTSSource.QuerySize(out AWidth, AHeight: Integer): Boolean;
begin
  FClient.GetSize(AWidth, AHeight);
  Result := (AWidth > 0) and (AHeight > 0);
end;

function TWDTSSource.SetCaptureSize(AWidth, AHeight: Integer): Boolean;
begin
  Result := CreateDib(AWidth, AHeight);
end;

function TWDTSSource.Grab(Dst: PByte): Boolean;
begin
  Result := False;
  if (FDC = 0) or not FClient.Paint(FDC) then Exit;
  GdiFlush;
  Move(FBits^, Dst^, SizeUInt(FW) * FH * 4);
  SwapRB_SetA(Dst, SizeInt(FW) * FH * 4, $FF);
  Result := True;
end;

function TWDTSSource.QueryPointer(out X, Y: Integer): Boolean;
begin
  X := FPtrX;
  Y := FPtrY;
  Result := True;
end;

function TWDTSSource.CursorChanged(out ACursor: TWDCursorImage): Boolean;
var
  H: HCURSOR;
begin
  Result := False;
  ACursor := Default(TWDCursorImage);
  H := FClient.QueryCursor;
  if H = 0 then Exit;   // unknown: keep the current one
  if FHaveCursor and (H = FLastCursor) then Exit;
  FLastCursor := H;
  FHaveCursor := True;
  Result := WDCursorToImage(H, ACursor);
end;

function TWDTSSource.Target: HWND;
begin
  Result := FClient.InputWindow;
end;

function TWDTSSource.MouseKeys: WPARAM;
begin
  Result := 0;
  if FButtons and (1 shl 1) <> 0 then Result := Result or MK_LBUTTON;
  if FButtons and (1 shl 2) <> 0 then Result := Result or MK_MBUTTON;
  if FButtons and (1 shl 3) <> 0 then Result := Result or MK_RBUTTON;
  if FButtons and (1 shl 8) <> 0 then Result := Result or WD_MK_XBUTTON1;
  if FButtons and (1 shl 9) <> 0 then Result := Result or WD_MK_XBUTTON2;
  if FHeld[VK_LSHIFT] or FHeld[VK_RSHIFT] then Result := Result or MK_SHIFT;
  if FHeld[VK_LCONTROL] or FHeld[VK_RCONTROL] then Result := Result or MK_CONTROL;
end;

procedure TWDTSSource.InjectMotion(X, Y: Integer);
var
  T: HWND;
begin
  FPtrX := X;
  FPtrY := Y;
  T := Target;
  if T <> 0 then PostMessageW(T, WM_MOUSEMOVE, MouseKeys, MakeLParamXY(X, Y));
end;

procedure TWDTSSource.InjectButton(AButton: Integer; ADown: Boolean);
var
  T: HWND;
  Msg: UINT;
  WP: WPARAM;
  Pt: TPoint;
  Delta: SmallInt;
begin
  T := Target;
  if T = 0 then Exit;
  case AButton of
    4, 5, 6, 7:
      begin
        if not ADown then Exit;
        // wheel messages carry screen coordinates
        Pt := Classes.Point(FPtrX, FPtrY);
        ClientToScreen(T, Pt);
        case AButton of
          4: begin Msg := WM_MOUSEWHEEL; Delta := WD_WHEEL_DELTA; end;
          5: begin Msg := WM_MOUSEWHEEL; Delta := -WD_WHEEL_DELTA; end;
          6: begin Msg := WD_WM_MOUSEHWHEEL; Delta := -WD_WHEEL_DELTA; end;
        else
          begin Msg := WD_WM_MOUSEHWHEEL; Delta := WD_WHEEL_DELTA; end;
        end;
        PostMessageW(T, Msg, (MouseKeys and $FFFF) or (WPARAM(Word(Delta)) shl 16),
          MakeLParamXY(Pt.X, Pt.Y));
      end;
    1, 2, 3, 8, 9:
      begin
        if ADown = (FButtons and (1 shl AButton) <> 0) then Exit;
        if ADown then FButtons := FButtons or (1 shl AButton)
        else FButtons := FButtons and not (1 shl AButton);
        WP := MouseKeys;
        case AButton of
          1: if ADown then Msg := WM_LBUTTONDOWN else Msg := WM_LBUTTONUP;
          2: if ADown then Msg := WM_MBUTTONDOWN else Msg := WM_MBUTTONUP;
          3: if ADown then Msg := WM_RBUTTONDOWN else Msg := WM_RBUTTONUP;
        else
          begin
            if ADown then Msg := WD_WM_XBUTTONDOWN else Msg := WD_WM_XBUTTONUP;
            if AButton = 8 then WP := WP or (WD_XBUTTON1 shl 16)
            else WP := WP or (WD_XBUTTON2 shl 16);
          end;
        end;
        PostMessageW(T, Msg, WP, MakeLParamXY(FPtrX, FPtrY));
      end;
  end;
end;

function TWDTSSource.ScanOf(VK: Word; Ext: Boolean): Word;
begin
  case VK of
    VK_LSHIFT: Exit($2A);
    VK_RSHIFT: Exit($36);
    VK_LCONTROL: Exit($1D);
    VK_RCONTROL: Exit($E01D);
    VK_LMENU: Exit($38);
    VK_RMENU: Exit($E038);
    VK_LWIN: Exit($E05B);
    VK_RWIN: Exit($E05C);
    VK_APPS: Exit($E05D);
    VK_NUMLOCK: Exit($45);
    VK_SNAPSHOT: Exit($E037);
    VK_DIVIDE: Exit($E035);
  end;
  Result := WD_MapVirtualKeyExW(VK, MAPVK_VK_TO_VSC_EX, FClient.KeyboardLayout);
  if Result = 0 then
    Result := WD_MapVirtualKeyExW(VK, WD_MAPVK_VK_TO_VSC, FClient.KeyboardLayout);
  if Ext and (Result and $FF00 = 0) then Result := Result or $E000;
end;

procedure TWDTSSource.PostScan(VK, Sc: Word; Down: Boolean; Rep: Boolean);
begin
  if Sc <> 0 then FClient.PostKey(VK, Sc, Down);
end;

procedure TWDTSSource.WarnNoChar(Ch: LongWord);
begin
  // the control has no way to send Unicode text (tried: posted WM_CHAR,
  // WM_UNICHAR and VK_PACKET don't reach the server)
  if FWarned.IndexOf(Pointer(PtrUInt(Ch))) >= 0 then Exit;
  FWarned.Add(Pointer(PtrUInt(Ch)));
  Log(Format('Caractere U+%.4X nao existe no layout de teclado do servidor: ignorado', [Ch]));
end;

procedure TWDTSSource.SendChar(const P: TWDTSPressed; Rep: Boolean);
type
  TOp = record VK, Sc: Word; Down: Boolean; end;
var
  Ops: array[0..7] of TOp;
  N, i: Integer;
  Ctrl, Alt, Win, ShiftHeld, AltGrHeld, NeedShift, NeedAltGr: Boolean;

  procedure Add(VK: Word; Down: Boolean);
  begin
    Ops[N].VK := VK;
    Ops[N].Sc := ScanOf(VK, False);
    Ops[N].Down := Down;
    Inc(N);
  end;

begin
  Ctrl := FHeld[VK_LCONTROL] or FHeld[VK_RCONTROL];
  Alt := FHeld[VK_LMENU] or FHeld[VK_RMENU];
  Win := FHeld[VK_LWIN] or FHeld[VK_RWIN];
  AltGrHeld := FHeld[VK_RMENU] or (Ctrl and Alt);
  // shortcuts (Ctrl+C, Alt+F, Win+R): the key as it is, with what is held
  if (Ctrl or Alt or Win) and not AltGrHeld then begin
    PostScan(P.VK, P.Sc, True, Rep);
    Exit;
  end;
  // text: make Shift/AltGr match what the character needs, around the key
  // (the browser sends the character; the server's layout may need other
  // modifiers for it than the user's keyboard)
  NeedShift := P.Need and 1 <> 0;
  NeedAltGr := P.Need and 6 = 6;
  ShiftHeld := FHeld[VK_LSHIFT] or FHeld[VK_RSHIFT];
  N := 0;
  if NeedShift and not ShiftHeld then Add(VK_LSHIFT, True);
  if not NeedShift and ShiftHeld then begin
    if FHeld[VK_LSHIFT] then Add(VK_LSHIFT, False);
    if FHeld[VK_RSHIFT] then Add(VK_RSHIFT, False);
  end;
  if NeedAltGr and not AltGrHeld then begin
    Add(VK_LCONTROL, True);
    Add(VK_RMENU, True);
  end;
  if not NeedAltGr and AltGrHeld then begin
    if FHeld[VK_RMENU] then Add(VK_RMENU, False);
    if FHeld[VK_LMENU] then Add(VK_LMENU, False);
    if FHeld[VK_LCONTROL] then Add(VK_LCONTROL, False);
    if FHeld[VK_RCONTROL] then Add(VK_RCONTROL, False);
  end;
  for i := 0 to N - 1 do PostScan(Ops[i].VK, Ops[i].Sc, Ops[i].Down);
  PostScan(P.VK, P.Sc, True, Rep);
  for i := N - 1 downto 0 do PostScan(Ops[i].VK, Ops[i].Sc, not Ops[i].Down);
end;

procedure TWDTSSource.InjectKey(AKeySym: LongWord; ADown: Boolean);
var
  VK: Word;
  Ext: Boolean;
  Ch: LongWord;
  VS: SmallInt;
  i, Idx: Integer;
  P: TWDTSPressed;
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
    if P.Need = $FF then FHeld[P.VK and $FF] := False;
    PostScan(P.VK, P.Sc, False);
    Exit;
  end;

  if Idx >= 0 then begin
    // auto-repeat
    P := FPressed[Idx];
    if P.Need = $FF then PostScan(P.VK, P.Sc, True, True)
    else SendChar(P, True);
    Exit;
  end;

  P := Default(TWDTSPressed);
  P.KeySym := AKeySym;
  P.Need := $FF;
  if WDKeySymToVK(AKeySym, VK, Ext) then begin
    if VK = VK_PAUSE then Exit;   // multi-byte scan code: not supported
    P.VK := VK;
    P.Sc := ScanOf(VK, Ext);
    SetLength(FPressed, Length(FPressed) + 1);
    FPressed[High(FPressed)] := P;
    FHeld[VK and $FF] := True;
    PostScan(P.VK, P.Sc, True);
    Exit;
  end;

  Ch := WDKeySymToChar(AKeySym);
  if Ch = 0 then Exit;
  VS := -1;
  if Ch <= $FFFF then VS := WD_VkKeyScanExW(WideChar(Ch), FClient.KeyboardLayout);
  if (VS = -1) or (Lo(VS) = $FF) then begin
    WarnNoChar(Ch);
    Exit;
  end;
  P.VK := Lo(VS);
  P.Need := Hi(VS);
  P.Sc := ScanOf(P.VK, False);
  P.Ch := Ch;
  SetLength(FPressed, Length(FPressed) + 1);
  FPressed[High(FPressed)] := P;
  SendChar(P, False);
end;

procedure TWDTSSource.ReleaseAll;
var
  i: Integer;
begin
  for i := High(FPressed) downto 0 do
    if FPressed[i].VK <> 0 then
      PostScan(FPressed[i].VK, FPressed[i].Sc, False);
  FPressed := nil;
  FillChar(FHeld, SizeOf(FHeld), 0);
  for i := 1 to 9 do
    if FButtons and (1 shl i) <> 0 then InjectButton(i, False);
  FButtons := 0;
end;

{$ENDIF}

end.
