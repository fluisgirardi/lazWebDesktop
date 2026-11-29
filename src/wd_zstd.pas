unit wd_zstd;

{ Bindings minimos da libzstd usados pelo WebDesktop.
  Usa contexto de compressao reaproveitavel (um por thread de captura),
  evitando alocar estado interno do zstd a cada quadro. }

{$mode objfpc}{$H+}

interface

uses
  SysUtils, ctypes;

const
  LIBZSTD = 'zstd';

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

  { TWDZstdCompressor - nao e thread-safe; use uma instancia por thread. }

  TWDZstdCompressor = class
  private
    FCtx: PZSTD_CCtx;
    FLevel: Integer;
  public
    constructor Create(aLevel: Integer = 1);
    destructor Destroy; override;
    { Comprime Src[0..SrcSize) em Dst a partir de DstOffset. Dst e redimensionado
      conforme necessario. Retorna o tamanho comprimido ou -1 em erro. }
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
