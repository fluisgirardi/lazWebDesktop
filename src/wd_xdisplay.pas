unit wd_xdisplay;

{ Gerencia um servidor X virtual (Xvfb por padrao) e os processos da sessao
  que rodam dentro dele.

  - Escolhe um numero de display livre a partir de DisplayBase.
  - Gera um cookie MIT-MAGIC-COOKIE-1 proprio e um arquivo Xauthority por
    sessao (o display nao fica aberto para outros usuarios locais).
  - Processos da sessao rodam em um novo grupo de processos (setsid), assim
    Stop encerra a arvore inteira. }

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
    FAuthFile: String;
    FCookie: array[0..15] of Byte;
    FXServer: TProcess;
    FApps: TList;  // TProcess
    FAppsLock: TRTLCriticalSection;
    FLastError: String;
    procedure ForkSetSid(Sender: TObject);
    function PickDisplayNumber: Integer;
    procedure ReleaseDisplayNumber;
    procedure GenerateCookie;
    procedure WriteAuthFile;
    function WaitReady(TimeoutMs: Integer): Boolean;
    procedure KillProcessGroup(P: TProcess);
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
  end;

implementation

const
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
end;

destructor TWDVirtualDisplay.Destroy;
begin
  Stop;
  FApps.Free;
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
    Base := GetEnvironmentVariable('XDG_RUNTIME_DIR');
    if Base = '' then Base := GetTempDir(False);
    FRuntimeDir := IncludeTrailingPathDelimiter(Base) +
      Format('webdesktop-%d-%d', [fpGetPid, FDisplayNumber]);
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
  Result := True;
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

  if Assigned(FXServer) then begin
    KillProcessGroup(FXServer);
    FreeAndNil(FXServer);
  end;

  if (FAuthFile <> '') and FileExists(FAuthFile) then
    DeleteFile(FAuthFile);
  if FRuntimeDir <> '' then begin
    DeleteFile(FRuntimeDir + 'xserver.log');
    RemoveDir(FRuntimeDir);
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
  Env := TStringList.Create;
  try
    for i := 1 to GetEnvironmentVariableCount do
      Env.Add(GetEnvironmentString(i));
    Env.Values['DISPLAY'] := DisplayName;
    Env.Values['XAUTHORITY'] := FAuthFile;
    // nao vaza a sessao Wayland/X do host para dentro do desktop virtual
    i := Env.IndexOfName('WAYLAND_DISPLAY');
    if i >= 0 then Env.Delete(i);
    Env.Values['XDG_SESSION_TYPE'] := 'x11';
    Env.Values['GDK_BACKEND'] := 'x11';
    Env.Values['QT_QPA_PLATFORM'] := 'xcb';
    if Assigned(AExtraEnv) then
      for i := 0 to AExtraEnv.Count - 1 do
        Env.Values[AExtraEnv.Names[i]] := AExtraEnv.ValueFromIndex[i];

    Result := TProcess.Create(nil);
    Result.Executable := '/bin/sh';
    Result.Parameters.Add('-c');
    Result.Parameters.Add(ACommandLine);
    Result.Environment := Env;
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
