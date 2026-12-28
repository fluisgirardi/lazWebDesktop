unit wd_xdisplay;

{ Xvfb backend (TWDXvfbHost, see wd_backend): manages a virtual X server
  (Xvfb by default) and the session processes running inside it.

  - Picks a free display number starting at DisplayBase.
  - Generates its own MIT-MAGIC-COOKIE-1 and an Xauthority file per session
    (the display is not open to other local users).
  - Session processes run in a new process group (setsid), so Stop
    terminates the whole tree.
  - Linux: if the server process dies without Stop (SIGTERM, SIGKILL, a
    crash), the kernel sends SIGTERM to the X server, the dbus-daemon and the
    session programs (PR_SET_PDEATHSIG). That signal follows the thread that
    forked, so every fork goes through one thread that lives as long as the
    process (SpawnProcess), not through the short-lived threads that start
    sessions or answer HTTP. Elsewhere CleanupStale removes the leftovers on
    the next start.
  - Isolation (IsolateEnvironment, default True): apps get a clean
    environment (nothing from the server process's graphical/SSH/D-Bus
    session leaks in), their own XDG_RUNTIME_DIR and their own session
    dbus-daemon. This way "single instance" apps (browsers, file managers,
    KDE/GNOME terminals...) of one user don't open windows on another's desktop.
  - HomeDir: if set, becomes the apps' HOME (created from /etc/skel).
    Settings, history, browser profiles etc. are kept apart.
    Note: everything still runs as the same OS user; file permission
    isolation requires SystemUser (see the TODO in wd_session). }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, BaseUnix, Unix, Process, xlib, wd_backend;

type

  { TWDUnixProcess - a TProcess run in its own process group }

  TWDUnixProcess = class(TWDSessionProcess)
  public
    Proc: TProcess;
    destructor Destroy; override;
    function Running: Boolean; override;
    function ExitCode: Integer; override;
    function ProcessId: Cardinal; override;
  end;

  { TWDXvfbHost }

  TWDXvfbHost = class(TWDDesktopHost)
  private
    FDepth: Integer;
    FDisplayBase, FDisplayNumber: Integer;
    FXServerCommand, FXServerArgs: String;
    FRuntimeDir: String;
    FOwnRuntimeDir: Boolean;  // created by us: may be deleted on Stop
    FAuthFile: String;
    FCookie: array[0..15] of Byte;
    FXServer: TProcess;
    FApps: TList;  // TWDUnixProcess
    FAppsLock: TRTLCriticalSection;
    FBus: TProcess;
    FBusAddress: String;
    FCtlDpy: PDisplay;       // control connection (RandR); created modes live as long as it does
    FCtlLock: TRTLCriticalSection;
    procedure ForkSetSid(Sender: TObject);
    function PickDisplayNumber: Integer;
    procedure ReleaseDisplayNumber;
    procedure GenerateCookie;
    procedure WriteAuthFile;
    function WaitReady(TimeoutMs: Integer): Boolean;
    procedure KillProcessGroup(P: TProcess);
    function AppRuntimeDir: String;
    function BuildEnvironment: TStringList;
    function PrepareHome: Boolean;
    procedure StartBus;
  public
    constructor Create; override;
    destructor Destroy; override;
    procedure ApplyOptions(const AOptions: TWDHostOptions); override;
    function Start: Boolean; override;
    procedure Stop; override;
    function Running: Boolean; override;
    function DisplayName: String; override;
    { Opens an authenticated Xlib connection to the virtual display. Thread-safe. }
    function OpenConnection: PDisplay;
    { Closes a connection opened by OpenConnection. }
    class procedure CloseConnection(ADpy: PDisplay);
    { Runs a command (via /bin/sh -c) inside the virtual display. }
    function LaunchApp(const ACommandLine: String;
      AExtraEnv: TStrings = nil): TWDSessionProcess; override;
    { True if at least one launched process is still running. }
    function AnyAppRunning: Boolean; override;
    { Changes the resolution (RandR) up to MaxWidth x MaxHeight (= the Xvfb
      framebuffer size). Thread-safe. }
    function Resize(AWidth, AHeight: Integer): Boolean; override;
    { Current framebuffer size. }
    procedure CurrentSize(out AWidth, AHeight: Integer); override;
    function CreateFrameSource(ALog: TWDLogProc): TWDFrameSource; override;

    property Depth: Integer read FDepth write FDepth;
    property DisplayBase: Integer read FDisplayBase write FDisplayBase;
    property DisplayNumber: Integer read FDisplayNumber;
    property XServerCommand: String read FXServerCommand write FXServerCommand;
    property XServerArgs: String read FXServerArgs write FXServerArgs;
    property RuntimeDir: String read FRuntimeDir write FRuntimeDir;
    property AuthFile: String read FAuthFile;
    { Base directory holding the sessions' runtime dirs. }
    class function RuntimeBase: String;
    { Cleans up leftovers of servers that died without Stop (kill -9, crash,
      "stop" in the debugger): Xvfb, dbus-daemon and apps whose runtime dir
      belongs to a PID that no longer exists. Returns how many were cleaned. }
    class function CleanupStale(ALog: TStrings = nil): Integer; override;
    property BusAddress: String read FBusAddress;
  end;

  { Old name, kept for compatibility. }
  TWDVirtualDisplay = TWDXvfbHost;

{ X errors on WebDesktop connections.
  The default Xlib handler terminates the process on any error (and GDK's,
  in an LCL GTK app, aborts). On the first connection we install a handler
  that records errors from OUR connections and passes the rest on to the
  previous handler. Activate the server after Application.Initialize (which
  installs GTK's). }
function WDTakeLastXError(ADpy: PDisplay): Integer;

implementation

uses
  wd_utils, wd_xrandr, wd_capture_x11
  {$IFDEF LINUX}, Syscall{$ENDIF};

{$IFDEF LINUX}
const
  PR_SET_PDEATHSIG = 1;
{$ENDIF}

type
  { TWDSpawnerThread - the thread every child process is forked from }

  TWDSpawnerThread = class(TThread)
  protected
    procedure Execute; override;
  public
    Request: TProcess;
    Error: String;
    HasRequest, Done: PRTLEvent;
  end;

var
  GSpawnLock: TRTLCriticalSection;
  GSpawner: TWDSpawnerThread;
  GServerPid: TPid;

procedure TWDSpawnerThread.Execute;
begin
  while True do begin
    RTLEventWaitFor(HasRequest);
    if Terminated then Break;
    Error := '';
    try
      Request.Execute;
    except
      on E: Exception do Error := E.Message;
    end;
    RTLEventSetEvent(Done);
  end;
end;

{ Runs P.Execute in the spawner thread and waits for it. The children's
  PR_SET_PDEATHSIG fires when the thread that forked them ends: this one
  lives until the unit is finalized. }
procedure SpawnProcess(P: TProcess);
var
  Err: String;
begin
  EnterCriticalSection(GSpawnLock);
  try
    if GSpawner = nil then begin
      GSpawner := TWDSpawnerThread.Create(True);
      GSpawner.HasRequest := RTLEventCreate;
      GSpawner.Done := RTLEventCreate;
      GSpawner.Start;
    end;
    GSpawner.Request := P;
    RTLEventSetEvent(GSpawner.HasRequest);
    RTLEventWaitFor(GSpawner.Done);
    GSpawner.Request := nil;
    Err := GSpawner.Error;
  finally
    LeaveCriticalSection(GSpawnLock);
  end;
  if Err <> '' then raise Exception.Create(Err);
end;

var
  GPrevErrorHandler: TXErrorHandler;
  GHandlerInstalled: Boolean;
  GConnections: array of record Dpy: PDisplay; LastError: Integer; end;
  GConnLock: TRTLCriticalSection;

function WDErrorHandler(dpy: PDisplay; ev: PXErrorEvent): cint; cdecl;
var
  i: Integer;
  Ours: Boolean;
begin
  Ours := False;
  EnterCriticalSection(GConnLock);
  try
    for i := 0 to High(GConnections) do
      if GConnections[i].Dpy = dpy then begin
        GConnections[i].LastError := ev^.error_code;
        Ours := True;
        Break;
      end;
  finally
    LeaveCriticalSection(GConnLock);
  end;
  if Ours or (GPrevErrorHandler = nil) then
    Result := 0
  else
    Result := GPrevErrorHandler(dpy, ev);
end;

procedure RegisterConnection(ADpy: PDisplay);
begin
  EnterCriticalSection(GConnLock);
  try
    SetLength(GConnections, Length(GConnections) + 1);
    GConnections[High(GConnections)].Dpy := ADpy;
    GConnections[High(GConnections)].LastError := 0;
    if not GHandlerInstalled then begin
      GPrevErrorHandler := XSetErrorHandler(@WDErrorHandler);
      GHandlerInstalled := True;
    end;
  finally
    LeaveCriticalSection(GConnLock);
  end;
end;

procedure UnregisterConnection(ADpy: PDisplay);
var
  i: Integer;
begin
  EnterCriticalSection(GConnLock);
  try
    for i := 0 to High(GConnections) do
      if GConnections[i].Dpy = ADpy then begin
        GConnections[i] := GConnections[High(GConnections)];
        SetLength(GConnections, Length(GConnections) - 1);
        Break;
      end;
  finally
    LeaveCriticalSection(GConnLock);
  end;
end;

function WDTakeLastXError(ADpy: PDisplay): Integer;
var
  i: Integer;
begin
  Result := 0;
  EnterCriticalSection(GConnLock);
  try
    for i := 0 to High(GConnections) do
      if GConnections[i].Dpy = ADpy then begin
        Result := GConnections[i].LastError;
        GConnections[i].LastError := 0;
        Break;
      end;
  finally
    LeaveCriticalSection(GConnLock);
  end;
end;

class procedure TWDXvfbHost.CloseConnection(ADpy: PDisplay);
begin
  if ADpy = nil then Exit;
  XSync(ADpy, 0);
  UnregisterConnection(ADpy);
  XCloseDisplay(ADpy);
end;

const
  { Server process variables inherited by apps in isolated mode.
    Everything else (DBUS_*, SSH_AUTH_SOCK, SESSION_MANAGER, XDG_SESSION_*,
    WAYLAND_DISPLAY, tokens in variables...) is left out. }
  ENV_KEEP: array[0..10] of String = ('PATH', 'LANG', 'LANGUAGE', 'USER',
    'LOGNAME', 'SHELL', 'TZ', 'XDG_DATA_DIRS', 'XDG_CONFIG_DIRS', 'HOSTNAME',
    'HOME');

  COOKIE_NAME = 'MIT-MAGIC-COOKIE-1';

var
  GXAuthLock: TRTLCriticalSection;
  GReservedDisplays: TList; // numbers reserved in this process (as Pointer)

{ TWDXvfbHost }

{ TWDUnixProcess }

destructor TWDUnixProcess.Destroy;
begin
  Proc.Free;
  inherited Destroy;
end;

function TWDUnixProcess.Running: Boolean;
begin
  Result := Proc.Running;
end;

function TWDUnixProcess.ProcessId: Cardinal;
begin
  // 'exec' in the command line: the shell becomes the program, same pid
  Result := Proc.ProcessID;
end;

function TWDUnixProcess.ExitCode: Integer;
begin
  Result := Proc.ExitStatus;
end;

constructor TWDXvfbHost.Create;
begin
  inherited Create;
  FDepth := 24;
  FDisplayBase := 100;
  FDisplayNumber := -1;
  FXServerCommand := 'Xvfb';
  FXServerArgs := '-nolisten tcp -noreset';
  FRuntimeDir := '';
  FApps := TList.Create;
  InitCriticalSection(FAppsLock);
  InitCriticalSection(FCtlLock);
end;

destructor TWDXvfbHost.Destroy;
begin
  Stop;
  FApps.Free;
  DoneCriticalSection(FCtlLock);
  DoneCriticalSection(FAppsLock);
  inherited Destroy;
end;

procedure TWDXvfbHost.ApplyOptions(const AOptions: TWDHostOptions);
begin
  if AOptions.Depth > 0 then FDepth := AOptions.Depth;
  if AOptions.DisplayBase > 0 then FDisplayBase := AOptions.DisplayBase;
  if AOptions.XServerCommand <> '' then FXServerCommand := AOptions.XServerCommand;
  FXServerArgs := AOptions.XServerArgs;
end;

function TWDXvfbHost.CreateFrameSource(ALog: TWDLogProc): TWDFrameSource;
begin
  Result := TWDX11FrameSource.Create(Self, ALog);
end;

procedure TWDXvfbHost.ForkSetSid(Sender: TObject);
begin
  // runs in the child process between fork and exec: syscalls only.
  fpSetSid;
  {$IFDEF LINUX}
  // the server dies without Stop (SIGKILL, a crash...): the kernel ends this
  // child too - kept across exec (SpawnProcess forks from a long-lived thread)
  do_syscall(syscall_nr_prctl, PR_SET_PDEATHSIG, SIGTERM);
  // the server died before the prctl: the signal will never come
  if fpGetPPid <> GServerPid then fpExit(1);
  {$ENDIF}
end;

function TWDXvfbHost.PickDisplayNumber: Integer;
var
  N: Integer;
begin
  Result := -1;
  EnterCriticalSection(GXAuthLock);
  try
    for N := FDisplayBase to FDisplayBase + 999 do begin
      if GReservedDisplays.IndexOf(Pointer(PtrInt(N))) >= 0 then Continue;
      if FileExists(Format('/tmp/.X%d-lock', [N])) then Continue;
      if FileExists(Format('/tmp/.X11-unix/X%d', [N])) then Continue;
      GReservedDisplays.Add(Pointer(PtrInt(N)));
      Exit(N);
    end;
  finally
    LeaveCriticalSection(GXAuthLock);
  end;
end;

procedure TWDXvfbHost.ReleaseDisplayNumber;
begin
  if FDisplayNumber < 0 then Exit;
  EnterCriticalSection(GXAuthLock);
  try
    GReservedDisplays.Remove(Pointer(PtrInt(FDisplayNumber)));
  finally
    LeaveCriticalSection(GXAuthLock);
  end;
  FDisplayNumber := -1;
end;

procedure TWDXvfbHost.GenerateCookie;
var
  F: THandle;
  i: Integer;
begin
  F := FileOpen('/dev/urandom', fmOpenRead);
  if (F = THandle(-1)) or (FileRead(F, FCookie, SizeOf(FCookie)) <> SizeOf(FCookie)) then begin
    Randomize;
    for i := 0 to High(FCookie) do
      FCookie[i] := Random(256);
  end;
  if F <> THandle(-1) then FileClose(F);
end;

procedure TWDXvfbHost.WriteAuthFile;
var
  S: TFileStream;

  procedure W16(V: Word);
  begin
    S.WriteByte(V shr 8);
    S.WriteByte(V and $FF);
  end;

  procedure WStr(const V: AnsiString);
  begin
    W16(Length(V));
    if V <> '' then S.WriteBuffer(V[1], Length(V));
  end;

begin
  // Xauthority format: family, address, number, name, data (big endian u16 + bytes)
  S := TFileStream.Create(FAuthFile, fmCreate);
  try
    W16($FFFF);                          // FamilyWild: matches any host
    WStr('');
    WStr(IntToStr(FDisplayNumber));
    WStr(COOKIE_NAME);
    W16(SizeOf(FCookie));
    S.WriteBuffer(FCookie, SizeOf(FCookie));
  finally
    S.Free;
  end;
  fpChmod(FAuthFile, &600);
end;

function TWDXvfbHost.WaitReady(TimeoutMs: Integer): Boolean;
var
  Dpy: PDisplay;
  Elapsed: Integer;
begin
  Result := False;
  Elapsed := 0;
  while Elapsed < TimeoutMs do begin
    if not FXServer.Running then begin
      FLastError := Format('%s exited with code %d',
        [FXServerCommand, FXServer.ExitStatus]);
      Exit;
    end;
    if FileExists(Format('/tmp/.X11-unix/X%d', [FDisplayNumber])) then begin
      Dpy := OpenConnection;
      if Dpy <> nil then begin
        CloseConnection(Dpy);
        Exit(True);
      end;
    end;
    Sleep(50);
    Inc(Elapsed, 50);
  end;
  FLastError := 'Timed out waiting for the virtual X server';
end;

procedure TWDXvfbHost.KillProcessGroup(P: TProcess);
var
  i: Integer;
begin
  if (P = nil) or not P.Running then Exit;
  // the process leads its own group (setsid): a negative pid hits the group
  fpKill(-P.ProcessID, SIGTERM);
  for i := 1 to 40 do begin
    if not P.Running then Exit;
    Sleep(50);
  end;
  fpKill(-P.ProcessID, SIGKILL);
  P.WaitOnExit;
end;

function TWDXvfbHost.Start: Boolean;
var
  Base: String;
begin
  Result := False;
  FLastError := '';
  if Running then Exit(True);

  FDisplayNumber := PickDisplayNumber;
  if FDisplayNumber < 0 then begin
    FLastError := 'No free display number';
    Exit;
  end;

  if FRuntimeDir = '' then begin
    FRuntimeDir := RuntimeBase +
      Format('webdesktop-%d-%d', [fpGetPid, FDisplayNumber]);
    FOwnRuntimeDir := True;
  end;
  FRuntimeDir := IncludeTrailingPathDelimiter(FRuntimeDir);
  ForceDirectories(FRuntimeDir);
  fpChmod(FRuntimeDir, &700);

  FAuthFile := FRuntimeDir + 'Xauthority';
  GenerateCookie;
  WriteAuthFile;

  FXServer := TProcess.Create(nil);
  FXServer.Executable := '/bin/sh';
  FXServer.Parameters.Add('-c');
  // exec: the sh PID becomes the X server's; separate log for diagnostics
  // the framebuffer starts at the maximum size; Resize shrinks/grows it via RandR
  if (FMaxWidth < FWidth) or (FMaxHeight < FHeight) then begin
    FMaxWidth := FWidth;
    FMaxHeight := FHeight;
  end;
  FXServer.Parameters.Add(Format('exec %s :%d -screen 0 %dx%dx%d -auth "%s" %s >"%s" 2>&1',
    [FXServerCommand, FDisplayNumber, FMaxWidth, FMaxHeight, FDepth, FAuthFile,
     FXServerArgs, FRuntimeDir + 'xserver.log']));
  FXServer.Options := [];
  FXServer.OnForkEvent := @ForkSetSid;
  try
    SpawnProcess(FXServer);
  except
    on E: Exception do begin
      FLastError := 'Could not run ' + FXServerCommand + ': ' + E.Message;
      FreeAndNil(FXServer);
      ReleaseDisplayNumber;
      Exit;
    end;
  end;

  if not WaitReady(10000) then begin
    // Stop deletes the runtime dir: append the X log to the error first
    with TStringList.Create do
    try
      try
        LoadFromFile(FRuntimeDir + 'xserver.log');
        FLastError := FLastError + LineEnding + Text;
      except
      end;
    finally
      Free;
    end;
    Stop;
    Exit;
  end;

  FCtlDpy := OpenConnection;
  if (FMaxWidth <> FWidth) or (FMaxHeight <> FHeight) then
    if not Resize(FWidth, FHeight) then begin
      // no RandR: keep the framebuffer size
      FWidth := FMaxWidth;
      FHeight := FMaxHeight;
    end;

  if FIsolate then begin
    ForceDirectories(AppRuntimeDir);
    fpChmod(AppRuntimeDir, &700);
  end;
  if not PrepareHome then begin
    Stop;
    Exit;
  end;
  if FIsolate then StartBus;
  Result := True;
end;

class function TWDXvfbHost.RuntimeBase: String;
begin
  Result := GetEnvironmentVariable('XDG_RUNTIME_DIR');
  if Result = '' then Result := GetTempDir(False);
  Result := IncludeTrailingPathDelimiter(Result);
end;

function ReadProcCmdline(const APid: String): String;
var
  F: THandle;
  Buf: array[0..4095] of Char;
  N, i: Integer;
begin
  Result := '';
  F := FileOpen('/proc/' + APid + '/cmdline', fmOpenRead);
  if F = THandle(-1) then Exit;
  N := FileRead(F, Buf, SizeOf(Buf));
  FileClose(F);
  if N <= 0 then Exit;
  for i := 0 to N - 1 do
    if Buf[i] = #0 then Buf[i] := ' ';
  SetString(Result, PChar(@Buf[0]), N);
end;

function ReadProcEnvHas(const APid, ANeedle: String): Boolean;
var
  F: THandle;
  Data: String;
  N: Integer;
begin
  Result := False;
  // FileOpen instead of TFileStream: environ is 0400 and only readable for
  // our own processes, so kernel threads (PID 2...) and other users' processes
  // fail here. Returning -1 avoids an EFOpenError that stops the debugger on
  // every such PID.
  F := FileOpen('/proc/' + APid + '/environ', fmOpenRead);
  if F = THandle(-1) then Exit;
  try
    SetLength(Data, 65536);
    N := FileRead(F, Data[1], Length(Data));
    if N <= 0 then Exit;
    SetLength(Data, N);
  finally
    FileClose(F);
  end;
  Result := Pos(ANeedle, Data) > 0;
end;

class function TWDXvfbHost.CleanupStale(ALog: TStrings): Integer;
var
  Base, Dir, Rest: String;
  SR, PR: TSearchRec;
  OwnerPid, N, Round: Integer;
  Pids: TList;
  P: PtrInt;
  i: Integer;
begin
  Result := 0;
  Base := RuntimeBase;
  Pids := TList.Create;
  try
    if FindFirst(Base + 'webdesktop-*', faDirectory, SR) = 0 then
    try
      repeat
        // webdesktop-<server pid>-<display>
        Rest := Copy(SR.Name, Length('webdesktop-') + 1, MaxInt);
        OwnerPid := StrToIntDef(Copy(Rest, 1, Pos('-', Rest) - 1), 0);
        N := StrToIntDef(Copy(Rest, Pos('-', Rest) + 1, MaxInt), -1);
        if (OwnerPid <= 0) or (N < 0) then Continue;
        if (OwnerPid = fpGetPid) or (fpKill(OwnerPid, 0) = 0) or (fpGetErrno = ESysEPERM) then
          Continue; // owner still alive
        Dir := Base + SR.Name + '/';
        // processes that reference the directory (Xvfb -auth, dbus --address)
        // or have it in their environment (apps: XAUTHORITY/XDG_RUNTIME_DIR)
        Pids.Clear;
        if FindFirst('/proc/*', faDirectory, PR) = 0 then
        try
          repeat
            P := StrToIntDef(PR.Name, 0);
            if P <= 1 then Continue;
            if (Pos(Dir, ReadProcCmdline(PR.Name)) > 0) or
               ReadProcEnvHas(PR.Name, Dir) then
              Pids.Add(Pointer(P));
          until FindNext(PR) <> 0;
        finally
          FindClose(PR);
        end;
        for Round := 0 to 1 do begin
          for i := 0 to Pids.Count - 1 do
            if Round = 0 then fpKill(PtrInt(Pids[i]), SIGTERM)
            else if fpKill(PtrInt(Pids[i]), 0) = 0 then fpKill(PtrInt(Pids[i]), SIGKILL);
          if (Round = 0) and (Pids.Count > 0) then Sleep(500);
        end;
        RemoveTree(Dir);
        Inc(Result);
        if Assigned(ALog) then
          ALog.Add(Format('Sessao orfa limpa: display :%d do processo %d (%d processos encerrados)',
            [N, OwnerPid, Pids.Count]));
      until FindNext(SR) <> 0;
    finally
      FindClose(SR);
    end;
  finally
    Pids.Free;
  end;
end;

function TWDXvfbHost.AppRuntimeDir: String;
begin
  Result := FRuntimeDir + 'run';
end;

function TWDXvfbHost.PrepareHome: Boolean;
var
  Outp: String;
begin
  Result := True;
  if FHomeDir = '' then Exit;
  FHomeDir := ExcludeTrailingPathDelimiter(ExpandFileName(FHomeDir));
  if DirectoryExists(FHomeDir) then Exit;
  if not ForceDirectories(FHomeDir) then begin
    FLastError := 'Could not create the HOME ' + FHomeDir;
    Exit(False);
  end;
  fpChmod(FHomeDir, &700);
  if DirectoryExists('/etc/skel') then
    RunCommand('/bin/cp', ['-a', '/etc/skel/.', FHomeDir + '/'], Outp, [poStderrToOutPut]);
end;

procedure TWDXvfbHost.StartBus;
var
  Env: TStringList;
  Sock: String;
  i: Integer;
begin
  // private session bus; without it libdbus would autolaunch one per display
  // (also isolated), but with a daemon that Stop would not terminate
  Sock := AppRuntimeDir + '/bus';
  Env := BuildEnvironment;
  try
    FBus := TProcess.Create(nil);
    FBus.Executable := '/bin/sh';
    FBus.Parameters.Add('-c');
    FBus.Parameters.Add(Format(
      'exec dbus-daemon --session --nofork --nopidfile --address="unix:path=%s" >/dev/null 2>&1',
      [Sock]));
    FBus.Environment := Env;
    FBus.Options := [];
    FBus.OnForkEvent := @ForkSetSid;
    try
      SpawnProcess(FBus);
    except
      FreeAndNil(FBus);
      Exit;
    end;
  finally
    Env.Free;
  end;
  for i := 1 to 60 do begin
    if FileExists(Sock) then begin
      FBusAddress := 'unix:path=' + Sock;
      Exit;
    end;
    if not FBus.Running then Break;
    Sleep(50);
  end;
  // dbus-daemon missing/failed: continue without our own bus
  KillProcessGroup(FBus);
  FreeAndNil(FBus);
end;

function TWDXvfbHost.BuildEnvironment: TStringList;
var
  i, k: Integer;
  S, N: String;
begin
  Result := TStringList.Create;
  for i := 1 to GetEnvironmentVariableCount do begin
    S := GetEnvironmentString(i);
    if not FIsolate then begin
      Result.Add(S);
      Continue;
    end;
    N := Copy(S, 1, Pos('=', S) - 1);
    if Copy(N, 1, 3) = 'LC_' then begin
      Result.Add(S);
      Continue;
    end;
    for k := 0 to High(ENV_KEEP) do
      if N = ENV_KEEP[k] then begin
        Result.Add(S);
        Break;
      end;
  end;
  if not FIsolate then begin
    i := Result.IndexOfName('WAYLAND_DISPLAY');
    if i >= 0 then Result.Delete(i);
  end;
  Result.Values['DISPLAY'] := DisplayName;
  Result.Values['XAUTHORITY'] := FAuthFile;
  Result.Values['XDG_SESSION_TYPE'] := 'x11';
  Result.Values['GDK_BACKEND'] := 'x11';
  Result.Values['QT_QPA_PLATFORM'] := 'xcb';
  if FIsolate then begin
    Result.Values['XDG_RUNTIME_DIR'] := AppRuntimeDir;
    if FBusAddress <> '' then
      Result.Values['DBUS_SESSION_BUS_ADDRESS'] := FBusAddress;
  end;
  if FHomeDir <> '' then
    Result.Values['HOME'] := FHomeDir;
  for i := 0 to FExtraEnv.Count - 1 do
    Result.Values[FExtraEnv.Names[i]] := FExtraEnv.ValueFromIndex[i];
end;

procedure TWDXvfbHost.Stop;
var
  i: Integer;
begin
  EnterCriticalSection(FAppsLock);
  try
    for i := FApps.Count - 1 downto 0 do begin
      KillProcessGroup(TWDUnixProcess(FApps[i]).Proc);
      TWDUnixProcess(FApps[i]).Free;
    end;
    FApps.Clear;
  finally
    LeaveCriticalSection(FAppsLock);
  end;

  EnterCriticalSection(FCtlLock);
  try
    if FCtlDpy <> nil then begin
      CloseConnection(FCtlDpy);
      FCtlDpy := nil;
    end;
  finally
    LeaveCriticalSection(FCtlLock);
  end;

  if Assigned(FBus) then begin
    KillProcessGroup(FBus);
    FreeAndNil(FBus);
  end;
  FBusAddress := '';

  if Assigned(FXServer) then begin
    KillProcessGroup(FXServer);
    FreeAndNil(FXServer);
  end;

  // runtime holds Xauthority, the X log and the apps' XDG_RUNTIME_DIR
  if FOwnRuntimeDir then begin
    RemoveTree(FRuntimeDir);
    FRuntimeDir := '';
    FOwnRuntimeDir := False;
  end else begin
    if FAuthFile <> '' then DeleteFile(FAuthFile);
    if FRuntimeDir <> '' then begin
      DeleteFile(FRuntimeDir + 'xserver.log');
      if FIsolate then RemoveTree(AppRuntimeDir);
      RemoveDir(FRuntimeDir);
    end;
  end;
  ReleaseDisplayNumber;
end;

function TWDXvfbHost.Running: Boolean;
begin
  Result := Assigned(FXServer) and FXServer.Running;
end;

function TWDXvfbHost.DisplayName: String;
begin
  Result := ':' + IntToStr(FDisplayNumber);
end;

function TWDXvfbHost.OpenConnection: PDisplay;
begin
  // XSetAuthorization is global in Xlib: serialize
  EnterCriticalSection(GXAuthLock);
  try
    XSetAuthorization(PChar(COOKIE_NAME), Length(COOKIE_NAME),
      @FCookie[0], SizeOf(FCookie));
    Result := XOpenDisplay(PChar(DisplayName));
    XSetAuthorization(nil, 0, nil, 0);
    if Result <> nil then RegisterConnection(Result);
  finally
    LeaveCriticalSection(GXAuthLock);
  end;
end;

function TWDXvfbHost.LaunchApp(const ACommandLine: String;
  AExtraEnv: TStrings): TWDSessionProcess;
var
  i: Integer;
  Env: TStringList;
  P: TProcess;
  UP: TWDUnixProcess;
begin
  Result := nil;
  if not Running or (Trim(ACommandLine) = '') then Exit;
  Env := BuildEnvironment;
  try
    if Assigned(AExtraEnv) then
      for i := 0 to AExtraEnv.Count - 1 do
        Env.Values[AExtraEnv.Names[i]] := AExtraEnv.ValueFromIndex[i];

    P := TProcess.Create(nil);
    P.Executable := '/bin/sh';
    P.Parameters.Add('-c');
    P.Parameters.Add(ACommandLine);
    P.Environment := Env;
    if FHomeDir <> '' then P.CurrentDirectory := FHomeDir;
    P.Options := [];
    P.OnForkEvent := @ForkSetSid;
    try
      SpawnProcess(P);
    except
      on E: Exception do begin
        FLastError := 'Could not run "' + ACommandLine + '": ' + E.Message;
        P.Free;
        Exit;
      end;
    end;
    UP := TWDUnixProcess.Create;
    UP.Proc := P;
    Result := UP;
    EnterCriticalSection(FAppsLock);
    try
      FApps.Add(UP);
    finally
      LeaveCriticalSection(FAppsLock);
    end;
  finally
    Env.Free;
  end;
end;

function TWDXvfbHost.Resize(AWidth, AHeight: Integer): Boolean;
var
  Err: String;
begin
  Result := False;
  EnterCriticalSection(FCtlLock);
  try
    if FCtlDpy = nil then begin
      FLastError := 'Display not started';
      Exit;
    end;
    Result := WDResizeScreen(FCtlDpy, AWidth, AHeight, Err);
    if Result then begin
      FWidth := AWidth;
      FHeight := AHeight;
    end else
      FLastError := Err;
  finally
    LeaveCriticalSection(FCtlLock);
  end;
end;

procedure TWDXvfbHost.CurrentSize(out AWidth, AHeight: Integer);
begin
  EnterCriticalSection(FCtlLock);
  try
    AWidth := FWidth;
    AHeight := FHeight;
  finally
    LeaveCriticalSection(FCtlLock);
  end;
end;

function TWDXvfbHost.AnyAppRunning: Boolean;
var
  i: Integer;
begin
  Result := False;
  EnterCriticalSection(FAppsLock);
  try
    for i := 0 to FApps.Count - 1 do
      if TWDUnixProcess(FApps[i]).Running then Exit(True);
  finally
    LeaveCriticalSection(FAppsLock);
  end;
end;

initialization
  GServerPid := fpGetPid;
  InitCriticalSection(GSpawnLock);
  InitCriticalSection(GXAuthLock);
  InitCriticalSection(GConnLock);
  GReservedDisplays := TList.Create;

finalization
  if GSpawner <> nil then begin
    GSpawner.Terminate;
    RTLEventSetEvent(GSpawner.HasRequest);
    GSpawner.WaitFor;
    RTLEventDestroy(GSpawner.HasRequest);
    RTLEventDestroy(GSpawner.Done);
    GSpawner.Free;
  end;
  DoneCriticalSection(GSpawnLock);
  GReservedDisplays.Free;
  DoneCriticalSection(GXAuthLock);
  DoneCriticalSection(GConnLock);

end.
