unit wd_xdisplay;

{ Gerencia um servidor X virtual (Xvfb por padrao) e os processos da sessao
  que rodam dentro dele.

  - Escolhe um numero de display livre a partir de DisplayBase.
  - Gera um cookie MIT-MAGIC-COOKIE-1 proprio e um arquivo Xauthority por
    sessao (o display nao fica aberto para outros usuarios locais).
  - Processos da sessao rodam em um novo grupo de processos (setsid), assim
    Stop encerra a arvore inteira.
  - Isolamento (IsolateEnvironment, padrao True): os apps recebem um ambiente
    limpo (nada da sessao grafica/SSH/D-Bus do processo servidor vaza), um
    XDG_RUNTIME_DIR proprio e um dbus-daemon de sessao proprio. Assim apps
    "instancia unica" (navegadores, gerenciadores de arquivos, terminais KDE/
    GNOME...) de um usuario nao abrem janelas no desktop de outro.
  - HomeDir: se definido, vira o HOME dos apps (criado a partir de /etc/skel).
    Configuracoes, historico, perfis de navegador etc. ficam separados.
    Obs.: todos continuam rodando com o mesmo usuario do SO; isolamento de
    permissoes de arquivo exige SystemUser (ver TODO em wd_session). }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, BaseUnix, Unix, Process, xlib;

type

  { TWDVirtualDisplay }

  TWDVirtualDisplay = class
  private
    FWidth, FHeight, FDepth: Integer;
    FDisplayBase, FDisplayNumber: Integer;
    FXServerCommand, FXServerArgs: String;
    FRuntimeDir: String;
    FOwnRuntimeDir: Boolean;  // criado por nos: pode ser apagado no Stop
    FAuthFile: String;
    FCookie: array[0..15] of Byte;
    FXServer: TProcess;
    FApps: TList;  // TProcess
    FAppsLock: TRTLCriticalSection;
    FLastError: String;
    FIsolate: Boolean;
    FHomeDir: String;
    FExtraEnv: TStringList;
    FBus: TProcess;
    FBusAddress: String;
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
    constructor Create;
    destructor Destroy; override;
    function Start: Boolean;
    procedure Stop;
    function Running: Boolean;
    function DisplayName: String;
    { Abre uma conexao Xlib autenticada com o display virtual. Thread-safe. }
    function OpenConnection: PDisplay;
    { Executa um comando (via /bin/sh -c) dentro do display virtual. }
    function LaunchApp(const ACommandLine: String;
      AExtraEnv: TStrings = nil): TProcess;
    { True se ao menos um processo lancado ainda roda. }
    function AnyAppRunning: Boolean;

    property Width: Integer read FWidth write FWidth;
    property Height: Integer read FHeight write FHeight;
    property Depth: Integer read FDepth write FDepth;
    property DisplayBase: Integer read FDisplayBase write FDisplayBase;
    property DisplayNumber: Integer read FDisplayNumber;
    property XServerCommand: String read FXServerCommand write FXServerCommand;
    property XServerArgs: String read FXServerArgs write FXServerArgs;
    property RuntimeDir: String read FRuntimeDir write FRuntimeDir;
    property AuthFile: String read FAuthFile;
    property LastError: String read FLastError;
    { Diretorio base onde ficam os runtime dirs das sessoes. }
    class function RuntimeBase: String;
    { Encerra restos de servidores que morreram sem Stop (kill -9, crash,
      "parar" no depurador): Xvfb, dbus-daemon e apps cujo runtime dir
      pertence a um PID que nao existe mais. Retorna quantos foram limpos. }
    class function CleanupStale(ALog: TStrings = nil): Integer;
    property IsolateEnvironment: Boolean read FIsolate write FIsolate;
    property HomeDir: String read FHomeDir write FHomeDir;
    { Variaveis extras (NOME=valor) para todos os apps desta sessao. }
    property ExtraEnv: TStringList read FExtraEnv;
    property BusAddress: String read FBusAddress;
  end;

implementation

uses
  wd_utils;

const
  { Variaveis do processo servidor que os apps herdam no modo isolado.
    Todo o resto (DBUS_*, SSH_AUTH_SOCK, SESSION_MANAGER, XDG_SESSION_*,
    WAYLAND_DISPLAY, tokens em variaveis...) fica de fora. }
  ENV_KEEP: array[0..10] of String = ('PATH', 'LANG', 'LANGUAGE', 'USER',
    'LOGNAME', 'SHELL', 'TZ', 'XDG_DATA_DIRS', 'XDG_CONFIG_DIRS', 'HOSTNAME',
    'HOME');

  COOKIE_NAME = 'MIT-MAGIC-COOKIE-1';

var
  GXAuthLock: TRTLCriticalSection;
  GReservedDisplays: TList; // numeros reservados neste processo (como Pointer)

{ TWDVirtualDisplay }

constructor TWDVirtualDisplay.Create;
begin
  inherited Create;
  FWidth := 1280;
  FHeight := 720;
  FDepth := 24;
  FDisplayBase := 100;
  FDisplayNumber := -1;
  FXServerCommand := 'Xvfb';
  FXServerArgs := '-nolisten tcp -noreset';
  FRuntimeDir := '';
  FApps := TList.Create;
  InitCriticalSection(FAppsLock);
  FIsolate := True;
  FExtraEnv := TStringList.Create;
end;

destructor TWDVirtualDisplay.Destroy;
begin
  Stop;
  FApps.Free;
  FExtraEnv.Free;
  DoneCriticalSection(FAppsLock);
  inherited Destroy;
end;

procedure TWDVirtualDisplay.ForkSetSid(Sender: TObject);
begin
  // executado no processo filho entre fork e exec: apenas syscalls.
  fpSetSid;
end;

function TWDVirtualDisplay.PickDisplayNumber: Integer;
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

procedure TWDVirtualDisplay.ReleaseDisplayNumber;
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

procedure TWDVirtualDisplay.GenerateCookie;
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

procedure TWDVirtualDisplay.WriteAuthFile;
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
  // formato Xauthority: family, address, number, name, data (big endian u16 + bytes)
  S := TFileStream.Create(FAuthFile, fmCreate);
  try
    W16($FFFF);                          // FamilyWild: casa com qualquer host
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

function TWDVirtualDisplay.WaitReady(TimeoutMs: Integer): Boolean;
var
  Dpy: PDisplay;
  Elapsed: Integer;
begin
  Result := False;
  Elapsed := 0;
  while Elapsed < TimeoutMs do begin
    if not FXServer.Running then begin
      FLastError := Format('%s terminou com codigo %d',
        [FXServerCommand, FXServer.ExitStatus]);
      Exit;
    end;
    if FileExists(Format('/tmp/.X11-unix/X%d', [FDisplayNumber])) then begin
      Dpy := OpenConnection;
      if Dpy <> nil then begin
        XCloseDisplay(Dpy);
        Exit(True);
      end;
    end;
    Sleep(50);
    Inc(Elapsed, 50);
  end;
  FLastError := 'Timeout aguardando o servidor X virtual';
end;

procedure TWDVirtualDisplay.KillProcessGroup(P: TProcess);
var
  i: Integer;
begin
  if (P = nil) or not P.Running then Exit;
  // processo e lider do proprio grupo (setsid): pid negativo atinge o grupo
  fpKill(-P.ProcessID, SIGTERM);
  for i := 1 to 40 do begin
    if not P.Running then Exit;
    Sleep(50);
  end;
  fpKill(-P.ProcessID, SIGKILL);
  P.WaitOnExit;
end;

function TWDVirtualDisplay.Start: Boolean;
var
  Base: String;
begin
  Result := False;
  FLastError := '';
  if Running then Exit(True);

  FDisplayNumber := PickDisplayNumber;
  if FDisplayNumber < 0 then begin
    FLastError := 'Nenhum numero de display livre';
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
  // exec: o PID do sh vira o do X server; log separado para diagnostico
  FXServer.Parameters.Add(Format('exec %s :%d -screen 0 %dx%dx%d -auth "%s" %s >"%s" 2>&1',
    [FXServerCommand, FDisplayNumber, FWidth, FHeight, FDepth, FAuthFile,
     FXServerArgs, FRuntimeDir + 'xserver.log']));
  FXServer.Options := [];
  FXServer.OnForkEvent := @ForkSetSid;
  try
    FXServer.Execute;
  except
    on E: Exception do begin
      FLastError := 'Falha ao executar ' + FXServerCommand + ': ' + E.Message;
      FreeAndNil(FXServer);
      ReleaseDisplayNumber;
      Exit;
    end;
  end;

  if not WaitReady(10000) then begin
    // Stop apaga o diretorio de runtime: anexa o log do X ao erro antes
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

class function TWDVirtualDisplay.RuntimeBase: String;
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
  S: TFileStream;
  Data: String;
begin
  Result := False;
  try
    S := TFileStream.Create('/proc/' + APid + '/environ', fmOpenRead);
    try
      SetLength(Data, 65536);
      SetLength(Data, S.Read(Data[1], Length(Data)));
    finally
      S.Free;
    end;
    Result := Pos(ANeedle, Data) > 0;
  except
  end;
end;

class function TWDVirtualDisplay.CleanupStale(ALog: TStrings): Integer;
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
        // webdesktop-<pid do servidor>-<display>
        Rest := Copy(SR.Name, Length('webdesktop-') + 1, MaxInt);
        OwnerPid := StrToIntDef(Copy(Rest, 1, Pos('-', Rest) - 1), 0);
        N := StrToIntDef(Copy(Rest, Pos('-', Rest) + 1, MaxInt), -1);
        if (OwnerPid <= 0) or (N < 0) then Continue;
        if (OwnerPid = fpGetPid) or (fpKill(OwnerPid, 0) = 0) or (fpGetErrno = ESysEPERM) then
          Continue; // dono ainda vivo
        Dir := Base + SR.Name + '/';
        // processos que referenciam o diretorio (Xvfb -auth, dbus --address)
        // ou que o tem no ambiente (apps: XAUTHORITY/XDG_RUNTIME_DIR)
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

function TWDVirtualDisplay.AppRuntimeDir: String;
begin
  Result := FRuntimeDir + 'run';
end;

function TWDVirtualDisplay.PrepareHome: Boolean;
var
  Outp: String;
begin
  Result := True;
  if FHomeDir = '' then Exit;
  FHomeDir := ExcludeTrailingPathDelimiter(ExpandFileName(FHomeDir));
  if DirectoryExists(FHomeDir) then Exit;
  if not ForceDirectories(FHomeDir) then begin
    FLastError := 'Nao foi possivel criar o HOME ' + FHomeDir;
    Exit(False);
  end;
  fpChmod(FHomeDir, &700);
  if DirectoryExists('/etc/skel') then
    RunCommand('/bin/cp', ['-a', '/etc/skel/.', FHomeDir + '/'], Outp, [poStderrToOutPut]);
end;

procedure TWDVirtualDisplay.StartBus;
var
  Env: TStringList;
  Sock: String;
  i: Integer;
begin
  // bus de sessao privado; sem ele, o libdbus faria autolaunch por display
  // (tambem isolado), mas com um daemon que nao seria encerrado no Stop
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
      FBus.Execute;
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
  // dbus-daemon ausente/falhou: segue sem bus proprio
  KillProcessGroup(FBus);
  FreeAndNil(FBus);
end;

function TWDVirtualDisplay.BuildEnvironment: TStringList;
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

procedure TWDVirtualDisplay.Stop;
var
  i: Integer;
begin
  EnterCriticalSection(FAppsLock);
  try
    for i := FApps.Count - 1 downto 0 do begin
      KillProcessGroup(TProcess(FApps[i]));
      TProcess(FApps[i]).Free;
    end;
    FApps.Clear;
  finally
    LeaveCriticalSection(FAppsLock);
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

  // runtime contem Xauthority, log do X e o XDG_RUNTIME_DIR dos apps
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

function TWDVirtualDisplay.Running: Boolean;
begin
  Result := Assigned(FXServer) and FXServer.Running;
end;

function TWDVirtualDisplay.DisplayName: String;
begin
  Result := ':' + IntToStr(FDisplayNumber);
end;

function TWDVirtualDisplay.OpenConnection: PDisplay;
begin
  // XSetAuthorization e global na Xlib: serializa
  EnterCriticalSection(GXAuthLock);
  try
    XSetAuthorization(PChar(COOKIE_NAME), Length(COOKIE_NAME),
      @FCookie[0], SizeOf(FCookie));
    Result := XOpenDisplay(PChar(DisplayName));
    XSetAuthorization(nil, 0, nil, 0);
  finally
    LeaveCriticalSection(GXAuthLock);
  end;
end;

function TWDVirtualDisplay.LaunchApp(const ACommandLine: String;
  AExtraEnv: TStrings): TProcess;
var
  i: Integer;
  Env: TStringList;
begin
  Result := nil;
  if not Running or (Trim(ACommandLine) = '') then Exit;
  Env := BuildEnvironment;
  try
    if Assigned(AExtraEnv) then
      for i := 0 to AExtraEnv.Count - 1 do
        Env.Values[AExtraEnv.Names[i]] := AExtraEnv.ValueFromIndex[i];

    Result := TProcess.Create(nil);
    Result.Executable := '/bin/sh';
    Result.Parameters.Add('-c');
    Result.Parameters.Add(ACommandLine);
    Result.Environment := Env;
    if FHomeDir <> '' then Result.CurrentDirectory := FHomeDir;
    Result.Options := [];
    Result.OnForkEvent := @ForkSetSid;
    try
      Result.Execute;
    except
      on E: Exception do begin
        FLastError := 'Falha ao executar "' + ACommandLine + '": ' + E.Message;
        FreeAndNil(Result);
        Exit;
      end;
    end;
    EnterCriticalSection(FAppsLock);
    try
      FApps.Add(Result);
    finally
      LeaveCriticalSection(FAppsLock);
    end;
  finally
    Env.Free;
  end;
end;

function TWDVirtualDisplay.AnyAppRunning: Boolean;
var
  i: Integer;
begin
  Result := False;
  EnterCriticalSection(FAppsLock);
  try
    for i := 0 to FApps.Count - 1 do
      if TProcess(FApps[i]).Running then Exit(True);
  finally
    LeaveCriticalSection(FAppsLock);
  end;
end;

initialization
  InitCriticalSection(GXAuthLock);
  GReservedDisplays := TList.Create;

finalization
  GReservedDisplays.Free;
  DoneCriticalSection(GXAuthLock);

end.
