unit wd_zstd;

{ Minimal libzstd bindings used by WebDesktop.
  Uses a reusable compression context (one per capture thread), avoiding
  allocating zstd's internal state on every frame. }

{$mode objfpc}{$H+}

interface

uses
  SysUtils, ctypes;

const
  {$IFDEF WINDOWS}
  LIBZSTD = 'libzstd.dll';  // official win64 build: ship it next to the exe
  {$ELSE}
  LIBZSTD = 'zstd';
  {$ENDIF}

type
  PZSTD_CCtx = Pointer;

function ZSTD_compressBound(srcSize: csize_t): csize_t; cdecl; external LIBZSTD;
function ZSTD_isError(code: csize_t): cuint; cdecl; external LIBZSTD;
function ZSTD_getErrorName(code: csize_t): PChar; cdecl; external LIBZSTD;
function ZSTD_createCCtx: PZSTD_CCtx; cdecl; external LIBZSTD;
function ZSTD_freeCCtx(cctx: PZSTD_CCtx): csize_t; cdecl; external LIBZSTD;
function ZSTD_compressCCtx(cctx: PZSTD_CCtx; dst: Pointer; dstCapacity: csize_t;
  const src: Pointer; srcSize: csize_t; compressionLevel: cint): csize_t; cdecl; external LIBZSTD;

type

  { TWDZstdCompressor - not thread-safe; use one instance per thread. }

  TWDZstdCompressor = class
  private
    FCtx: PZSTD_CCtx;
    FLevel: Integer;
  public
    constructor Create(aLevel: Integer = 1);
    destructor Destroy; override;
    { Compresses Src[0..SrcSize) into Dst starting at DstOffset. Dst is resized
      as needed. Returns the compressed size or -1 on error. }
    function Compress(Src: Pointer; SrcSize: SizeUInt; var Dst: TBytes;
      DstOffset: SizeUInt): SizeInt;
    property Level: Integer read FLevel write FLevel;
  end;

implementation

constructor TWDZstdCompressor.Create(aLevel: Integer);
begin
  inherited Create;
  FLevel := aLevel;
  FCtx := ZSTD_createCCtx;
end;

destructor TWDZstdCompressor.Destroy;
begin
  if Assigned(FCtx) then
    ZSTD_freeCCtx(FCtx);
  inherited Destroy;
end;

function TWDZstdCompressor.Compress(Src: Pointer; SrcSize: SizeUInt;
  var Dst: TBytes; DstOffset: SizeUInt): SizeInt;
var
  Bound, r: csize_t;
begin
  Result := -1;
  if FCtx = nil then Exit;
  Bound := ZSTD_compressBound(SrcSize);
  if SizeUInt(Length(Dst)) < DstOffset + Bound then
    SetLength(Dst, DstOffset + Bound);
  r := ZSTD_compressCCtx(FCtx, @Dst[DstOffset], Bound, Src, SrcSize, FLevel);
  if ZSTD_isError(r) <> 0 then Exit;
  Result := r;
end;

end.
