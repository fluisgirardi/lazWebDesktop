unit wd_capture;

{ Capture + input injection thread for ONE session screen (portable; the
  platform part is a TWDFrameSource from the session's TWDDesktopHost).

  Statistics: with the environment variable WEBDESKTOP_STATS=<seconds> the
  thread logs, every <seconds>, the frames per second and the average time
  of each stage (grab, XOR/band, zstd, send) and the bytes sent, to find
  where the time goes.

  Loop:
    1. Wait for the next frame (or until an input event arrives).
    2. Inject pending input.
    3. Grab the screen (RGBA).
    4. XOR with the previous frame; find the changed band of rows;
       compress (zstd) only that band and send it to synced clients.
    5. New clients (or those that asked for a refresh) get a KEYFRAME of their own.

  The frame source is created, used and freed by this thread only. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, wd_simd, wd_zstd, wd_protocol, wd_backend;

type
  TWDSendProc = procedure(Client: TObject; const Data: TBytes) of object;
  TWDLogProc = wd_backend.TWDLogProc;

  TWDStreamClient = class
  public
    Handle: TObject;      // transport object (e.g. TsyConnectedClient)
    Synced: Boolean;      // has received a keyframe and is following the deltas
    NeedKeyFrame: Boolean;
    CursorSerial: LongWord; // last cursor sent
  end;

  { TWDCaptureThread }

  TWDCaptureThread = class(TThread)
  private
    FHost: TWDDesktopHost;
    FSource: TWDFrameSource;
    FSend: TWDSendProc;
    FLog: TWDLogProc;
    FMaxFPS: Integer;
    FCompressionLevel: Integer;

    FClients: TList;
    FClientsLock: TRTLCriticalSection;
    FInput: array of TWDInputEvent;
    FInputLock: TRTLCriticalSection;
    FWake: PRTLEvent;

    // capture state (this thread only)
    FScreenW, FScreenH: Integer;
    FCur, FLast, FDelta: PByte;
    FHaveLast: Boolean;
    FSeq: LongWord;
    FPtrX, FPtrY: Integer;
    FCursorMsg: TBytes;
    FCursorSerial: LongWord;
    FZstd: TWDZstdCompressor;
    // statistics (WEBDESKTOP_STATS)
    FStatsEvery: Int64;     // microseconds, 0 = off
    FStatsStart: Int64;
    FStTicks, FStFrames: Integer;
    FStGrab, FStDelta, FStZstd, FStSend, FStTick: Int64;
    FStBytes, FStRows: Int64;
    FStMaxTick: Int64;
    procedure StatsReport;

    procedure Log(const S: String);
    procedure SourceLog(const S: String);
    function Setup: Boolean;
    procedure Teardown;
    function AllocBuffers: Boolean;
    procedure FreeBuffers;
    procedure CheckGeometry;
    procedure ProcessInput;
    procedure UpdatePointerAndCursor(out PointerMoved: Boolean);
    function BuildFrame(MsgType: Byte; Src: PByte; RowTop, RowCount: Integer): TBytes;
    function BuildPointerMsg: TBytes;
    procedure Tick;
  protected
    procedure Execute; override;
  public
    constructor Create(AHost: TWDDesktopHost; ASend: TWDSendProc;
      ALog: TWDLogProc = nil);
    destructor Destroy; override;
    procedure AddClient(AHandle: TObject);
    procedure RemoveClient(AHandle: TObject);
    function ClientCount: Integer;
    procedure RequestKeyFrame(AHandle: TObject);
    procedure PostInput(const Ev: TWDInputEvent);
    procedure Stop;
    { Current captured resolution (updated by the capture thread). }
    property ScreenWidth: Integer read FScreenW;
    property ScreenHeight: Integer read FScreenH;

    property MaxFPS: Integer read FMaxFPS write FMaxFPS;
    property CompressionLevel: Integer read FCompressionLevel write FCompressionLevel;
  end;

implementation

uses
  wd_utils;

{ TWDCaptureThread }

constructor TWDCaptureThread.Create(AHost: TWDDesktopHost;
  ASend: TWDSendProc; ALog: TWDLogProc);
begin
  FHost := AHost;
  FSend := ASend;
  FLog := ALog;
  FMaxFPS := 20;
  FCompressionLevel := 1;
  FClients := TList.Create;
  InitCriticalSection(FClientsLock);
  InitCriticalSection(FInputLock);
  FWake := RTLEventCreate;
  FreeOnTerminate := False;
  inherited Create(True);
end;

destructor TWDCaptureThread.Destroy;
var
  i: Integer;
begin
  Stop;
  WaitFor;
  for i := 0 to FClients.Count - 1 do
    TWDStreamClient(FClients[i]).Free;
  FClients.Free;
  DoneCriticalSection(FClientsLock);
  DoneCriticalSection(FInputLock);
  RTLEventDestroy(FWake);
  inherited Destroy;
end;

procedure TWDCaptureThread.Stop;
begin
  Terminate;
  RTLEventSetEvent(FWake);
end;

procedure TWDCaptureThread.Log(const S: String);
begin
  if Assigned(FLog) then
    FLog(Format('[%s] %s', [FHost.DisplayName, S]));
end;

procedure TWDCaptureThread.AddClient(AHandle: TObject);
var
  C: TWDStreamClient;
begin
  C := TWDStreamClient.Create;
  C.Handle := AHandle;
  C.NeedKeyFrame := True;
  EnterCriticalSection(FClientsLock);
  try
    FClients.Add(C);
  finally
    LeaveCriticalSection(FClientsLock);
  end;
  RTLEventSetEvent(FWake);
end;

procedure TWDCaptureThread.RemoveClient(AHandle: TObject);
var
  i: Integer;
  Ev: TWDInputEvent;
begin
  // blocks while a send to this client is in progress:
  // after returning, the thread no longer touches AHandle.
  EnterCriticalSection(FClientsLock);
  try
    for i := FClients.Count - 1 downto 0 do
      if TWDStreamClient(FClients[i]).Handle = AHandle then begin
        TWDStreamClient(FClients[i]).Free;
        FClients.Delete(i);
      end;
  finally
    LeaveCriticalSection(FClientsLock);
  end;
  Ev := Default(TWDInputEvent);
  Ev.Kind := ikReleaseAll;
  PostInput(Ev);
end;

function TWDCaptureThread.ClientCount: Integer;
begin
  EnterCriticalSection(FClientsLock);
  try
    Result := FClients.Count;
  finally
    LeaveCriticalSection(FClientsLock);
  end;
end;

procedure TWDCaptureThread.RequestKeyFrame(AHandle: TObject);
var
  i: Integer;
begin
  EnterCriticalSection(FClientsLock);
  try
    for i := 0 to FClients.Count - 1 do
      if (AHandle = nil) or (TWDStreamClient(FClients[i]).Handle = AHandle) then
        TWDStreamClient(FClients[i]).NeedKeyFrame := True;
  finally
    LeaveCriticalSection(FClientsLock);
  end;
  RTLEventSetEvent(FWake);
end;

procedure TWDCaptureThread.PostInput(const Ev: TWDInputEvent);
begin
  EnterCriticalSection(FInputLock);
  try
    SetLength(FInput, Length(FInput) + 1);
    FInput[High(FInput)] := Ev;
  finally
    LeaveCriticalSection(FInputLock);
  end;
  RTLEventSetEvent(FWake);
end;

procedure TWDCaptureThread.SourceLog(const S: String);
begin
  Log(S);
end;

function TWDCaptureThread.AllocBuffers: Boolean;
var
  FrameSize: SizeUInt;
begin
  FreeBuffers;
  FrameSize := SizeUInt(FScreenW) * FScreenH * 4;
  FCur := GetMem(FrameSize);
  FLast := GetMem(FrameSize);
  FDelta := GetMem(FrameSize);
  FHaveLast := False;
  Result := Assigned(FCur) and Assigned(FLast) and Assigned(FDelta);
end;

procedure TWDCaptureThread.FreeBuffers;
begin
  FreeMemAndNil(FCur);
  FreeMemAndNil(FLast);
  FreeMemAndNil(FDelta);
  FHaveLast := False;
end;

procedure TWDCaptureThread.StatsReport;
var
  Secs: Double;
  N: Integer;
begin
  Secs := (WDMicroTime - FStatsStart) / 1e6;
  if Secs <= 0 then Exit;
  N := FStTicks;
  if N = 0 then N := 1;
  Log(Format('stats %.1fs: %d ticks (%.1f/s), %d quadros com mudanca (%.1f/s), ' +
    'media ms: grab %.2f, xor %.2f, zstd %.2f, envio %.2f, tick %.2f (max %.1f); ' +
    '%.0f KB/s, %.0f linhas/quadro',
    [Secs, FStTicks, FStTicks / Secs, FStFrames, FStFrames / Secs,
     FStGrab / N / 1000, FStDelta / N / 1000, FStZstd / N / 1000,
     FStSend / N / 1000, FStTick / N / 1000, FStMaxTick / 1000,
     FStBytes / 1024 / Secs, FStRows / EnsureRangeInt(FStFrames, 1, MaxInt)]));
  FStatsStart := WDMicroTime;
  FStTicks := 0; FStFrames := 0;
  FStGrab := 0; FStDelta := 0; FStZstd := 0; FStSend := 0; FStTick := 0;
  FStBytes := 0; FStRows := 0; FStMaxTick := 0;
end;

function TWDCaptureThread.Setup: Boolean;
begin
  Result := False;
  FStatsEvery := Int64(StrToIntDef(GetEnvironmentVariable('WEBDESKTOP_STATS'), 0)) * 1000000;
  FStatsStart := WDMicroTime;
  FSource := FHost.CreateFrameSource(@SourceLog);
  if FSource = nil then begin
    Log('Backend sem fonte de captura');
    Exit;
  end;
  if not FSource.Open(FScreenW, FScreenH) then Exit;
  if not AllocBuffers then Exit;
  FZstd := TWDZstdCompressor.Create(FCompressionLevel);
  Result := True;
end;

procedure TWDCaptureThread.Teardown;
begin
  if Assigned(FSource) then begin
    FSource.Close;
    FreeAndNil(FSource);
  end;
  FreeBuffers;
  FreeAndNil(FZstd);
end;

procedure TWDCaptureThread.CheckGeometry;
var
  W, H, i: Integer;
begin
  if not FSource.QuerySize(W, H) then Exit;
  if (W = FScreenW) and (H = FScreenH) then Exit;
  FScreenW := W;
  FScreenH := H;
  if not FSource.SetCaptureSize(W, H) or not AllocBuffers then begin
    Log('Falha ao recriar a imagem de captura');
    Terminate;
    Exit;
  end;
  // everyone gets a keyframe with the new size
  EnterCriticalSection(FClientsLock);
  try
    for i := 0 to FClients.Count - 1 do
      TWDStreamClient(FClients[i]).NeedKeyFrame := True;
  finally
    LeaveCriticalSection(FClientsLock);
  end;
end;

procedure TWDCaptureThread.ProcessInput;
var
  Batch: array of TWDInputEvent;
  Ev: TWDInputEvent;
begin
  EnterCriticalSection(FInputLock);
  try
    Batch := FInput;
    FInput := nil;
  finally
    LeaveCriticalSection(FInputLock);
  end;
  if Length(Batch) = 0 then Exit;

  for Ev in Batch do
    case Ev.Kind of
      ikMotion:
        FSource.InjectMotion(EnsureRangeInt(Ev.A, 0, FScreenW - 1),
          EnsureRangeInt(Ev.B, 0, FScreenH - 1));
      ikButton:
        FSource.InjectButton(Ev.A, Ev.B <> 0);
      ikKey:
        FSource.InjectKey(LongWord(Ev.A), Ev.B <> 0);
      ikReleaseAll:
        FSource.ReleaseAll;
    end;
  FSource.FlushInput;
end;

procedure TWDCaptureThread.UpdatePointerAndCursor(out PointerMoved: Boolean);
var
  X, Y, N: Integer;
  Cur: TWDCursorImage;
  Hdr: PWDFrameHeader;
begin
  PointerMoved := False;
  if FSource.QueryPointer(X, Y) then
    if (X <> FPtrX) or (Y <> FPtrY) then begin
      FPtrX := X;
      FPtrY := Y;
      PointerMoved := True;
    end;

  if not FSource.CursorChanged(Cur) then Exit;
  Inc(FCursorSerial);
  N := Cur.Width * Cur.Height * 4;
  SetLength(FCursorMsg, WD_HEADER_SIZE + N);
  Hdr := PWDFrameHeader(@FCursorMsg[0]);
  FillChar(Hdr^, WD_HEADER_SIZE, 0);
  Hdr^.MsgType := WD_MSG_CURSOR;
  Hdr^.Version := WD_PROTOCOL_VERSION;
  Hdr^.Width := Cur.Width;
  Hdr^.Height := Cur.Height;
  Hdr^.RectX := Cur.HotX;
  Hdr^.RectY := Cur.HotY;
  Hdr^.RawSize := N;
  if N > 0 then Move(Cur.Pixels[0], FCursorMsg[WD_HEADER_SIZE], N);
end;

function TWDCaptureThread.BuildFrame(MsgType: Byte; Src: PByte;
  RowTop, RowCount: Integer): TBytes;
var
  Hdr: PWDFrameHeader;
  RawSize: SizeUInt;
  CSize: SizeInt;
begin
  Result := nil;
  RawSize := SizeUInt(FScreenW) * 4 * RowCount;
  FZstd.Level := FCompressionLevel;
  CSize := FZstd.Compress(Src + SizeUInt(RowTop) * FScreenW * 4, RawSize, Result, WD_HEADER_SIZE);
  if CSize < 0 then begin
    Result := nil;
    Exit;
  end;
  SetLength(Result, WD_HEADER_SIZE + CSize);
  Hdr := PWDFrameHeader(@Result[0]);
  Hdr^.MsgType := MsgType;
  Hdr^.Flags := WD_FLAG_ZSTD;
  Hdr^.Version := WD_PROTOCOL_VERSION;
  Hdr^.Width := FScreenW;
  Hdr^.Height := FScreenH;
  Hdr^.RectX := 0;
  Hdr^.RectY := RowTop;
  Hdr^.RectW := FScreenW;
  Hdr^.RectH := RowCount;
  Hdr^.RawSize := RawSize;
  Hdr^.PointerX := FPtrX;
  Hdr^.PointerY := FPtrY;
  Hdr^.Sequence := FSeq;
  Hdr^.TimeMs := LongWord(GetTickCount64);
end;

function TWDCaptureThread.BuildPointerMsg: TBytes;
var
  Hdr: PWDFrameHeader;
begin
  SetLength(Result, WD_HEADER_SIZE);
  Hdr := PWDFrameHeader(@Result[0]);
  FillChar(Hdr^, WD_HEADER_SIZE, 0);
  Hdr^.MsgType := WD_MSG_POINTER;
  Hdr^.Version := WD_PROTOCOL_VERSION;
  Hdr^.Width := FScreenW;
  Hdr^.Height := FScreenH;
  Hdr^.PointerX := FPtrX;
  Hdr^.PointerY := FPtrY;
  Hdr^.TimeMs := LongWord(GetTickCount64);
end;

procedure TWDCaptureThread.Tick;
var
  LineSize, Top, Bottom: Integer;
  Changed, PointerMoved, AnyNeedKey: Boolean;
  DeltaMsg, KeyMsg, PtrMsg: TBytes;
  i: Integer;
  C: TWDStreamClient;
  Tmp: PByte;
  T0, T1, T2, T3, T4: Int64;
begin
  if ClientCount = 0 then Exit;   // nobody watching: don't spend CPU
  T0 := WDMicroTime;
  CheckGeometry;
  if Terminated or not FSource.Grab(FCur) then Exit;
  UpdatePointerAndCursor(PointerMoved);
  T1 := WDMicroTime;

  LineSize := FScreenW * 4;
  Changed := False;
  Top := 0;
  Bottom := -1;
  if FHaveLast then begin
    memcpy(FDelta, FCur, SizeUInt(LineSize) * FScreenH);
    MemXorAuto(FDelta, FLast, SizeUInt(LineSize) * FScreenH);
    while (Top < FScreenH) and (MemSumAuto(FDelta + SizeUInt(Top) * LineSize, LineSize) = 0) do
      Inc(Top);
    if Top < FScreenH then begin
      Bottom := FScreenH - 1;
      while (Bottom > Top) and (MemSumAuto(FDelta + SizeUInt(Bottom) * LineSize, LineSize) = 0) do
        Dec(Bottom);
      Changed := True;
    end;
  end;

  T2 := WDMicroTime;
  if Changed then begin
    Inc(FSeq);
    DeltaMsg := BuildFrame(WD_MSG_XORDELTA, FDelta, Top, Bottom - Top + 1);
    Inc(FStFrames);
    Inc(FStRows, Bottom - Top + 1);
  end;

  EnterCriticalSection(FClientsLock);
  try
    AnyNeedKey := False;
    for i := 0 to FClients.Count - 1 do
      if TWDStreamClient(FClients[i]).NeedKeyFrame or
         not TWDStreamClient(FClients[i]).Synced then
        AnyNeedKey := True;
    if AnyNeedKey then
      KeyMsg := BuildFrame(WD_MSG_KEYFRAME, FCur, 0, FScreenH);
    if PointerMoved and not Changed then
      PtrMsg := BuildPointerMsg;
    T3 := WDMicroTime;
    Inc(FStBytes, Length(DeltaMsg) + Length(KeyMsg) + Length(PtrMsg));

    for i := 0 to FClients.Count - 1 do begin
      C := TWDStreamClient(FClients[i]);
      if (Length(FCursorMsg) > 0) and (C.CursorSerial <> FCursorSerial) then begin
        FSend(C.Handle, FCursorMsg);
        C.CursorSerial := FCursorSerial;
      end;
      if C.NeedKeyFrame or not C.Synced then begin
        if Length(KeyMsg) > 0 then begin
          FSend(C.Handle, KeyMsg);
          C.Synced := True;
          C.NeedKeyFrame := False;
        end;
      end
      else if Changed then begin
        if Length(DeltaMsg) > 0 then
          FSend(C.Handle, DeltaMsg)
        else
          C.NeedKeyFrame := True; // compression failure: resync
      end
      else if Length(PtrMsg) > 0 then
        FSend(C.Handle, PtrMsg);
    end;
  finally
    LeaveCriticalSection(FClientsLock);
  end;

  T4 := WDMicroTime;
  Inc(FStTicks);
  Inc(FStGrab, T1 - T0);
  Inc(FStDelta, T2 - T1);
  Inc(FStZstd, T3 - T2);
  Inc(FStSend, T4 - T3);
  Inc(FStTick, T4 - T0);
  if T4 - T0 > FStMaxTick then FStMaxTick := T4 - T0;
  if (FStatsEvery > 0) and (T4 - FStatsStart >= FStatsEvery) then StatsReport;

  // current frame becomes the reference
  Tmp := FLast;
  FLast := FCur;
  FCur := Tmp;
  FHaveLast := True;
end;

procedure TWDCaptureThread.Execute;
var
  Interval, Now_, Next, WaitMs: Int64;
begin
  try
    if not Setup then Exit;
    Next := GetTickCount64;
    while not Terminated do begin
      Now_ := GetTickCount64;
      WaitMs := Next - Now_;
      if WaitMs > 0 then begin
        RTLEventWaitFor(FWake, WaitMs);
        RTLEventResetEvent(FWake);
      end;
      if Terminated then Break;
      ProcessInput;

      Now_ := GetTickCount64;
      if Now_ < Next then Continue;
      Interval := 1000 div EnsureRangeInt(FMaxFPS, 1, 120);
      Inc(Next, Interval);
      if Next < Now_ then Next := Now_ + Interval; // running late: don't accumulate
      try
        Tick;
      except
        on E: Exception do
          Log('Erro no quadro: ' + E.Message + ' @ ' + BackTraceStrFunc(ExceptAddr));
      end;
    end;
  finally
    Teardown;
  end;
end;

end.
