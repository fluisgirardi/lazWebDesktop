unit wd_dxgi;

{ Screen capture with DXGI Desktop Duplication (Windows 8+), used by the
  console backend (wd_capture_win.TWDWinConsoleSource). Windows only.

  FPC ships no Direct3D 11 / DXGI headers: the few COM interfaces needed are
  declared here by hand, in vtable order (methods that are never called are
  placeholders that only keep the order). d3d11.dll is loaded dynamically,
  so the program still starts where it is missing; the caller then falls
  back to GDI.

  One duplication per monitor (IDXGIOutput) of the adapter that owns the
  desktop; each one is copied into a BGRA image of the whole virtual screen
  at its position. AcquireNextFrame(0) returns at once when nothing changed,
  and only the dirty and moved rectangles of a frame are copied, so an idle
  screen costs almost nothing (GDI BitBlt copies the whole screen every
  time). The cursor is not in the image (it comes from GetCursorInfo, as
  with GDI).

  Duplication is lost on desktop switches (UAC, lock screen, Ctrl+Alt+Del),
  mode changes and full-screen exclusive apps (DXGI_ERROR_ACCESS_LOST): it is
  recreated on the next frames; while the secure desktop is shown there is
  no image (as with GDI).

  Must be created, used and freed by one thread (the capture thread), which
  must be per-monitor DPI aware (DuplicateOutput fails otherwise).

  TWDSharedSurfaceReader (hidden desktop backend): reads a window's DWM
  redirection surface through DwmGetDxSharedSurface (undocumented user32
  export) + ID3D11Device.OpenSharedResource. Measured in a VirtualBox VM:
  0.6-0.8 ms per window against 33-60 ms for PrintWindow(PW_RENDERFULLCONTENT),
  and it works for windows on a hidden desktop (Windows.Graphics.Capture
  does not: CreateCaptureSession fails there). Limits: the surface holds
  the window's own drawing only, not the frame DWM draws (title bar,
  borders); windows without a redirection surface (DirectComposition /
  WinUI, e.g. the Windows 11 Notepad) make the call fail, so the caller
  falls back to PrintWindow for them. }

{$mode objfpc}{$H+}
{$PACKRECORDS C}
{$INTERFACES COM}

interface

{$IFDEF WINDOWS}

uses
  Classes, SysUtils, Windows;

type
  TWDDxgiLog = procedure(const S: String) of object;

  TWDDxgiOutput = record
    Dupl: IUnknown;           // IDXGIOutputDuplication
    Staging: IUnknown;        // ID3D11Texture2D (CPU readable)
    Desk: TRect;              // position on the virtual screen
    W, H: Integer;
    Name: String;
  end;

  TWDDxgiMove = record
    Src: TPoint;
    Dst: TRect;
  end;

  { TWDDxgiCapture }

  TWDDxgiCapture = class
  private
    FLog: TWDDxgiLog;
    FDevice: IUnknown;          // ID3D11Device
    FContext: IUnknown;         // ID3D11DeviceContext
    FOutputs: array of TWDDxgiOutput;
    FVX, FVY, FW, FH: Integer;  // virtual screen
    FFrame: PByte;              // BGRA, FW x FH, stride FW*4
    FRects: array of TRect;
    FMoves: array of TWDDxgiMove;
    FLostSince: QWord;
    FLastError: String;
    procedure Log(const S: String);
    function CreateDevice: Boolean;
    function CreateOutputs: Boolean;
    procedure FreeOutputs;
    function CopyRect(AIdx: Integer; AMap: Pointer; APitch: Integer;
      const R: TRect): Boolean;
    procedure GrabOutput(AIdx: Integer; out AChanged, ALost: Boolean);
  public
    constructor Create(ALog: TWDDxgiLog);
    destructor Destroy; override;
    { Prepares duplication of every monitor of the virtual screen
      (AVX, AVY, AW, AH: SM_XVIRTUALSCREEN..). False = not available
      (LastError tells why): use GDI. }
    function Open(AVX, AVY, AW, AH: Integer): Boolean;
    procedure Close;
    { Updates the internal image and copies it into Dst (BGRA, stride
      W*4). False = no image this time (secure desktop, being recreated). }
    function Grab(Dst: PByte): Boolean;
    property LastError: String read FLastError;
  end;

  { Result of TWDSharedSurfaceReader.CopyRect. }
  TWDSharedResult = (wsrOk,
    wsrNoSurface,   // the window has no shared surface: never will (WinUI...)
    wsrRetry);      // not this time (size changing, GPU error): try again later

  TWDSharedEntry = record
    Wnd: HWND;
    Handle: THandle;
    Tex, Staging: IUnknown;
    W, H: Integer;
    Used: Boolean;
  end;

  { TWDSharedSurfaceReader }

  TWDSharedSurfaceReader = class
  private
    FDevice, FContext: IUnknown;
    FTried, FOk: Boolean;
    FEntries: array of TWDSharedEntry;
    FLastError: String;
    function EnsureDevice: Boolean;
    function EntryIndex(H: HWND): Integer;
  public
    destructor Destroy; override;
    { False if Direct3D 11 or DwmGetDxSharedSurface is missing. }
    function Available: Boolean;
    { Copies rectangle R (window coordinates, i.e. relative to
      GetWindowRect's top-left) of window H's surface into Dst, a BGRA image
      of AW x AH pixels (stride AW*4) laid out in the same coordinates. }
    function CopyRect(H: HWND; const R: TRect; Dst: PByte; AW, AH: Integer): TWDSharedResult;
    { Frame bracketing: entries of windows not used between BeginFrame and
      EndFrame are released. }
    procedure BeginFrame;
    procedure EndFrame;
    property LastError: String read FLastError;
  end;

{$ENDIF}

implementation

{$IFDEF WINDOWS}

uses
  Math;

const
  D3D_DRIVER_TYPE_HARDWARE = 1;
  D3D11_SDK_VERSION = 7;
  D3D11_CREATE_DEVICE_BGRA_SUPPORT = $20;
  DXGI_FORMAT_B8G8R8A8_UNORM = 87;
  D3D11_USAGE_STAGING = 3;
  D3D11_CPU_ACCESS_READ = $20000;
  D3D11_MAP_READ = 1;

  DXGI_ERROR_ACCESS_LOST  = HRESULT($887A0026);
  DXGI_ERROR_WAIT_TIMEOUT = HRESULT($887A0027);
  DXGI_ERROR_UNSUPPORTED  = HRESULT($887A0004);
  DXGI_ERROR_NOT_CURRENTLY_AVAILABLE = HRESULT($887A0022);
  DXGI_ERROR_SESSION_DISCONNECTED = HRESULT($887A0028);

  DXGI_MODE_ROTATION_UNSPECIFIED = 0;
  DXGI_MODE_ROTATION_IDENTITY = 1;

  IID_IDXGIDevice: TGUID = '{54EC77FA-1377-44E6-8C32-88FD5F44C84C}';
  IID_IDXGIOutput1: TGUID = '{00CDDEA8-939B-4B83-A340-A685226666CC}';
  IID_ID3D11Texture2D: TGUID = '{6F15AAF2-D208-4E89-9AB4-489535D34F9C}';

type
  TDXGI_OUTPUT_DESC = record
    DeviceName: array[0..31] of WideChar;
    DesktopCoordinates: TRect;
    AttachedToDesktop: BOOL;
    Rotation: UINT;
    Monitor: THandle;
  end;

  TDXGI_RATIONAL = record
    Numerator, Denominator: UINT;
  end;

  TDXGI_MODE_DESC = record
    Width, Height: UINT;
    RefreshRate: TDXGI_RATIONAL;
    Format: UINT;
    ScanlineOrdering: UINT;
    Scaling: UINT;
  end;

  TDXGI_OUTDUPL_DESC = record
    ModeDesc: TDXGI_MODE_DESC;
    Rotation: UINT;
    DesktopImageInSystemMemory: BOOL;
  end;

  TDXGI_OUTDUPL_POINTER_POSITION = record
    Position: TPoint;
    Visible: BOOL;
  end;

  TDXGI_OUTDUPL_FRAME_INFO = record
    LastPresentTime: Int64;
    LastMouseUpdateTime: Int64;
    AccumulatedFrames: UINT;
    RectsCoalesced: BOOL;
    ProtectedContentMaskedOut: BOOL;
    PointerPosition: TDXGI_OUTDUPL_POINTER_POSITION;
    TotalMetadataBufferSize: UINT;
    PointerShapeBufferSize: UINT;
  end;

  TD3D11_TEXTURE2D_DESC = record
    Width, Height, MipLevels, ArraySize: UINT;
    Format: UINT;
    SampleCount, SampleQuality: UINT;
    Usage: UINT;
    BindFlags, CPUAccessFlags, MiscFlags: UINT;
  end;

  TD3D11_MAPPED_SUBRESOURCE = record
    pData: Pointer;
    RowPitch, DepthPitch: UINT;
  end;

  { --- DXGI (dxgi.h / dxgi1_2.h order) --- }

  IDXGIObject = interface(IUnknown)
    ['{AEC22FB8-76F3-4639-9BE0-28EB43A67A2E}']
    procedure _SetPrivateData; stdcall;
    procedure _SetPrivateDataInterface; stdcall;
    procedure _GetPrivateData; stdcall;
    procedure _GetParent; stdcall;
  end;

  IDXGIOutput = interface(IDXGIObject)
    ['{AE02EEDB-C735-4690-8D52-5A8DC20213AA}']
    function GetDesc(out pDesc: TDXGI_OUTPUT_DESC): HRESULT; stdcall;
    procedure _GetDisplayModeList; stdcall;
    procedure _FindClosestMatchingMode; stdcall;
    procedure _WaitForVBlank; stdcall;
    procedure _TakeOwnership; stdcall;
    procedure _ReleaseOwnership; stdcall;
    procedure _GetGammaControlCapabilities; stdcall;
    procedure _SetGammaControl; stdcall;
    procedure _GetGammaControl; stdcall;
    procedure _SetDisplaySurface; stdcall;
    procedure _GetDisplaySurfaceData; stdcall;
    procedure _GetFrameStatistics; stdcall;
  end;

  IDXGIOutputDuplication = interface(IDXGIObject)
    ['{191CFAC3-A341-470D-B26E-A864F428319C}']
    procedure GetDesc(out pDesc: TDXGI_OUTDUPL_DESC); stdcall;
    function AcquireNextFrame(TimeoutInMilliseconds: UINT;
      out pFrameInfo: TDXGI_OUTDUPL_FRAME_INFO; out ppDesktopResource: IUnknown): HRESULT; stdcall;
    function GetFrameDirtyRects(DirtyRectsBufferSize: UINT; pDirtyRectsBuffer: Pointer;
      out pDirtyRectsBufferSizeRequired: UINT): HRESULT; stdcall;
    function GetFrameMoveRects(MoveRectsBufferSize: UINT; pMoveRectBuffer: Pointer;
      out pMoveRectsBufferSizeRequired: UINT): HRESULT; stdcall;
    procedure _GetFramePointerShape; stdcall;
    procedure _MapDesktopSurface; stdcall;
    procedure _UnMapDesktopSurface; stdcall;
    function ReleaseFrame: HRESULT; stdcall;
  end;

  IDXGIOutput1 = interface(IDXGIOutput)
    ['{00CDDEA8-939B-4B83-A340-A685226666CC}']
    procedure _GetDisplayModeList1; stdcall;
    procedure _FindClosestMatchingMode1; stdcall;
    procedure _GetDisplaySurfaceData1; stdcall;
    function DuplicateOutput(pDevice: IUnknown;
      out ppOutputDuplication: IDXGIOutputDuplication): HRESULT; stdcall;
  end;

  IDXGIAdapter = interface(IDXGIObject)
    ['{2411E7E1-12AC-4CCF-BD14-9798E8534DC0}']
    function EnumOutputs(Output: UINT; out ppOutput: IDXGIOutput): HRESULT; stdcall;
    procedure _GetDesc; stdcall;
    procedure _CheckInterfaceSupport; stdcall;
  end;

  IDXGIDevice = interface(IDXGIObject)
    ['{54EC77FA-1377-44E6-8C32-88FD5F44C84C}']
    function GetAdapter(out pAdapter: IDXGIAdapter): HRESULT; stdcall;
    procedure _CreateSurface; stdcall;
    procedure _QueryResourceResidency; stdcall;
    procedure _SetGPUThreadPriority; stdcall;
    procedure _GetGPUThreadPriority; stdcall;
  end;

  { --- Direct3D 11 (d3d11.h order) --- }

  ID3D11Device = interface(IUnknown)
    ['{DB6F6DDB-AC77-4E88-8253-819DF9BBF140}']
    procedure _CreateBuffer; stdcall;                 // 3
    procedure _CreateTexture1D; stdcall;
    function CreateTexture2D(const pDesc: TD3D11_TEXTURE2D_DESC; pInitialData: Pointer;
      out ppTexture2D: IUnknown): HRESULT; stdcall;   // 5
    procedure _CreateTexture3D; stdcall;
    procedure _CreateShaderResourceView; stdcall;
    procedure _CreateUnorderedAccessView; stdcall;
    procedure _CreateRenderTargetView; stdcall;
    procedure _CreateDepthStencilView; stdcall;       // 10
    procedure _CreateInputLayout; stdcall;
    procedure _CreateVertexShader; stdcall;
    procedure _CreateGeometryShader; stdcall;
    procedure _CreateGeometryShaderWithStreamOutput; stdcall;
    procedure _CreatePixelShader; stdcall;            // 15
    procedure _CreateHullShader; stdcall;
    procedure _CreateDomainShader; stdcall;
    procedure _CreateComputeShader; stdcall;
    procedure _CreateClassLinkage; stdcall;
    procedure _CreateBlendState; stdcall;             // 20
    procedure _CreateDepthStencilState; stdcall;
    procedure _CreateRasterizerState; stdcall;
    procedure _CreateSamplerState; stdcall;
    procedure _CreateQuery; stdcall;
    procedure _CreatePredicate; stdcall;              // 25
    procedure _CreateCounter; stdcall;
    procedure _CreateDeferredContext; stdcall;
    function OpenSharedResource(hResource: THandle; const ReturnedInterface: TGUID;
      out ppResource: IUnknown): HRESULT; stdcall;    // 28
  end;

  ID3D11Texture2D = interface(IUnknown)
    ['{6F15AAF2-D208-4E89-9AB4-489535D34F9C}']
    procedure _GetDevice; stdcall;
    procedure _GetPrivateData; stdcall;
    procedure _SetPrivateData; stdcall;
    procedure _SetPrivateDataInterface; stdcall;
    procedure _GetType; stdcall;
    procedure _SetEvictionPriority; stdcall;
    procedure _GetEvictionPriority; stdcall;
    procedure GetDesc(out pDesc: TD3D11_TEXTURE2D_DESC); stdcall;
  end;

  ID3D11DeviceContext = interface(IUnknown)
    ['{C0BFA96C-E089-44FB-8EAF-26F8796190DA}']
    // ID3D11DeviceChild
    procedure _GetDevice; stdcall;
    procedure _GetPrivateData; stdcall;
    procedure _SetPrivateData; stdcall;
    procedure _SetPrivateDataInterface; stdcall;
    // ID3D11DeviceContext
    procedure _VSSetConstantBuffers; stdcall;      // 0
    procedure _PSSetShaderResources; stdcall;
    procedure _PSSetShader; stdcall;
    procedure _PSSetSamplers; stdcall;
    procedure _VSSetShader; stdcall;
    procedure _DrawIndexed; stdcall;               // 5
    procedure _Draw; stdcall;
    function Map(pResource: Pointer; Subresource: UINT; MapType: UINT; MapFlags: UINT;
      out pMappedResource: TD3D11_MAPPED_SUBRESOURCE): HRESULT; stdcall;  // 7
    procedure Unmap(pResource: Pointer; Subresource: UINT); stdcall;    // 8
    procedure _PSSetConstantBuffers; stdcall;
    procedure _IASetInputLayout; stdcall;          // 10
    procedure _IASetVertexBuffers; stdcall;
    procedure _IASetIndexBuffer; stdcall;
    procedure _DrawIndexedInstanced; stdcall;
    procedure _DrawInstanced; stdcall;
    procedure _GSSetConstantBuffers; stdcall;      // 15
    procedure _GSSetShader; stdcall;
    procedure _IASetPrimitiveTopology; stdcall;
    procedure _VSSetShaderResources; stdcall;
    procedure _VSSetSamplers; stdcall;
    procedure _Begin; stdcall;                     // 20
    procedure _End; stdcall;
    procedure _GetData; stdcall;
    procedure _SetPredication; stdcall;
    procedure _GSSetShaderResources; stdcall;
    procedure _GSSetSamplers; stdcall;             // 25
    procedure _OMSetRenderTargets; stdcall;
    procedure _OMSetRenderTargetsAndUnorderedAccessViews; stdcall;
    procedure _OMSetBlendState; stdcall;
    procedure _OMSetDepthStencilState; stdcall;
    procedure _SOSetTargets; stdcall;              // 30
    procedure _DrawAuto; stdcall;
    procedure _DrawIndexedInstancedIndirect; stdcall;
    procedure _DrawInstancedIndirect; stdcall;
    procedure _Dispatch; stdcall;
    procedure _DispatchIndirect; stdcall;          // 35
    procedure _RSSetState; stdcall;
    procedure _RSSetViewports; stdcall;
    procedure _RSSetScissorRects; stdcall;
    procedure _CopySubresourceRegion; stdcall;     // 39
    procedure CopyResource(pDstResource, pSrcResource: Pointer); stdcall;  // 40
  end;

  TD3D11CreateDevice = function(pAdapter: Pointer; DriverType: UINT; Software: HMODULE;
    Flags: UINT; pFeatureLevels: Pointer; FeatureLevels: UINT; SDKVersion: UINT;
    out ppDevice: ID3D11Device; pFeatureLevel: PUINT;
    out ppImmediateContext: ID3D11DeviceContext): HRESULT; stdcall;

var
  GD3D11: HMODULE = 0;
  GD3D11Tried: Boolean = False;
  GD3D11CreateDevice: TD3D11CreateDevice = nil;

function LoadD3D11: Boolean;
begin
  // only capture threads call this; a race just loads the library twice
  if not GD3D11Tried then begin
    GD3D11 := LoadLibrary('d3d11.dll');
    if GD3D11 <> 0 then
      Pointer(GD3D11CreateDevice) := GetProcAddress(GD3D11, 'D3D11CreateDevice');
    GD3D11Tried := True;
  end;
  Result := Assigned(GD3D11CreateDevice);
end;

function HResultStr(H: HRESULT): String;
begin
  Result := Format('0x%.8x', [LongWord(H)]);
  case H of
    DXGI_ERROR_ACCESS_LOST: Result := Result + ' (ACCESS_LOST)';
    DXGI_ERROR_UNSUPPORTED: Result := Result + ' (UNSUPPORTED)';
    DXGI_ERROR_NOT_CURRENTLY_AVAILABLE: Result := Result + ' (NOT_CURRENTLY_AVAILABLE: limite de duplicacoes)';
    DXGI_ERROR_SESSION_DISCONNECTED: Result := Result + ' (SESSION_DISCONNECTED)';
    HRESULT($80070005): Result := Result + ' (E_ACCESSDENIED: desktop seguro?)';
  end;
end;

{ TWDSharedSurfaceReader }

type
  TDwmGetDxSharedSurface = function(h: HWND; out phSurface: THandle;
    pAdapterLuid: Pointer; pFmtWindow, pPresentFlags: PULONG;
    pWin32kUpdateId: PUInt64): BOOL; stdcall;

var
  GSharedFn: TDwmGetDxSharedSurface = nil;
  GSharedTried: Boolean = False;

const
  DXGI_FORMAT_B8G8R8X8_UNORM = 88;

destructor TWDSharedSurfaceReader.Destroy;
var
  i: Integer;
begin
  for i := 0 to High(FEntries) do begin
    FEntries[i].Staging := nil;
    FEntries[i].Tex := nil;
  end;
  FEntries := nil;
  FContext := nil;
  FDevice := nil;
  inherited Destroy;
end;

function TWDSharedSurfaceReader.EnsureDevice: Boolean;
var
  Dev: ID3D11Device;
  Ctx: ID3D11DeviceContext;
  H: HRESULT;
begin
  if FTried then Exit(FOk);
  FTried := True;
  FOk := False;
  if not GSharedTried then begin
    Pointer(GSharedFn) := GetProcAddress(GetModuleHandle('user32.dll'), 'DwmGetDxSharedSurface');
    GSharedTried := True;
  end;
  if not Assigned(GSharedFn) then begin
    FLastError := 'DwmGetDxSharedSurface nao existe neste Windows';
    Exit(False);
  end;
  if not LoadD3D11 then begin
    FLastError := 'd3d11.dll indisponivel';
    Exit(False);
  end;
  H := GD3D11CreateDevice(nil, D3D_DRIVER_TYPE_HARDWARE, 0,
    D3D11_CREATE_DEVICE_BGRA_SUPPORT, nil, 0, D3D11_SDK_VERSION, Dev, nil, Ctx);
  if Failed(H) then begin
    FLastError := 'D3D11CreateDevice falhou: ' + HResultStr(H);
    Exit(False);
  end;
  FDevice := Dev;
  FContext := Ctx;
  FOk := True;
  Result := True;
end;

function TWDSharedSurfaceReader.Available: Boolean;
begin
  Result := EnsureDevice;
end;

function TWDSharedSurfaceReader.EntryIndex(H: HWND): Integer;
var
  i: Integer;
begin
  for i := 0 to High(FEntries) do
    if FEntries[i].Wnd = H then Exit(i);
  Result := Length(FEntries);
  SetLength(FEntries, Result + 1);
  FEntries[Result] := Default(TWDSharedEntry);
  FEntries[Result].Wnd := H;
end;

procedure TWDSharedSurfaceReader.BeginFrame;
var
  i: Integer;
begin
  for i := 0 to High(FEntries) do FEntries[i].Used := False;
end;

procedure TWDSharedSurfaceReader.EndFrame;
var
  i: Integer;
begin
  for i := High(FEntries) downto 0 do
    if not FEntries[i].Used then begin
      FEntries[i].Staging := nil;
      FEntries[i].Tex := nil;
      Delete(FEntries, i, 1);
    end;
end;

function TWDSharedSurfaceReader.CopyRect(H: HWND; const R: TRect; Dst: PByte;
  AW, AH: Integer): TWDSharedResult;
var
  Hs: THandle;
  Luid: Int64;
  Fmt, Flags: ULONG;
  Upd: UInt64;
  k, X0, Y0, X1, Y1, Y: Integer;
  T2: ID3D11Texture2D;
  D: TD3D11_TEXTURE2D_DESC;
  Tex, Stg: IUnknown;
  M: TD3D11_MAPPED_SUBRESOURCE;
  HR: HRESULT;
begin
  Result := wsrRetry;
  if not EnsureDevice then Exit(wsrNoSurface);
  Hs := 0;
  // no redirection surface (DirectComposition/WinUI windows): it fails
  if not GSharedFn(H, Hs, @Luid, @Fmt, @Flags, @Upd) or (Hs = 0) then
    Exit(wsrNoSurface);
  k := EntryIndex(H);
  FEntries[k].Used := True;
  if (FEntries[k].Handle <> Hs) or (FEntries[k].Tex = nil) then begin
    // new window or the surface was recreated (resize)
    FEntries[k].Staging := nil;
    FEntries[k].Tex := nil;
    FEntries[k].Handle := 0;
    HR := ID3D11Device(FDevice).OpenSharedResource(Hs, IID_ID3D11Texture2D, Tex);
    if Failed(HR) then begin
      FLastError := 'OpenSharedResource: ' + HResultStr(HR);
      Exit;
    end;
    if Tex.QueryInterface(IID_ID3D11Texture2D, T2) <> S_OK then Exit;
    T2.GetDesc(D);
    if not (D.Format in [DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_FORMAT_B8G8R8X8_UNORM]) then
      Exit(wsrNoSurface);
    D.MipLevels := 1; D.ArraySize := 1; D.SampleCount := 1; D.SampleQuality := 0;
    D.Usage := D3D11_USAGE_STAGING; D.BindFlags := 0;
    D.CPUAccessFlags := D3D11_CPU_ACCESS_READ; D.MiscFlags := 0;
    HR := ID3D11Device(FDevice).CreateTexture2D(D, nil, Stg);
    if Failed(HR) then begin
      FLastError := 'CreateTexture2D: ' + HResultStr(HR);
      Exit;
    end;
    FEntries[k].Tex := Tex;
    FEntries[k].Staging := Stg;
    FEntries[k].Handle := Hs;
    FEntries[k].W := D.Width;
    FEntries[k].H := D.Height;
  end;
  // the surface is laid out like the window rect; a different size means
  // the window is being resized: not this frame
  if (FEntries[k].W <> AW) or (FEntries[k].H <> AH) then Exit(wsrRetry);
  X0 := Max(R.Left, 0); Y0 := Max(R.Top, 0);
  X1 := Min(R.Right, AW); Y1 := Min(R.Bottom, AH);
  if (X1 <= X0) or (Y1 <= Y0) then Exit(wsrOk);
  ID3D11DeviceContext(FContext).CopyResource(Pointer(FEntries[k].Staging),
    Pointer(FEntries[k].Tex));
  HR := ID3D11DeviceContext(FContext).Map(Pointer(FEntries[k].Staging), 0,
    D3D11_MAP_READ, 0, M);
  if Failed(HR) then begin
    FLastError := 'Map: ' + HResultStr(HR);
    Exit;
  end;
  try
    for Y := Y0 to Y1 - 1 do
      Move((PByte(M.pData) + SizeInt(Y) * M.RowPitch + X0 * 4)^,
        (Dst + (SizeInt(Y) * AW + X0) * 4)^, (X1 - X0) * 4);
  finally
    ID3D11DeviceContext(FContext).Unmap(Pointer(FEntries[k].Staging), 0);
  end;
  Result := wsrOk;
end;

{ TWDDxgiCapture }

constructor TWDDxgiCapture.Create(ALog: TWDDxgiLog);
begin
  inherited Create;
  FLog := ALog;
end;

destructor TWDDxgiCapture.Destroy;
begin
  Close;
  inherited Destroy;
end;

procedure TWDDxgiCapture.Log(const S: String);
begin
  if Assigned(FLog) then FLog(S);
end;

function TWDDxgiCapture.CreateDevice: Boolean;
var
  Dev: ID3D11Device;
  Ctx: ID3D11DeviceContext;
  H: HRESULT;
begin
  Result := False;
  if not LoadD3D11 then begin
    FLastError := 'd3d11.dll indisponivel';
    Exit;
  end;
  H := GD3D11CreateDevice(nil, D3D_DRIVER_TYPE_HARDWARE, 0,
    D3D11_CREATE_DEVICE_BGRA_SUPPORT, nil, 0, D3D11_SDK_VERSION, Dev, nil, Ctx);
  if Failed(H) then begin
    FLastError := 'D3D11CreateDevice falhou: ' + HResultStr(H);
    Exit;
  end;
  FDevice := Dev;
  FContext := Ctx;
  Result := True;
end;

procedure TWDDxgiCapture.FreeOutputs;
var
  i: Integer;
begin
  for i := 0 to High(FOutputs) do begin
    FOutputs[i].Staging := nil;
    FOutputs[i].Dupl := nil;
  end;
  FOutputs := nil;
end;

function TWDDxgiCapture.CreateOutputs: Boolean;
var
  DxDev: IDXGIDevice;
  Adapter: IDXGIAdapter;
  Output: IDXGIOutput;
  Output1: IDXGIOutput1;
  Dupl: IDXGIOutputDuplication;
  ODesc: TDXGI_OUTPUT_DESC;
  DDesc: TDXGI_OUTDUPL_DESC;
  TDesc: TD3D11_TEXTURE2D_DESC;
  Tex: IUnknown;
  H: HRESULT;
  i, n: Integer;
begin
  Result := False;
  FreeOutputs;
  if FDevice.QueryInterface(IID_IDXGIDevice, DxDev) <> S_OK then begin
    FLastError := 'IDXGIDevice indisponivel';
    Exit;
  end;
  H := DxDev.GetAdapter(Adapter);
  if Failed(H) then begin
    FLastError := 'GetAdapter falhou: ' + HResultStr(H);
    Exit;
  end;
  i := 0;
  while Adapter.EnumOutputs(i, Output) = S_OK do begin
    Inc(i);
    if Failed(Output.GetDesc(ODesc)) or not ODesc.AttachedToDesktop then Continue;
    if Output.QueryInterface(IID_IDXGIOutput1, Output1) <> S_OK then begin
      FLastError := 'IDXGIOutput1 indisponivel (Windows 8+ necessario)';
      FreeOutputs;
      Exit;
    end;
    H := Output1.DuplicateOutput(FDevice, Dupl);
    if Failed(H) then begin
      FLastError := 'DuplicateOutput falhou: ' + HResultStr(H);
      FreeOutputs;
      Exit;
    end;
    Dupl.GetDesc(DDesc);
    if not (DDesc.Rotation in [DXGI_MODE_ROTATION_UNSPECIFIED, DXGI_MODE_ROTATION_IDENTITY]) then begin
      FLastError := 'monitor girado: nao suportado pela captura DXGI';
      FreeOutputs;
      Exit;
    end;
    TDesc := Default(TD3D11_TEXTURE2D_DESC);
    TDesc.Width := DDesc.ModeDesc.Width;
    TDesc.Height := DDesc.ModeDesc.Height;
    TDesc.MipLevels := 1;
    TDesc.ArraySize := 1;
    TDesc.Format := DXGI_FORMAT_B8G8R8A8_UNORM;
    TDesc.SampleCount := 1;
    TDesc.Usage := D3D11_USAGE_STAGING;
    TDesc.CPUAccessFlags := D3D11_CPU_ACCESS_READ;
    H := ID3D11Device(FDevice).CreateTexture2D(TDesc, nil, Tex);
    if Failed(H) then begin
      FLastError := 'CreateTexture2D falhou: ' + HResultStr(H);
      FreeOutputs;
      Exit;
    end;
    n := Length(FOutputs);
    SetLength(FOutputs, n + 1);
    FOutputs[n].Dupl := Dupl;
    FOutputs[n].Staging := Tex;
    FOutputs[n].Desk := ODesc.DesktopCoordinates;
    FOutputs[n].W := DDesc.ModeDesc.Width;
    FOutputs[n].H := DDesc.ModeDesc.Height;
    FOutputs[n].Name := String(UnicodeString(PWideChar(@ODesc.DeviceName[0])));
    Dupl := nil;
    Tex := nil;
    Output1 := nil;
  end;
  if Length(FOutputs) = 0 then begin
    FLastError := 'nenhum monitor no adaptador do desktop';
    Exit;
  end;
  Result := True;
end;

function TWDDxgiCapture.Open(AVX, AVY, AW, AH: Integer): Boolean;
var
  i: Integer;
  S: String;
begin
  Close;
  Result := False;
  FVX := AVX; FVY := AVY; FW := AW; FH := AH;
  if not CreateDevice then Exit;
  if not CreateOutputs then begin
    Close;
    Exit;
  end;
  FFrame := AllocMem(SizeUInt(FW) * FH * 4);  // black until the first frame
  S := '';
  for i := 0 to High(FOutputs) do
    S := S + Format(' %s %dx%d@%d,%d', [FOutputs[i].Name, FOutputs[i].W,
      FOutputs[i].H, FOutputs[i].Desk.Left, FOutputs[i].Desk.Top]);
  Log('Captura DXGI (Desktop Duplication):' + S);
  Result := True;
end;

procedure TWDDxgiCapture.Close;
begin
  FreeOutputs;
  FContext := nil;
  FDevice := nil;
  if FFrame <> nil then FreeMem(FFrame);
  FFrame := nil;
end;

function TWDDxgiCapture.CopyRect(AIdx: Integer; AMap: Pointer; APitch: Integer;
  const R: TRect): Boolean;
var
  X0, Y0, X1, Y1, Y, DX, DY: Integer;
begin
  // R in output coordinates; clip to the output and to the virtual screen
  Result := False;
  DX := FOutputs[AIdx].Desk.Left - FVX;
  DY := FOutputs[AIdx].Desk.Top - FVY;
  X0 := Max(Max(R.Left, 0), -DX);
  Y0 := Max(Max(R.Top, 0), -DY);
  X1 := Min(Min(R.Right, FOutputs[AIdx].W), FW - DX);
  Y1 := Min(Min(R.Bottom, FOutputs[AIdx].H), FH - DY);
  if (X1 <= X0) or (Y1 <= Y0) then Exit;
  for Y := Y0 to Y1 - 1 do
    Move((PByte(AMap) + SizeInt(Y) * APitch + X0 * 4)^,
      (FFrame + (SizeUInt(Y + DY) * SizeUInt(FW) + SizeUInt(X0 + DX)) * 4)^, (X1 - X0) * 4);
  Result := True;
end;

procedure TWDDxgiCapture.GrabOutput(AIdx: Integer; out AChanged, ALost: Boolean);
var
  Dupl: IDXGIOutputDuplication;
  Info: TDXGI_OUTDUPL_FRAME_INFO;
  Res, Tex: IUnknown;
  H: HRESULT;
  Need, NMoves, NRects, i: UINT;
  Mapped: TD3D11_MAPPED_SUBRESOURCE;
  Full: Boolean;
begin
  AChanged := False;
  ALost := False;
  Dupl := IDXGIOutputDuplication(FOutputs[AIdx].Dupl);
  H := Dupl.AcquireNextFrame(0, Info, Res);
  if H = DXGI_ERROR_WAIT_TIMEOUT then Exit;     // nothing new
  if Failed(H) then begin
    ALost := True;
    FLastError := 'AcquireNextFrame: ' + HResultStr(H);
    Exit;
  end;
  try
    // LastPresentTime = 0: only the pointer changed
    if (Info.LastPresentTime = 0) or (Info.AccumulatedFrames = 0) then Exit;
    if Res.QueryInterface(IID_ID3D11Texture2D, Tex) <> S_OK then Exit;
    // GPU copy, then read back through the staging texture
    ID3D11DeviceContext(FContext).CopyResource(Pointer(FOutputs[AIdx].Staging), Pointer(Tex));
    H := ID3D11DeviceContext(FContext).Map(Pointer(FOutputs[AIdx].Staging), 0,
      D3D11_MAP_READ, 0, Mapped);
    if Failed(H) then begin
      FLastError := 'Map: ' + HResultStr(H);
      Exit;
    end;
    try
      // only what changed: destinations of moved rects and dirty rects (the
      // staging copy already holds the final image, so a move is a copy)
      Full := Info.TotalMetadataBufferSize = 0;
      if not Full then begin
        NMoves := 0;
        NRects := 0;
        if Length(FMoves) * SizeOf(TWDDxgiMove) < Info.TotalMetadataBufferSize then
          SetLength(FMoves, Info.TotalMetadataBufferSize div SizeOf(TWDDxgiMove) + 1);
        if Length(FRects) * SizeOf(TRect) < Info.TotalMetadataBufferSize then
          SetLength(FRects, Info.TotalMetadataBufferSize div SizeOf(TRect) + 1);
        H := Dupl.GetFrameMoveRects(Length(FMoves) * SizeOf(TWDDxgiMove), @FMoves[0], Need);
        if Succeeded(H) then NMoves := Need div SizeOf(TWDDxgiMove) else Full := True;
        if not Full then begin
          H := Dupl.GetFrameDirtyRects(Length(FRects) * SizeOf(TRect), @FRects[0], Need);
          if Succeeded(H) then NRects := Need div SizeOf(TRect) else Full := True;
        end;
        if not Full then begin
          for i := 1 to NMoves do
            if CopyRect(AIdx, Mapped.pData, Mapped.RowPitch, FMoves[i - 1].Dst) then
              AChanged := True;
          for i := 1 to NRects do
            if CopyRect(AIdx, Mapped.pData, Mapped.RowPitch, FRects[i - 1]) then
              AChanged := True;
        end;
      end;
      if Full then
        AChanged := CopyRect(AIdx, Mapped.pData, Mapped.RowPitch,
          Classes.Rect(0, 0, FOutputs[AIdx].W, FOutputs[AIdx].H));
    finally
      ID3D11DeviceContext(FContext).Unmap(Pointer(FOutputs[AIdx].Staging), 0);
    end;
  finally
    Tex := nil;
    Res := nil;
    Dupl.ReleaseFrame;
  end;
end;

function TWDDxgiCapture.Grab(Dst: PByte): Boolean;
var
  i: Integer;
  Changed, Lost, AnyLost: Boolean;
begin
  Result := False;
  if FDevice = nil then Exit;
  if Length(FOutputs) = 0 then begin
    // recreating after a loss (desktop switch, mode change): try at most
    // every 250 ms; fails while the secure desktop is shown
    if GetTickCount64 - FLostSince < 250 then Exit;
    FLostSince := GetTickCount64;
    if not CreateOutputs then Exit;
    Log('Captura DXGI recriada');
  end;
  AnyLost := False;
  for i := 0 to High(FOutputs) do begin
    GrabOutput(i, Changed, Lost);
    if Lost then AnyLost := True;
  end;
  if AnyLost then begin
    Log('Captura DXGI perdida (' + FLastError + '): recriando');
    FreeOutputs;
    FLostSince := 0;
    Exit;
  end;
  Move(FFrame^, Dst^, SizeUInt(FW) * FH * 4);
  Result := True;
end;

{$ENDIF}

end.
