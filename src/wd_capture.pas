unit wd_capture;

{ Capture + input injection thread for ONE virtual display.

  Loop:
    1. Wait for the next frame (or until an input event arrives).
    2. Inject pending input via XTEST.
    3. Capture the screen with XShmGetImage, convert BGRX -> RGBA.
    4. XOR with the previous frame; find the changed band of rows;
       compress (zstd) only that band and send it to synced clients.
    5. New clients (or those that asked for a refresh) get a KEYFRAME of their own.

  The Xlib connection belongs exclusively to this thread. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, ctypes, BaseUnix, ipc, x, xlib, xutil, xshm, xfixes,
  wd_simd, wd_zstd, wd_xtest, wd_protocol, wd_xdisplay;

type
  TWDSendProc = procedure(Client: TObject; const Data: TBytes) of object;
  TWDLogProc = procedure(const Msg: String) of object;

  TWDStreamClient = class
  public
    Handle: TObject;      // transport object (e.g. TsyConnectedClient)
    Synced: Boolean;      // has received a keyframe and is following the deltas
    NeedKeyFrame: Boolean;
    CursorSerial: culong; // last cursor sent
  end;

  { TWDCaptureThread }

  TWDCaptureThread = class(TThread)
  private
    FDisplay: TWDVirtualDisplay;
    FSend: TWDSendProc;
    FLog: TWDLogProc;
    FMaxFPS: Integer;
    FCompressionLevel: Integer;

    FClients: TList;
    FClientsLock: TRTLCriticalSection;
    FInput: array of TWDInputEvent;
    FInputLock: TRTLCriticalSection;
    FWake: PRTLEvent;

    // X state (this thread only)
    FDpy: PDisplay;
    FRoot: TWindow;
    FHasXTest, FHasXFixes: Boolean;
    FScreenW, FScreenH: Integer;
    FShm: TXShmSegmentInfo;
    FXImg: PXImage;
    FSwapRB: Boolean;
    FCur, FLast, FDelta: PByte;
    FHaveLast: Boolean;
    FSeq: LongWord;
    FPtrX, FPtrY: Integer;
    FCursorMsg: TBytes;
    FCursorSerial: culong;
    FZstd: TWDZstdCompressor;
    // keyboard
    FSpareKeycodes: array of TKeyCode;
    FSpareNext: Integer;
    FRemapped: array of record Sym: TKeySym; Code: TKeyCode; end;
    FPressedKeys: array[0..255] of Boolean;
    FPressedButtons: array[0..15] of Boolean;
    FScr: PScreen;

    procedure Log(const S: String);
    function SetupX: Boolean;
    procedure TeardownX;
    function SetupImage: Boolean;
    procedure FreeImage;
    procedure CheckGeometry;
    procedure ProcessInput;
    procedure InjectKey(KeySym: TKeySym; Down: Boolean);
    function KeycodeFor(KeySym: TKeySym): TKeyCode;
    procedure ReleaseAll;
    function CaptureFrame: Boolean;
    procedure UpdatePointerAndCursor(out PointerMoved: Boolean);
    function BuildFrame(MsgType: Byte; Src: PByte; RowTop, RowCount: Integer): TBytes;
    function BuildPointerMsg: TBytes;
    procedure Tick;
  protected
    procedure Execute; override;
  public
    constructor Create(ADisplay: TWDVirtualDisplay; ASend: TWDSendProc;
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

const
  NoSymbol = 0;

{ TWDCaptureThread }

constructor TWDCaptureThread.Create(ADisplay: TWDVirtualDisplay;
  ASend: TWDSendProc; ALog: TWDLogProc);
begin
  FDisplay := ADisplay;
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
    FLog(Format('[%s] %s', [FDisplay.DisplayName, S]));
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

procedure TWDCaptureThread.CheckGeometry;
var
  RootRet: TWindow;
  gx, gy: cint;
  gw, gh, bw, depth: cuint;
  i: Integer;
begin
  // detects any size change (ours or from an xrandr inside the session)
  if XGetGeometry(FDpy, FRoot, @RootRet, @gx, @gy, @gw, @gh, @bw, @depth) = 0 then Exit;
  if (Integer(gw) = FScreenW) and (Integer(gh) = FScreenH) then Exit;
  FreeImage;
  FScreenW := gw;
  FScreenH := gh;
  if not SetupImage then begin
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

function TWDCaptureThread.SetupX: Boolean;
var
  Attr: TXWindowAttributes;
  evb, erb, maj, mn: cint;
  MinKC, MaxKC, PerCode, kc, j: cint;
  Map: PKeySym;
  Empty: Boolean;
begin
  Result := False;
  FDpy := FDisplay.OpenConnection;
  if FDpy = nil then begin
    Log('XOpenDisplay falhou');
    Exit;
  end;
  FRoot := DefaultRootWindow(FDpy);
  XGetWindowAttributes(FDpy, FRoot, @Attr);
  FScr := Attr.screen;
  FScreenW := Attr.width;
  FScreenH := Attr.height;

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

  FZstd := TWDZstdCompressor.Create(FCompressionLevel);
  Log(Format('Captura iniciada %dx%d, XTEST=%s, XFIXES=%s, teclas livres=%d',
    [FScreenW, FScreenH, BoolToStr(FHasXTest, True), BoolToStr(FHasXFixes, True),
     Length(FSpareKeycodes)]));
  Result := True;
end;

function TWDCaptureThread.SetupImage: Boolean;
var
  FrameSize: SizeUInt;
begin
  Result := False;
  // XShm: private segment, marked for removal as soon as it is attached
  FShm := Default(TXShmSegmentInfo);
  FXImg := XShmCreateImage(FDpy, DefaultVisualOfScreen(FScr),
    DefaultDepthOfScreen(FScr), ZPixmap, nil, @FShm, FScreenW, FScreenH);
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

  FrameSize := SizeUInt(FScreenW) * FScreenH * 4;
  FCur := GetMem(FrameSize);
  FLast := GetMem(FrameSize);
  FDelta := GetMem(FrameSize);
  FHaveLast := False;
  Result := True;
end;

procedure TWDCaptureThread.FreeImage;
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
  FreeMemAndNil(FCur);
  FreeMemAndNil(FLast);
  FreeMemAndNil(FDelta);
  FHaveLast := False;
end;

procedure TWDCaptureThread.TeardownX;
begin
  if Assigned(FDpy) then begin
    ReleaseAll;
    FreeImage;
    TWDVirtualDisplay.CloseConnection(FDpy);
    FDpy := nil;
  end;
  FreeImage;
  FreeAndNil(FZstd);
end;

function TWDCaptureThread.KeycodeFor(KeySym: TKeySym): TKeyCode;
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

procedure TWDCaptureThread.InjectKey(KeySym: TKeySym; Down: Boolean);
var
  KC: TKeyCode;
begin
  KC := KeycodeFor(KeySym);
  if KC = 0 then Exit;
  if not Down and not FPressedKeys[KC] then Exit;
  XTestFakeKeyEvent(FDpy, KC, Ord(Down), 0);
  FPressedKeys[KC] := Down;
end;

procedure TWDCaptureThread.ReleaseAll;
var
  i: Integer;
begin
  if not FHasXTest then Exit;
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
  if (Length(Batch) = 0) or not FHasXTest then Exit;

  for Ev in Batch do
    case Ev.Kind of
      ikMotion:
        XTestFakeMotionEvent(FDpy, -1,
          EnsureRangeInt(Ev.A, 0, FScreenW - 1),
          EnsureRangeInt(Ev.B, 0, FScreenH - 1), 0);
      ikButton:
        begin
          XTestFakeButtonEvent(FDpy, Ev.A, Ord(Ev.B <> 0), 0);
          FPressedButtons[Ev.A] := Ev.B <> 0;
        end;
      ikKey:
        InjectKey(TKeySym(Ev.A), Ev.B <> 0);
      ikReleaseAll:
        ReleaseAll;
    end;
  XFlush(FDpy);
end;

function TWDCaptureThread.CaptureFrame: Boolean;
var
  Row, LineSize: Integer;
begin
  // failure (e.g. the screen changed size between CheckGeometry and here): the
  // wd_xdisplay error handler absorbs the BadMatch; the next tick adjusts
  Result := XShmGetImage(FDpy, FRoot, FXImg, 0, 0, AllPlanes) <> 0;
  WDTakeLastXError(FDpy);
  if not Result then Exit;
  LineSize := FScreenW * 4;
  if FXImg^.bytes_per_line = LineSize then
    memcpy(FCur, FXImg^.data, SizeUInt(LineSize) * FScreenH)
  else
    for Row := 0 to FScreenH - 1 do
      memcpy(FCur + Row * LineSize, FXImg^.data + Row * FXImg^.bytes_per_line, LineSize);
  if FSwapRB then
    SwapRB_SetA(FCur, SizeInt(LineSize) * FScreenH, $FF);
end;

procedure TWDCaptureThread.UpdatePointerAndCursor(out PointerMoved: Boolean);
var
  RootRet, ChildRet: TWindow;
  rx, ry, wx, wy: cint;
  Mask: cuint;
  Img: PXFixesCursorImage;
  i, N: Integer;
  P: culong;
  A, R, G, B: Byte;
  Dst: PByte;
  Hdr: PWDFrameHeader;
begin
  PointerMoved := False;
  if XQueryPointer(FDpy, FRoot, @RootRet, @ChildRet, @rx, @ry, @wx, @wy, @Mask) then
    if (rx <> FPtrX) or (ry <> FPtrY) then begin
      FPtrX := rx;
      FPtrY := ry;
      PointerMoved := True;
    end;

  if not FHasXFixes then Exit;
  Img := XFixesGetCursorImage(FDpy);
  if Img = nil then Exit;
  try
    if (Img^.cursor_serial = FCursorSerial) and (Length(FCursorMsg) > 0) then Exit;
    FCursorSerial := Img^.cursor_serial;
    N := Img^.width * Img^.height;
    SetLength(FCursorMsg, WD_HEADER_SIZE + N * 4);
    Hdr := PWDFrameHeader(@FCursorMsg[0]);
    FillChar(Hdr^, WD_HEADER_SIZE, 0);
    Hdr^.MsgType := WD_MSG_CURSOR;
    Hdr^.Version := WD_PROTOCOL_VERSION;
    Hdr^.Width := Img^.width;
    Hdr^.Height := Img^.height;
    Hdr^.RectX := Img^.xhot;
    Hdr^.RectY := Img^.yhot;
    Hdr^.RawSize := N * 4;
    Dst := @FCursorMsg[WD_HEADER_SIZE];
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
  finally
    XFree(Img);
  end;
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
begin
  if ClientCount = 0 then Exit;   // nobody watching: don't spend CPU
  CheckGeometry;
  if Terminated or not CaptureFrame then Exit;
  UpdatePointerAndCursor(PointerMoved);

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

  if Changed then begin
    Inc(FSeq);
    DeltaMsg := BuildFrame(WD_MSG_XORDELTA, FDelta, Top, Bottom - Top + 1);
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
    if not SetupX then begin
      TeardownX;
      Exit;
    end;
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
    TeardownX;
  end;
end;

end.
