unit wd_utils;

{$mode objfpc}{$H+}

interface

uses
  SysUtils{$IFDEF UNIX}, BaseUnix, Unix{$ENDIF}{$IFDEF LINUX}, Linux{$ENDIF}{$IFDEF WINDOWS}, Windows{$ENDIF};

function EnsureRangeInt(V, AMin, AMax: Integer): Integer; inline;
function Min255(V: Integer): Byte; inline;
procedure FreeMemAndNil(var P: PByte);
{ Monotonic clock in microseconds (for measurements). }
function WDMicroTime: Int64;
{ Random bytes from the OS CSPRNG (/dev/urandom, BCryptGenRandom) as hex (2*ByteCount characters). }
function RandomHex(ByteCount: Integer): String;
{ Constant-time string comparison (avoids timing attacks on passwords/tokens). }
function SecureEquals(const A, B: String): Boolean;
{ Removes a directory and all of its contents. Symlinks (and, on Windows,
  junctions and other reparse points) are deleted, never followed (a session app cannot trick it into deleting files outside it). }
procedure RemoveTree(const ADir: String);
{ Turns a user name into a safe, unique file name
  ([A-Za-z0-9._@-]; if anything was replaced, a hash suffix is appended). }
function SafeFileName(const AName: String): String;

implementation

uses
  fpsha256;

{$IFDEF WINDOWS}
const
  BCRYPT_USE_SYSTEM_PREFERRED_RNG = $00000002;

function BCryptGenRandom(hAlgorithm: Pointer; pbBuffer: PByte; cbBuffer: ULONG;
  dwFlags: ULONG): LONG; stdcall; external 'bcrypt.dll';
{$ENDIF}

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

{$IFDEF WINDOWS}
var
  GQPCFreq: Int64 = 0;
{$ENDIF}

function WDMicroTime: Int64;
{$IF DEFINED(WINDOWS)}
var
  C: Int64;
begin
  if GQPCFreq = 0 then QueryPerformanceFrequency(GQPCFreq);
  QueryPerformanceCounter(C);
  Result := C div GQPCFreq * 1000000 + (C mod GQPCFreq) * 1000000 div GQPCFreq;
end;
{$ELSEIF DEFINED(LINUX)}
var
  TS: TTimeSpec;
begin
  clock_gettime(CLOCK_MONOTONIC, @TS);
  Result := Int64(TS.tv_sec) * 1000000 + TS.tv_nsec div 1000;
end;
{$ELSE}
var
  TP: TTimeVal;
begin
  fpGetTimeOfDay(@TP, nil);
  Result := Int64(TP.tv_sec) * 1000000 + TP.tv_usec;
end;
{$ENDIF}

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
  if ByteCount <= 0 then Exit('');
  {$IFDEF WINDOWS}
  F := 0;
  if BCryptGenRandom(nil, @Buf[0], ByteCount, BCRYPT_USE_SYSTEM_PREFERRED_RNG) <> 0 then
    raise Exception.Create('BCryptGenRandom falhou');
  {$ELSE}
  F := FileOpen('/dev/urandom', fmOpenRead);
  if (F = THandle(-1)) or (FileRead(F, Buf[0], ByteCount) <> ByteCount) then
    raise Exception.Create('Nao foi possivel ler /dev/urandom');
  FileClose(F);
  {$ENDIF}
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

{$IFDEF WINDOWS}
procedure RemoveTree(const ADir: String);
var
  Dir, Child: UnicodeString;
  Attr: DWORD;
  FD: TWin32FindDataW;
  H: THandle;
begin
  Dir := UnicodeString(ExcludeTrailingPathDelimiter(ADir));
  if (Dir = '') or (Length(Dir) <= 3) then Exit;  // never "", "C:" or "C:\"
  Attr := GetFileAttributesW(PWideChar(Dir));
  if Attr = INVALID_FILE_ATTRIBUTES then Exit;
  if Attr and FILE_ATTRIBUTE_READONLY <> 0 then
    SetFileAttributesW(PWideChar(Dir), Attr and not FILE_ATTRIBUTE_READONLY);
  // a reparse point (junction, symlink, mount point) is removed itself,
  // never entered: a session app can't make us delete files outside the tree
  if (Attr and FILE_ATTRIBUTE_DIRECTORY = 0) then begin
    DeleteFileW(PWideChar(Dir));
    Exit;
  end;
  if Attr and FILE_ATTRIBUTE_REPARSE_POINT <> 0 then begin
    RemoveDirectoryW(PWideChar(Dir));
    Exit;
  end;
  H := FindFirstFileW(PWideChar(Dir + '\*'), @FD);
  if H <> INVALID_HANDLE_VALUE then
  try
    repeat
      Child := FD.cFileName;
      if (Child = '.') or (Child = '..') then Continue;
      Child := Dir + '\' + Child;
      if FD.dwFileAttributes and FILE_ATTRIBUTE_READONLY <> 0 then
        SetFileAttributesW(PWideChar(Child),
          FD.dwFileAttributes and not FILE_ATTRIBUTE_READONLY);
      if FD.dwFileAttributes and FILE_ATTRIBUTE_REPARSE_POINT <> 0 then begin
        if FD.dwFileAttributes and FILE_ATTRIBUTE_DIRECTORY <> 0 then
          RemoveDirectoryW(PWideChar(Child))
        else
          DeleteFileW(PWideChar(Child));
      end
      else if FD.dwFileAttributes and FILE_ATTRIBUTE_DIRECTORY <> 0 then
        RemoveTree(String(Child))
      else
        DeleteFileW(PWideChar(Child));
    until not FindNextFileW(H, @FD);
  finally
    Windows.FindClose(H);
  end;
  RemoveDirectoryW(PWideChar(Dir));
end;
{$ELSE}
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

{$ENDIF}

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
