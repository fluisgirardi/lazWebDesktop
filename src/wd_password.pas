unit wd_password;

{ Password hashing for WebDesktop: PBKDF2-HMAC-SHA256 (RFC 8018), pure Pascal.

  Stored format (same as Django, so hashes are interchangeable):
    pbkdf2_sha256$<iterations>$<salt>$<base64(32-byte derived key)>

  - The default cost (WDPasswordIterations = 600000, the OWASP 2023
    recommendation) takes ~300 ms per hash on a current x86_64 core. It is
    deliberately slow: a leaked hash costs an attacker the same per guess.
  - The salt is 22 random alphanumeric characters from /dev/urandom.
  - The password bytes are hashed as-is: Lazarus strings (and the login form)
    are UTF-8, so the result matches Django/Python for the same text. No
    codepage conversion, which would depend on the widestring manager.
  - Verification is constant-time and reports when a hash should be
    upgraded (legacy format or fewer iterations than the current default).
  - At most WDPasswordMaxConcurrent hashes run at the same time; the
    others wait. This bounds the CPU a flood of login requests can take.

  Plain text is still accepted by WDVerifyPassword (deprecated) and is
  flagged for rehash. The old unsalted 'sha256:<hex>' format is no longer
  supported: such values never match. }

{$mode objfpc}{$H+}

interface

uses
  SysUtils;

const
  WD_PBKDF2_PREFIX = 'pbkdf2_sha256';
  WD_PBKDF2_MIN_ITERATIONS = 10000;

var
  { Cost for new hashes. Raising it later is safe: old hashes keep working
    and WDVerifyPassword reports them as needing a rehash. }
  WDPasswordIterations: Integer = 600000;
  WDPasswordMaxConcurrent: Integer = 4;

{ Returns a new salted hash of APassword (AIterations <= 0: WDPasswordIterations). }
function WDHashPassword(const APassword: String; AIterations: Integer = 0): String;

{ Checks APassword against AStored (pbkdf2_sha256 or, deprecated, plain
  text). ANeedsRehash is True when the password matched but AStored should be
  replaced by WDHashPassword (legacy format or lower cost). }
function WDVerifyPassword(const APassword, AStored: String;
  out ANeedsRehash: Boolean): Boolean;
function WDVerifyPassword(const APassword, AStored: String): Boolean;

{ True if AStored is in the pbkdf2_sha256 format. }
function WDIsPasswordHash(const AStored: String): Boolean;

{ Burns the same time as a real verification. Call it when the user does not
  exist, so response times don't reveal which user names are valid. }
procedure WDDummyVerify(const APassword: String);

{ Raw PBKDF2-HMAC-SHA256 (32-byte output). Exposed for tests. }
function PBKDF2_SHA256(const APassword, ASalt: RawByteString;
  AIterations: Integer): TBytes;

implementation

uses
  fpsha256, base64, wd_utils;

const
  SALT_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
  SALT_LEN = 22;

var
  GActive: Integer = 0;          // hashes running now (interlocked)
  GDummyHash: String = '';
  GDummyLock: TRTLCriticalSection;

function PBKDF2_SHA256(const APassword, ASalt: RawByteString;
  AIterations: Integer): TBytes;
var
  Key, Pad: array[0..63] of Byte;
  Inner0, Outer0, C, O: TSHA256;
  U, T: TSHA256Digest;
  Blk: array[0..3] of Byte;
  i, j: Integer;
begin
  // HMAC key: hashed if longer than the block, zero-padded otherwise
  FillChar(Key, SizeOf(Key), 0);
  if Length(APassword) > 64 then begin
    C.Init;
    C.Update(PByte(APassword), Length(APassword));
    C.Final;
    Move(C.Digest, Key, SizeOf(C.Digest));
  end else if APassword <> '' then
    Move(APassword[1], Key, Length(APassword));

  // inner/outer states after the key block are reused every iteration
  // (record copy), so each iteration costs 2 compressions instead of 4
  for i := 0 to 63 do Pad[i] := Key[i] xor $36;
  Inner0.Init;
  Inner0.Update(@Pad[0], 64);
  for i := 0 to 63 do Pad[i] := Key[i] xor $5C;
  Outer0.Init;
  Outer0.Update(@Pad[0], 64);

  // single output block (dkLen = hLen = 32): U1 = HMAC(P, S || INT(1))
  Blk[0] := 0; Blk[1] := 0; Blk[2] := 0; Blk[3] := 1;
  C := Inner0;
  if ASalt <> '' then C.Update(PByte(ASalt), Length(ASalt));
  C.Update(@Blk[0], 4);
  C.Final;
  O := Outer0;
  O.Update(@C.Digest[0], 32);
  O.Final;
  U := O.Digest;
  T := U;
  for i := 2 to AIterations do begin
    C := Inner0;
    C.Update(@U[0], 32);
    C.Final;
    O := Outer0;
    O.Update(@C.Digest[0], 32);
    O.Final;
    U := O.Digest;
    for j := 0 to 31 do T[j] := T[j] xor U[j];
  end;

  SetLength(Result, 32);
  Move(T, Result[0], 32);
  FillChar(Key, SizeOf(Key), 0);
  FillChar(Pad, SizeOf(Pad), 0);
end;

{ Limits how many hashes run concurrently (simple counting gate). }
procedure EnterGate;
begin
  while InterLockedIncrement(GActive) > WDPasswordMaxConcurrent do begin
    InterLockedDecrement(GActive);
    Sleep(5);
  end;
end;

procedure LeaveGate;
begin
  InterLockedDecrement(GActive);
end;

function BytesToB64(const B: TBytes): String;
var
  S: RawByteString;
begin
  SetString(S, PAnsiChar(@B[0]), Length(B));
  Result := EncodeStringBase64(S);
end;

function NewSalt: String;
var
  Hex: String;
  i: Integer;
begin
  // 2 hex chars of randomness per salt char; modulo bias is irrelevant here
  Hex := RandomHex(SALT_LEN);
  SetLength(Result, SALT_LEN);
  for i := 1 to SALT_LEN do
    Result[i] := SALT_CHARS[StrToInt('$' + Copy(Hex, i * 2 - 1, 2)) mod Length(SALT_CHARS) + 1];
end;

function WDHashPassword(const APassword: String; AIterations: Integer): String;
var
  Salt: String;
  DK: TBytes;
begin
  if AIterations <= 0 then AIterations := WDPasswordIterations;
  if AIterations < WD_PBKDF2_MIN_ITERATIONS then AIterations := WD_PBKDF2_MIN_ITERATIONS;
  Salt := NewSalt;
  EnterGate;
  try
    DK := PBKDF2_SHA256(RawByteString(APassword), Salt, AIterations);
  finally
    LeaveGate;
  end;
  Result := Format('%s$%d$%s$%s', [WD_PBKDF2_PREFIX, AIterations, Salt, BytesToB64(DK)]);
end;

function WDIsPasswordHash(const AStored: String): Boolean;
begin
  Result := Copy(AStored, 1, Length(WD_PBKDF2_PREFIX) + 1) = WD_PBKDF2_PREFIX + '$';
end;

function VerifyPBKDF2(const APassword, AStored: String; out AIter: Integer): Boolean;
var
  Parts: TStringArray;
  DK: TBytes;
begin
  Result := False;
  AIter := 0;
  Parts := AStored.Split('$');
  if (Length(Parts) <> 4) or (Parts[0] <> WD_PBKDF2_PREFIX) then Exit;
  // cap protects against a stored value crafted to burn CPU
  if not TryStrToInt(Parts[1], AIter) or (AIter < 1) or (AIter > 100000000) then Exit;
  EnterGate;
  try
    DK := PBKDF2_SHA256(RawByteString(APassword), Parts[2], AIter);
  finally
    LeaveGate;
  end;
  Result := SecureEquals(BytesToB64(DK), Parts[3]);
end;

function WDVerifyPassword(const APassword, AStored: String;
  out ANeedsRehash: Boolean): Boolean;
var
  Iter: Integer;
begin
  ANeedsRehash := False;
  if WDIsPasswordHash(AStored) then begin
    Result := VerifyPBKDF2(APassword, AStored, Iter);
    ANeedsRehash := Result and (Iter < WDPasswordIterations);
  end
  else if Copy(AStored, 1, 7) = 'sha256:' then
    // removed unsalted format: reject instead of falling through to plain
    // text, where typing the stored hash itself would log in
    Result := False
  else begin
    // legacy: plain text (e.g. typed in the Object Inspector)
    Result := (AStored <> '') and SecureEquals(AStored, APassword);
    ANeedsRehash := Result;
  end;
end;

function WDVerifyPassword(const APassword, AStored: String): Boolean;
var
  Dummy: Boolean;
begin
  Result := WDVerifyPassword(APassword, AStored, Dummy);
end;

procedure WDDummyVerify(const APassword: String);
var
  H: String;
begin
  EnterCriticalSection(GDummyLock);
  try
    // a syntactically valid hash with random content: verifying it costs
    // exactly one PBKDF2 at the current cost, and building it costs nothing
    if (GDummyHash = '') or (GDummyHash.Split('$')[1] <> IntToStr(WDPasswordIterations)) then
      GDummyHash := Format('%s$%d$%s$%s', [WD_PBKDF2_PREFIX, WDPasswordIterations,
        NewSalt, EncodeStringBase64(RandomHex(16))]);
    H := GDummyHash;
  finally
    LeaveCriticalSection(GDummyLock);
  end;
  WDVerifyPassword(APassword, H);
end;

initialization
  InitCriticalSection(GDummyLock);
finalization
  DoneCriticalSection(GDummyLock);
end.
