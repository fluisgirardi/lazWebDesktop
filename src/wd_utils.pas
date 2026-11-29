unit wd_utils;

{$mode objfpc}{$H+}

interface

uses
  SysUtils;

function EnsureRangeInt(V, AMin, AMax: Integer): Integer; inline;
function Min255(V: Integer): Byte; inline;
procedure FreeMemAndNil(var P: PByte);
{ Bytes aleatorios de /dev/urandom em hexadecimal (2*ByteCount caracteres). }
function RandomHex(ByteCount: Integer): String;
{ Compara strings em tempo constante (evita timing attack em senhas/tokens). }
function SecureEquals(const A, B: String): Boolean;

implementation

function EnsureRangeInt(V, AMin, AMax: Integer): Integer;
begin
  if V < AMin then Result := AMin
  else if V > AMax then Result := AMax
  else Result := V;
end;

function Min255(V: Integer): Byte;
begin
  if V > 255 then Result := 255 else Result := V;
end;

procedure FreeMemAndNil(var P: PByte);
begin
  if P <> nil then FreeMem(P);
  P := nil;
end;

function RandomHex(ByteCount: Integer): String;
var
  Buf: array of Byte;
  F: THandle;
  i: Integer;
begin
  SetLength(Buf, ByteCount);
  F := FileOpen('/dev/urandom', fmOpenRead);
  if (F = THandle(-1)) or (FileRead(F, Buf[0], ByteCount) <> ByteCount) then
    raise Exception.Create('Nao foi possivel ler /dev/urandom');
  FileClose(F);
  Result := '';
  for i := 0 to ByteCount - 1 do
    Result := Result + IntToHex(Buf[i], 2);
  Result := LowerCase(Result);
end;

function SecureEquals(const A, B: String): Boolean;
var
  i: Integer;
  D: Byte;
begin
  if Length(A) <> Length(B) then Exit(False);
  D := 0;
  for i := 1 to Length(A) do
    D := D or (Ord(A[i]) xor Ord(B[i]));
  Result := D = 0;
end;

end.
