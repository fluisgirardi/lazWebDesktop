program test_simd;
{ Checks the SIMD routines against the scalar reference (various sizes and alignments). }
{$mode objfpc}{$H+}
uses SysUtils, wd_simd;

var
  Fails: Integer = 0;

procedure Check(Cond: Boolean; const Msg: String);
begin
  if not Cond then begin
    Inc(Fails);
    if Fails < 20 then WriteLn('FALHA: ', Msg);
  end;
end;

procedure RefXor(D, S: PByte; N: SizeUInt);
var i: SizeUInt;
begin
  for i := 0 to N - 1 do D[i] := D[i] xor S[i];
end;

function RefSum(S: PByte; N: SizeUInt): QWord;
var i: SizeUInt;
begin
  Result := 0;
  for i := 0 to N - 1 do Inc(Result, S[i]);
end;

type
  TSwap = procedure(data: PByte; size: NativeInt; AlphaValue: Byte);

procedure TestSwap(F: TSwap; const Name: String);
var
  Buf, Ref: array of Byte;
  Off, Px, i: Integer;
  A: Byte;
begin
  for Off := 0 to 7 do
    for Px := 0 to 75 do
      for A in [255, 0, 128] do begin
        SetLength(Buf, Off + Px * 4 + 8);
        for i := 0 to High(Buf) do Buf[i] := Random(256);
        Ref := Copy(Buf);
        SwapRB_SetA_Scalar(@Ref[Off], Px * 4, A);
        F(@Buf[Off], Px * 4, A);
        Check(CompareMem(@Buf[0], @Ref[0], Length(Buf)),
          Format('%s off=%d px=%d a=%d', [Name, Off, Px, A]));
      end;
end;

var
  A1, A2, B: array of Byte;
  N, Off, i: Integer;
begin
  Randomize;
  for Off := 0 to 7 do
    for N := 1 to 300 do begin
      SetLength(A1, N + 8); SetLength(B, N + 8);
      for i := 0 to High(A1) do begin A1[i] := Random(256); B[i] := Random(256); end;
      A2 := Copy(A1);
      MemXorAuto(@A1[Off], @B[Off], N);
      RefXor(@A2[Off], @B[Off], N);
      Check(CompareMem(@A1[0], @A2[0], Length(A1)), Format('MemXor off=%d n=%d', [Off, N]));
      Check(MemSumAuto(@B[Off], N) = RefSum(@B[Off], N), Format('MemSum off=%d n=%d', [Off, N]));
      for i := 0 to High(B) do B[i] := 0;
      B[Off + Random(N)] := 1 shl Random(8);
      Check(MemSumAuto(@B[Off], N) <> 0, Format('MemSum 1bit off=%d n=%d', [Off, N]));
      FillChar(A1[0], Length(A1), 0);
      Check(MemSumAuto(@A1[Off], N) = 0, Format('MemSum zero off=%d n=%d', [Off, N]));
    end;

  TestSwap(@SwapRB_SetA_SSE2, 'SSE2');
  TestSwap(@SwapRB_SetA_AVX2, 'AVX2');
  TestSwap(@SwapRB_SetA, 'Auto');

  if Fails = 0 then WriteLn('OK: todas as verificacoes SIMD passaram')
  else begin WriteLn(Fails, ' falhas'); Halt(1); end;
end.
