unit wd_utils;

{$mode objfpc}{$H+}

interface

uses
  SysUtils, BaseUnix;

function EnsureRangeInt(V, AMin, AMax: Integer): Integer; inline;
function Min255(V: Integer): Byte; inline;
procedure FreeMemAndNil(var P: PByte);
{ Bytes aleatorios de /dev/urandom em hexadecimal (2*ByteCount caracteres). }
function RandomHex(ByteCount: Integer): String;
{ Compara strings em tempo constante (evita timing attack em senhas/tokens). }
function SecureEquals(const A, B: String): Boolean;
{ Remove um diretorio e todo o conteudo. Links simbolicos sao apagados, nunca
  seguidos (um app da sessao nao consegue fazer apagar arquivos fora dele). }
procedure RemoveTree(const ADir: String);
{ Converte um nome de usuario em nome de arquivo seguro e unico
  ([A-Za-z0-9._@-]; se algo foi trocado, acrescenta um sufixo de hash). }
function SafeFileName(const AName: String): String;

implementation

uses
  fpsha256;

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

procedure RemoveTree(const ADir: String);
var
  Dir: String;
  SR: TSearchRec;
  St: Stat;
begin
  Dir := ExcludeTrailingPathDelimiter(ADir);
  if (Dir = '') or (Dir = '/') then Exit;
  if fpLStat(Dir, St) <> 0 then Exit;
  if not fpS_ISDIR(St.st_mode) then begin
    fpUnlink(Dir);
    Exit;
  end;
  if FindFirst(Dir + '/*', faAnyFile or faSymLink or faHidden, SR) = 0 then
  try
    repeat
      if (SR.Name = '.') or (SR.Name = '..') then Continue;
      if (fpLStat(Dir + '/' + SR.Name, St) = 0) and fpS_ISDIR(St.st_mode) then
        RemoveTree(Dir + '/' + SR.Name)
      else
        fpUnlink(Dir + '/' + SR.Name);
    until FindNext(SR) <> 0;
  finally
    FindClose(SR);
  end;
  fpRmdir(Dir);
end;

function SafeFileName(const AName: String): String;
var
  i: Integer;
  Changed: Boolean;
  Hex: AnsiString;
begin
  Result := AName;
  Changed := (Result = '') or (Result[1] = '.');
  for i := 1 to Length(Result) do
    if not (Result[i] in ['A'..'Z', 'a'..'z', '0'..'9', '.', '_', '@', '-']) then begin
      Result[i] := '_';
      Changed := True;
    end;
  if Changed then begin
    TSHA256.DigestHexa(BytesOf(AName), Hex);
    Result := Result + '-' + LowerCase(Copy(Hex, 1, 8));
  end;
end;

end.
