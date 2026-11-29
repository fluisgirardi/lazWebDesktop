program test_password;
{ Checks wd_password: RFC test vectors, hash format, rejected formats,
  rehash detection and concurrent use. }
{$mode objfpc}{$H+}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF} Classes, SysUtils, wd_password;

var
  Fails: Integer = 0;

procedure Check(Cond: Boolean; const Msg: String);
begin
  if Cond then WriteLn('PASS ', Msg)
  else begin
    Inc(Fails);
    WriteLn('FAIL ', Msg);
  end;
end;

function Hex(const B: TBytes): String;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(B) do Result := Result + LowerCase(IntToHex(B[i], 2));
end;

type
  TWorker = class(TThread)
    Hash: String;
    OK: Boolean;
    procedure Execute; override;
  end;

procedure TWorker.Execute;
begin
  OK := WDVerifyPassword('concurrent', Hash);
end;

var
  H, H2, Long: String;
  Rehash: Boolean;
  T0: QWord;
  W: array[0..7] of TWorker;
  i: Integer;
  AllOK: Boolean;
begin
  // RFC 7914 section 11 / common PBKDF2-HMAC-SHA256 vectors
  Check(Hex(PBKDF2_SHA256('password', 'salt', 1)) =
    '120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b', 'vector c=1');
  Check(Hex(PBKDF2_SHA256('password', 'salt', 4096)) =
    'c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a', 'vector c=4096');
  // key longer than the SHA-256 block (hashed first)
  Long := StringOfChar('k', 100);
  Check(Hex(PBKDF2_SHA256(Long, 'salt', 2)) =
    '2c1357648009149f57e4d5544c3435bbca87a6b231300fa3abb2a89b50f56ec3', 'key > 64 bytes');

  T0 := GetTickCount64;
  H := WDHashPassword('segredo çã');
  WriteLn('hash (', GetTickCount64 - T0, ' ms): ', H);
  Check(WDIsPasswordHash(H) and (Length(H.Split('$')) = 4), 'format pbkdf2_sha256$iter$salt$hash');
  Check(H.Split('$')[1] = IntToStr(WDPasswordIterations), 'default iterations');
  H2 := WDHashPassword('segredo çã');
  Check(H <> H2, 'random salt: same password, different hashes');
  Check(WDVerifyPassword('segredo çã', H, Rehash) and not Rehash, 'correct password, no rehash');
  Check(not WDVerifyPassword('segredo ca', H), 'wrong password');
  Check(not WDVerifyPassword('', H), 'empty password');

  H2 := WDHashPassword('x', 20000);
  Check(WDVerifyPassword('x', H2, Rehash) and Rehash, 'fewer iterations -> needs rehash');

  Check(not WDVerifyPassword('plain', 'plain'), 'plain text rejected');
  T0 := GetTickCount64;
  WDVerifyPassword('plain', 'plain');
  Check(GetTickCount64 - T0 >= 100, Format('plain text rejection takes as long as a real check (%d ms)',
    [GetTickCount64 - T0]));
  Check(not WDVerifyPassword('', ''), 'empty stored value never matches');
  // removed format: neither the password nor the stored value itself works
  Check(not WDVerifyPassword('abc',
    'sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'),
    'old sha256: format rejected');
  Check(not WDVerifyPassword('sha256:ab', 'sha256:ab'), 'stored value typed as password rejected');
  Check(not WDVerifyPassword('x', 'pbkdf2_sha256$999999999$salt$AAAA'), 'absurd iteration count rejected');
  Check(not WDVerifyPassword('x', 'pbkdf2_sha256$abc$salt$AAAA'), 'malformed hash rejected');

  // concurrency: 8 threads, gate allows WDPasswordMaxConcurrent at a time
  H := WDHashPassword('concurrent', 50000);
  for i := 0 to High(W) do begin
    W[i] := TWorker.Create(True);
    W[i].Hash := H;
    W[i].Start;
  end;
  AllOK := True;
  for i := 0 to High(W) do begin
    W[i].WaitFor;
    AllOK := AllOK and W[i].OK;
    W[i].Free;
  end;
  Check(AllOK, '8 concurrent verifications');

  T0 := GetTickCount64;
  WDDummyVerify('nobody');
  T0 := GetTickCount64;
  WDDummyVerify('nobody');
  WriteLn('dummy verify: ', GetTickCount64 - T0, ' ms');

  if Fails = 0 then WriteLn('OK') else begin WriteLn(Fails, ' failures'); Halt(1); end;
end.
