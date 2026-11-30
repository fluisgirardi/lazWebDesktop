unit wd_simd;

{$mode ObjFPC}{$H+}
{$asmmode intel}
{$IFNDEF WINDOWS}
{$linklib c}
{$ENDIF}
{$macro on}

{ The x86_64 assembler routines are written for the System V ABI (params in
  rdi, rsi, rdx; rsi/rdi/xmm6-15 volatile). On Win64 they are declared
  sysv_abi_default, so FPC passes the params SysV-style and saves the
  registers Win64 needs around the calls. The scalar MemXor/MemSum variants
  share the convention because they are dispatched through the same
  procedural types. }
{$IF DEFINED(CPUX86_64) AND DEFINED(WINDOWS)}
  {$define WD_SYSV:=sysv_abi_default;}
{$ELSE}
  {$define WD_SYSV:=}
{$ENDIF}

interface

uses
  Classes, SysUtils;

procedure MemXorAuto(Dst, Src: Pointer; Count: SizeUInt);
function  MemSumAuto(Src: Pointer; Count: SizeUInt):QWord;
//procedure MemMoveSIMD(Dst, Src: Pointer; Count: SizeInt); inline;
//procedure MemMove_AVX2(Dst, Src: Pointer; Count: SizeInt);
//procedure FlipVertical_AVX2(Dst, Src: PByte; Width, Height, LineSize: SizeInt);
procedure SwapRB_SetA(data: PByte; size: NativeInt; AlphaValue:Byte = 255);

// variants exposed for tests/benchmarks
procedure SwapRB_SetA_Scalar(data: PByte; size: NativeInt; AlphaValue:Byte = 255);
{$ifdef CPUX86_64}
procedure SwapRB_SetA_SSE2(data: PByte; size: NativeInt; AlphaValue:Byte = 255);
procedure SwapRB_SetA_AVX2(data: PByte; size: NativeInt; AlphaValue:Byte = 255);
{$endif}

function memcpy(dst, src: Pointer; n: NativeUInt): Pointer; cdecl;
  external {$IFDEF WINDOWS}'msvcrt.dll'{$ELSE}'c'{$ENDIF} name 'memcpy';

implementation

uses
  fgl
  {$IFDEF CPUARM}, simd {$ENDIF} // no FPC ARM NEON intrinsics
  ;

type
  TMemXorProc = procedure(var Dst, Src: Pointer; var Count: SizeUInt); WD_SYSV
  TMemSumProc = function (var Src: Pointer; var Count: SizeUInt):QWord; WD_SYSV

  TOpSet = record
    XorProc:TMemXorProc;
    SumProc:TMemSumProc;
  end;

  TBlockOpList = specialize TFPGMap<Byte, TOpSet>;


var
  OpList:TBlockOpList;

function OpSet(aMemXor:TMemXorProc; aMemSum:TMemSumProc):TOpSet; inline;
begin
  Result.SumProc:=aMemSum;
  Result.XorProc:=aMemXor;
end;

////////////////////////////////////////////////////////////////////////////////
// XOR PROCs
////////////////////////////////////////////////////////////////////////////////

{ Scalar variants: process the largest multiple of the block size,
  advance Dst/Src and leave the remainder (unprocessed bytes) in Count.
  Note: no initialized local variables (they would be static in FPC). }

procedure MemXor_8bits(var Dst, Src: Pointer; var Count: SizeUInt); WD_SYSV
var
  i: SizeUInt;
  d, s: PByte;
begin
  d := Dst; s := Src;
  for i := 1 to Count do begin
    d^ := d^ xor s^;
    Inc(d); Inc(s);
  end;
  Dst := d; Src := s; Count := 0;
end;

procedure MemXor_16bits(var Dst, Src: Pointer; var Count: SizeUInt); WD_SYSV
var
  i: SizeUInt;
  d, s: PWord;
begin
  d := Dst; s := Src;
  for i := 1 to Count div 2 do begin
    d^ := d^ xor s^;
    Inc(d); Inc(s);
  end;
  Dst := d; Src := s; Count := Count mod 2;
end;

procedure MemXor_32bits(var Dst, Src: Pointer; var Count: SizeUInt); WD_SYSV
var
  i: SizeUInt;
  d, s: PLongWord;
begin
  d := Dst; s := Src;
  for i := 1 to Count div 4 do begin
    d^ := d^ xor s^;
    Inc(d); Inc(s);
  end;
  Dst := d; Src := s; Count := Count mod 4;
end;

procedure MemXor_64bits(var Dst, Src: Pointer; var Count: SizeUInt); WD_SYSV
var
  i: SizeUInt;
  d, s: PQWord;
begin
  d := Dst; s := Src;
  for i := 1 to Count div 8 do begin
    d^ := d^ xor s^;
    Inc(d); Inc(s);
  end;
  Dst := d; Src := s; Count := Count mod 8;
end;

{$IFDEF CPUX86_64}
procedure MemXor_SSE2(var Dst, Src: Pointer; var Count: SizeUInt); WD_SYSV
assembler; nostackframe;
asm
  // Inputs:
  //   rdi = @Dst
  //   rsi = @Src
  //   rdx = @Count

  push rbx
  mov     rax, [rdi]        // Dst = contents of @Dst
  mov     rbx, [rsi]        // Src = contents of @Src
  mov     rcx, [rdx]        // Count = number of bytes to process

  shr     rcx, 4            // Count / 16 = number of SSE2 blocks (16 bytes)
  jz      @remainder        // fewer than 16 bytes: jump to the remainder

@loop:
  movdqu  xmm0, [rax]       // read 16 bytes from Dst (unaligned)
  movdqu  xmm1, [rbx]       // read 16 bytes from Src (legacy SSE requires alignment
  pxor    xmm0, xmm1        // for a memory operand: load it first with movdqu)
  movdqu  [rax], xmm0       // store the result in Dst
  add     rax, 16           // advance pointers
  add     rbx, 16
  dec     rcx
  jnz     @loop             // repeat until all blocks are done

@remainder:
  // handle the remaining bytes (< 16)
  mov     rcx, [rdx]
  and     rcx, 15           // rcx = Count mod 16
  push    rdx
  jz      @done             // no remainder -> done

@tail:
  mov     dl, [rax]         // read 1 byte from Dst
  xor     dl, [rbx]         // XOR with Src
  mov     [rax], dl         // write it back
  inc     rax
  inc     rbx
  dec     rcx
  jnz     @tail

@done:
  pop     rdx
  // update pointers and counter
  mov     [rdi], rax        // store new Dst
  mov     [rsi], rbx        // store new Src
  mov     [rdx], rcx        // store remaining count.

  pop     rbx
end;

procedure MemXor_AVX2(var Dst, Src: Pointer; var Count: SizeUInt); WD_SYSV
assembler; nostackframe;
asm
    // Input:
    //   [rdi] -> Dst (destination pointer)
    //   [rsi] -> Src (source pointer)
    //   [rdx] -> Count (size in bytes)
    //
    // Output:
    //   [rdi], [rsi], [rdx] updated after processing

    push rbx
    mov     rax, [rdi]        // Dst
    mov     rbx, [rsi]        // Src
    mov     rcx, [rdx]        // Count (in bytes)

    cmp     rcx, 32
    jb      @tail             // fewer than 32 bytes: go straight to the tail

    // ----------------------------------------------------------
    // AVX2 main loop - processes 32-byte blocks
    // ----------------------------------------------------------
    shr     rcx, 5            // divide by 32 -> number of blocks
@loop:
    vmovdqu ymm0, [rax]       // load 32 bytes from Dst
    vpxor   ymm0, ymm0, [rbx] // XOR with Src
    vmovdqu [rax], ymm0       // write back to Dst
    add     rax, 32
    add     rbx, 32
    dec     rcx
    jnz     @loop

    // ----------------------------------------------------------
    // Tail (remainder smaller than 32 bytes)
    // ----------------------------------------------------------
@tail:
    mov     rcx, [rdx]        // Count total
    and     rcx, 31           // Count % 32 -> remaining bytes
    push    rdx               //save rdx
    jz      @done             // no remainder: done

@tail_loop:
    mov     dl, [rbx]         // read 1 byte from Src
    xor     [rax], dl         // XOR it into Dst
    inc     rax               // advance Dst
    inc     rbx               // advance Src
    dec     rcx               // decrement tail counter
    jnz     @tail_loop        // repeat until zero

    // ----------------------------------------------------------
    // Update pointers and counter
    // ----------------------------------------------------------
@done:
    pop     rdx
    mov     [rdi], rax        // update Dst (final position)
    mov     [rsi], rbx        // update Src (final position)
    mov     [rdx], rcx

    vzeroupper                // clear upper YMM halves -> avoids the AVX/SSE transition penalty
    pop     rbx
end;

{$ENDIF}

{$IFDEF CPUARM}
procedure MemXor_NEON(var Dst, Src: Pointer; var Count: SizeUInt);
assembler; nostackframe;
asm
  // Input registers (addresses of the vars):
  //   x0 = &DstVar
  //   x1 = &SrcVar
  //   x2 = &CountVar
  //
  // Load the contents:
  ldr     x3, [x0]           ; x3 := Dst (ponteiro destino)
  ldr     x4, [x1]           ; x4 := Src (ponteiro origem)
  ldr     x5, [x2]           ; x5 := Count (nº de bytes)

  // If Count < 16, jump straight to the tail (scalar handling)
  cmp     x5, #16
  blt     @tail

  // block counter: nBlocks = Count >> 4  (16 bytes per block)
  lsr     x6, x5, #4         ; x6 := Count div 16

@loop:
  // load 16 bytes from Src and 16 bytes from Dst (no post-increment)
  ld1     {v0.16b}, [x4]     ; v0 = src[0..15]
  ld1     {v1.16b}, [x3]     ; v1 = dst[0..15]

  // vector XOR: v2 = v1 XOR v0  (dst XOR src)
  eor     v2.16b, v1.16b, v0.16b

  // store the result in Dst
  st1     {v2.16b}, [x3]     ; dst[0..15] := v2

  // advance pointers by 16 bytes to the next block
  add     x4, x4, #16        ; src += 16
  add     x3, x3, #16        ; dst += 16

  // decrement the block counter and repeat if needed
  subs    x6, x6, #1
  bne     @loop

  // now process the tail (Count % 16)
@tail:
  and     x6, x5, #15        ; x6 := Count % 16 (bytes restantes)
  cbz     x6, @done          ; se 0 resto, terminar

@tail_loop:
  ldrb    w7, [x4], #1       ; w7 := *src++; (byte)
  ldrb    w8, [x3]           ; w8 := *dst
  eor     w8, w8, w7         ; w8 := w8 xor w7
  strb    w8, [x3], #1       ; *dst++ := w8
  subs    x6, x6, #1         ; decrementa restante
  bne     @tail_loop

@done:
  // write the updated pointers back to the by-reference vars
  str     x3, [x0]           ; grava Dst atual (ponteiro final)
  str     x4, [x1]           ; grava Src atual (ponteiro final)

  // update Count := Count % 16 and write it back
  and     x5, x5, #15
  str     x5, [x2]

  // return (R0..R7 need not be restored here - nostackframe)
end;
{$ENDIF}

////////////////////////////////////////////////////////////////////////////////
// SUM PROCs
////////////////////////////////////////////////////////////////////////////////

{ Every variant returns the sum of the BYTES (same semantics as psadbw);
  the capture only relies on "sum = 0 <=> all bytes = 0". }

function MemSum_8bits(var Src: Pointer; var Count: SizeUInt):QWord; WD_SYSV
var
  i: SizeUInt;
  p: PByte;
begin
  Result := 0;
  p := Src;
  for i := 1 to Count do begin
    Inc(Result, p^);
    Inc(p);
  end;
  Src := p; Count := 0;
end;

function SumBytesOf(V: QWord): QWord; inline;
begin
  // sums the 8 bytes of V in parallel (SWAR)
  V := (V and $00FF00FF00FF00FF) + ((V shr 8) and $00FF00FF00FF00FF);
  V := (V and $0000FFFF0000FFFF) + ((V shr 16) and $0000FFFF0000FFFF);
  Result := (V and $00000000FFFFFFFF) + (V shr 32);
end;

function MemSum_16bits(var Src: Pointer; var Count: SizeUInt):QWord; WD_SYSV
var
  i: SizeUInt;
  p: PWord;
begin
  Result := 0;
  p := Src;
  for i := 1 to Count div 2 do begin
    Inc(Result, (p^ and $FF) + (p^ shr 8));
    Inc(p);
  end;
  Src := p; Count := Count mod 2;
end;

function MemSum_32bits(var Src: Pointer; var Count: SizeUInt):QWord; WD_SYSV
var
  i: SizeUInt;
  p: PLongWord;
begin
  Result := 0;
  p := Src;
  for i := 1 to Count div 4 do begin
    Inc(Result, SumBytesOf(p^));
    Inc(p);
  end;
  Src := p; Count := Count mod 4;
end;

function MemSum_64bits(var Src: Pointer; var Count: SizeUInt):QWord; WD_SYSV
var
  i: SizeUInt;
  p: PQWord;
begin
  Result := 0;
  p := Src;
  for i := 1 to Count div 8 do begin
    Inc(Result, SumBytesOf(p^));
    Inc(p);
  end;
  Src := p; Count := Count mod 8;
end;

{$IFDEF CPUX86_64}

function MemSum_SSE2(var Src: Pointer; var Count: SizeUInt): QWord; WD_SYSV
assembler; nostackframe;
asm
  push rbx
  push r12

  mov     rbx, [rdi]          // RBX = Src
  mov     rcx, [rsi]          // RCX = Count

  pxor    xmm0, xmm0          // SSE2 accumulator
  pxor    xmm7, xmm7          // constant zero
  xor     rax, rax            // final accumulator

  cmp     rcx, 16
  jb      @Resto

@Loop16:
  movdqu  xmm1, [rbx]         // read 16 bytes
  psadbw  xmm1, xmm7          // sum [0..7] and [8..15]

  paddq   xmm0, xmm1          // accumulate into xmm0 (two QWORDs)

  add     rbx, 16
  sub     rcx, 16
  cmp     rcx, 16
  jae     @Loop16

@ReduceXMM0:
  // xmm0 holds: [HighQword | LowQword]
  // We want: RAX = LowQword + HighQword

  movdqa  xmm2, xmm0          // copy
  psrldq  xmm2, 8             // move HighQword into the LowQword position
  paddq   xmm0, xmm2          // xmm0.low = sum of both halves
  movq    rax, xmm0           // extract the final QWORD

@Resto:
  test    rcx, rcx
  jz      @Done

@Small:
  movzx   rdx, byte ptr [rbx]
  add     rax, rdx
  inc     rbx
  dec     rcx
  jnz     @Small

@Done:
  mov     [rdi], rbx          // return the updated Src
  mov     [rsi], rcx          // return the remaining Count (ideally 0)

  pop     r12
  pop     rbx
end;

function MemSum_AVX2(var Src: Pointer; var Count: SizeUInt): QWord; WD_SYSV
assembler; nostackframe;
asm
  // AVX2 unroll x2: 2 * 32 = 64 bytes per loop
  // RDI = &Src, RSI = &Count
  push    rbx
  push    r12
  push    r13

  mov     rbx, [rdi]
  mov     rcx, [rsi]
  xor     rax, rax

  // accumulator ymm0 = 0
  vpxor   ymm0, ymm0, ymm0
  vpxor   ymm7, ymm7, ymm7    // ymm7 = zero (constant)

  // main loop: process 64 bytes per iteration using two ymm loads
  cmp     rcx, 64
  jb      @Check32

@Loop64_AVX2:
  prefetcht0 [rbx + 512]

  // load #1 (32 bytes)
  vmovdqu  ymm1, [rbx]
  vpsadbw  ymm1, ymm1, ymm7   // produces 4 QWords in ymm1
  vpaddq   ymm0, ymm0, ymm1

  // load #2 (next 32 bytes)
  vmovdqu  ymm2, [rbx + 32]
  vpsadbw  ymm2, ymm2, ymm7
  vpaddq   ymm0, ymm0, ymm2

  add      rbx, 64
  sub      rcx, 64
  cmp      rcx, 64
  jae      @Loop64_AVX2

// handle >=32 bytes (single ymm)
@Check32:
  cmp     rcx, 32
  jb      @Check16_AVX2

  vmovdqu  ymm1, [rbx]
  vpsadbw  ymm1, ymm1, ymm7
  vpaddq   ymm0, ymm0, ymm1

  add      rbx, 32
  sub      rcx, 32
  cmp      rcx, 32
  jae      @Check32

// handle >=16 bytes via xmm -> ymm extension
@Check16_AVX2:
  cmp     rcx, 16
  jb      @TailReduce_AVX2

  movdqu  xmm1, [rbx]
  psadbw  xmm1, xmm7           // xmm7 low 128 are zero due to ymm7==0

  // extend xmm1 -> ymm1
  vinserti128 ymm1, ymm7, xmm1, 0
  vpaddq  ymm0, ymm0, ymm1

  add     rbx, 16
  sub     rcx, 16
  jmp     @Check16_AVX2

// Reduction: ymm0 has 4 QWords -> reduce to RAX
@TailReduce_AVX2:
  // ymm0 = [Q3 Q2 Q1 Q0]
  vextracti128 xmm2, ymm0, 1    // high 128 -> Q2 Q3
  vextracti128 xmm1, ymm0, 0    // low 128  -> Q0 Q1
  paddq   xmm1, xmm2            // xmm1 = [ (Q0+Q2) , (Q1+Q3) ]

  movdqa  xmm3, xmm1
  psrldq  xmm3, 8
  paddq   xmm1, xmm3
  movq    rax, xmm1

  // scalar tail (0..15)
  test    rcx, rcx
  jz      @Finalize_AVX2

@SmallLoop2:
  movzx  rdx, byte ptr [rbx]
  add    rax, rdx
  inc    rbx
  dec    rcx
  jnz    @SmallLoop2

@Finalize_AVX2:
  mov [rdi], rbx
  mov [rsi], rcx

  vzeroupper
  pop    r13
  pop    r12
  pop    rbx
end;

{$ENDIF}

{$IFDEF CPUARM}
function MemSum_NEON(var Src: Pointer; var Count: SizeUInt): QWord;
{$ENDIF}

////////////////////////////////////////////////////////////////////////////////
{=== Swap R <-> B and set A:=255 ============================================}
////////////////////////////////////////////////////////////////////////////////

procedure SwapRB_SetA_Scalar(data: PByte; size: NativeInt; AlphaValue:Byte = 255);
var
  i: NativeInt;
  r, b: Byte;
begin
  i := 0;
  while i < size do begin
    r := data[i + 0];
    b := data[i + 2];

    data[i + 0] := b;
    data[i + 2] := r;
    data[i + 3] := AlphaValue;

    Inc(i, 4);
  end;
end;

{$ifdef CPUX86_64}
{ BGRX -> RGBA with A := AlphaValue. Pure assembler routines (SysV ABI):
  rdi = data, rsi = size (bytes), dl = AlphaValue.
  Pixel as an LE dword: 0xXXRRGGBB -> 0xAABBGGRR
  out = (p and $FF00) or ((p shr 16) and $FF) or ((p and $FF) shl 16) or (A shl 24)
  Uses only genuine SSE2 / AVX2 instructions (no pshufb = SSSE3) and no
  constants in memory (no alignment requirements). }

procedure SwapRB_SetA_SSE2_Asm(data: PByte; size: NativeInt; AlphaValue:Byte); WD_SYSV
assembler; nostackframe;
asm
  movzx  r10d, dl
  shl    r10d, 24              // r10d = A shl 24
  movd   xmm5, r10d
  pshufd xmm5, xmm5, 0         // alpha
  mov    eax, $FF00
  movd   xmm6, eax
  pshufd xmm6, xmm6, 0         // G mask
  mov    eax, $FF
  movd   xmm7, eax
  pshufd xmm7, xmm7, 0         // low byte mask

  mov    rcx, rsi
  shr    rcx, 4                // 16-byte blocks
  jz     @tail
@loop:
  movdqu xmm0, [rdi]
  movdqa xmm1, xmm0
  pand   xmm1, xmm6            // G
  movdqa xmm2, xmm0
  psrld  xmm2, 16
  pand   xmm2, xmm7            // R -> byte 0
  movdqa xmm3, xmm0
  pand   xmm3, xmm7
  pslld  xmm3, 16              // B -> byte 2
  por    xmm1, xmm2
  por    xmm1, xmm3
  por    xmm1, xmm5
  movdqu [rdi], xmm1
  add    rdi, 16
  dec    rcx
  jnz    @loop

@tail:
  mov    rcx, rsi
  and    rcx, 15
  shr    rcx, 2                // remaining pixels
  jz     @done
@tloop:
  mov    eax, [rdi]
  mov    r8d, eax
  and    r8d, $FF00
  mov    r9d, eax
  shr    r9d, 16
  and    r9d, $FF
  or     r8d, r9d
  and    eax, $FF
  shl    eax, 16
  or     r8d, eax
  or     r8d, r10d
  mov    [rdi], r8d
  add    rdi, 4
  dec    rcx
  jnz    @tloop
@done:
end;

procedure SwapRB_SetA_AVX2_Asm(data: PByte; size: NativeInt; AlphaValue:Byte); WD_SYSV
assembler; nostackframe;
asm
  movzx  r10d, dl
  shl    r10d, 24
  vmovd  xmm5, r10d
  vpbroadcastd ymm5, xmm5      // alpha
  mov    eax, $FF00
  vmovd  xmm6, eax
  vpbroadcastd ymm6, xmm6      // G mask
  mov    eax, $FF
  vmovd  xmm7, eax
  vpbroadcastd ymm7, xmm7      // low byte mask

  mov    rcx, rsi
  shr    rcx, 5                // 32-byte blocks
  jz     @tail
@loop:
  vmovdqu ymm0, [rdi]
  vpand   ymm1, ymm0, ymm6
  vpsrld  ymm2, ymm0, 16
  vpand   ymm2, ymm2, ymm7
  vpand   ymm3, ymm0, ymm7
  vpslld  ymm3, ymm3, 16
  vpor    ymm1, ymm1, ymm2
  vpor    ymm1, ymm1, ymm3
  vpor    ymm1, ymm1, ymm5
  vmovdqu [rdi], ymm1
  add     rdi, 32
  dec     rcx
  jnz     @loop

@tail:
  vzeroupper
  mov    rcx, rsi
  and    rcx, 31
  shr    rcx, 2
  jz     @done
@tloop:
  mov    eax, [rdi]
  mov    r8d, eax
  and    r8d, $FF00
  mov    r9d, eax
  shr    r9d, 16
  and    r9d, $FF
  or     r8d, r9d
  and    eax, $FF
  shl    eax, 16
  or     r8d, eax
  or     r8d, r10d
  mov    [rdi], r8d
  add    rdi, 4
  dec    rcx
  jnz    @tloop
@done:
end;

procedure SwapRB_SetA_SSE2(data: PByte; size: NativeInt; AlphaValue:Byte = 255);
begin
  SwapRB_SetA_SSE2_Asm(data, size, AlphaValue);
end;

procedure SwapRB_SetA_AVX2(data: PByte; size: NativeInt; AlphaValue:Byte = 255);
begin
  SwapRB_SetA_AVX2_Asm(data, size, AlphaValue);
end;
{$endif}


////////////////////////////////////////////////////////////////////////////////
{=== Vertical flip ===========================================================}
////////////////////////////////////////////////////////////////////////////////

//{$IFDEF CPUX86_64}

//procedure FlipVertical_AVX2(Dst, Src: PByte; Width, Height, LineSize: SizeInt); assembler;
//asm
//  // rdi = Dst
//  // rsi = Src
//  // rdx = Width      (unused)
//  // rcx = Height
//  // r8  = LineSize
//
//  mov r9, rcx                 // r9 = Height
//  dec r9                      // last index (Height-1)
//  imul r9, r8                 // r9 = (Height-1)*LineSize -> initial offset
//
//@NextLine:
//  mov r10, r8                 // r10 = bytes-per-line counter
//  lea r11, [rsi + r9]         // r11 = matching src line pointer (bottom-up)
//  mov r12, rdi                // r12 = destination line pointer (top-down)
//
//@CopyLoop:
//  cmp r10, 128
//  jb @Tail
//
//  // Unroll x4 - 4 x 32 B = 128 bytes
//  vmovdqu ymm0,  [r11]
//  vmovdqu ymm1,  [r11 + 32]
//  vmovdqu ymm2,  [r11 + 64]
//  vmovdqu ymm3,  [r11 + 96]
//
//  vmovdqu [r12],      ymm0
//  vmovdqu [r12 + 32], ymm1
//  vmovdqu [r12 + 64], ymm2
//  vmovdqu [r12 + 96], ymm3
//
//  add r11, 128
//  add r12, 128
//  sub r10, 128
//  jmp @CopyLoop
//
//@Tail:
//  cmp r10, 32
//  jb @SmallTail
//
//  vmovdqu ymm0, [r11]
//  vmovdqu [r12], ymm0
//
//  add r11, 32
//  add r12, 32
//  sub r10, 32
//  jmp @Tail
//
//@SmallTail:
//  cmp r10, 0
//  je @Next
//
//  // copy the rest byte by byte (<=31 bytes)
//@BLoop:
//  mov al, [r11]
//  mov [r12], al
//  inc r11
//  inc r12
//  dec r10
//  jnz @BLoop
//
//@Next:
//  add rdi, r8       // next destination line (top-down)
//  sub r9, r8        // next source line (bottom-up)
//  dec rcx
//  jnz @NextLine
//
//  vzeroupper
//end;

//{$ENDIF}

////////////////////////////////////////////////////////////////////////////////
{=== SIMD data move ==========================================================}
////////////////////////////////////////////////////////////////////////////////

//procedure MemMoveSIMD(Dst, Src: Pointer; Count: SizeInt);
//begin
//  if Count <= 0 then Exit;
//
//  if CPUHasAVX2 then begin
//    MemMove_AVX2(Dst, Src, Count);
//    Exit;
//  end;
//
//  if CPUHasSSE2 then begin
//    MemMove_SSE2(Dst, Src, Count);
//    Exit;
//  end;
//
//  // fallback
//  System.Move(Src^, Dst^, Count);
//end;

//{$IFDEF CPUX86_64}

//procedure MemMove_AVX2(Dst, Src: Pointer; Count: SizeInt); assembler;
//asm
//  // rdi = dst, rsi = src, rdx = count
//
//  test rdx, rdx
//  jz @Done                // nothing to do
//
//  //-----------------------------------------
//  // Point both pointers at the END
//  //-----------------------------------------
//  lea rsi, [rsi + rdx - 1]       // src -> last byte
//  lea rdi, [rdi + rdx - 1]       // dst -> last byte
//
//  //-----------------------------------------
//  // Copy in 32-byte blocks (AVX2)
//  //-----------------------------------------
//  cmp rdx, 32
//  jb @Tail                       // fewer than 32 bytes? go to the tail
//
//@Loop32:
//  // move rsi and rdi 32 bytes back
//  sub rsi, 31
//  sub rdi, 31
//
//  vmovdqu ymm0, [rsi]
//  vmovdqu [rdi], ymm0
//
//  sub rsi, 1      // equivalent to rsi -= 32
//  sub rdi, 1
//  sub rdx, 32
//  cmp rdx, 32
//  jae @Loop32
//
//@Tail:
//  //-----------------------------------------
//  // Tail COPY (always backward)
//  //-----------------------------------------
//  test rdx, rdx
//  jz @Done
//
//@TailLoop:
//  mov al, [rsi]
//  mov [rdi], al
//  dec rsi
//  dec rdi
//  dec rdx
//  jne @TailLoop
//
//@Done:
//  vzeroupper
//end;

//procedure MemMove_SSE2(Dst, Src: Pointer; Count: SizeInt); assembler;
//asm
//  cmp rsi, rdi
//  jae @Fwd
//
//  // BACKWARD
//  lea rsi, [rsi + rdx - 16]
//  lea rdi, [rdi + rdx - 16]
//
//@BwdLoop:
//  movdqu xmm0, [rsi]
//  movdqu [rdi], xmm0
//  sub rsi, 16
//  sub rdi, 16
//  sub rdx, 16
//  ja @BwdLoop
//
//  add rdx, 16
//  jmp @Tail
//
//@Fwd:
//@FwdLoop:
//  cmp rdx, 16
//  jb @Tail
//  movdqu xmm0, [rsi]
//  movdqu [rdi], xmm0
//  add rsi, 16
//  add rdi, 16
//  sub rdx, 16
//  jmp @FwdLoop
//
//@Tail:
//  cmp rdx, 0
//  je @Done
//@TLoop:
//  mov al, [rsi]
//  mov [rdi], al
//  inc rsi
//  inc rdi
//  dec rdx
//  jne @TLoop
//
//@Done:
//end;

//{$ENDIF}

////////////////////////////////////////////////////////////////////////////////
{=== Runtime instruction detection ========================================}
////////////////////////////////////////////////////////////////////////////////

{$IFDEF CPUX86_64}
{ AVX2 detection: needs the instruction (CPUID.7.0:EBX[5]) AND OS support
  for the YMM state (CPUID.1:ECX OSXSAVE+AVX and XGETBV(0) bits 1,2).
  cpuid clobbers RBX (callee-saved): always save it; never use inline. }
function DetectAVX2: Boolean; assembler; nostackframe;
asm
  push   rbx
  xor    eax, eax
  cpuid
  cmp    eax, 7
  jb     @no                      // leaf 7 unavailable
  mov    eax, 1
  cpuid
  and    ecx, $18000000           // OSXSAVE (27) + AVX (28)
  cmp    ecx, $18000000
  jne    @no
  xor    ecx, ecx
  xgetbv                          // edx:eax = XCR0
  and    eax, 6
  cmp    eax, 6                   // OS saves XMM and YMM
  jne    @no
  mov    eax, 7
  xor    ecx, ecx
  cpuid
  bt     ebx, 5                   // AVX2
  jnc    @no
  mov    eax, 1
  jmp    @done
@no:
  xor    eax, eax
@done:
  pop    rbx
end;

var
  GHasAVX2: Boolean = False;  // set in initialization

function CPUHasAVX2: Boolean; inline;
begin
  Result := GHasAVX2;
end;

function CPUHasSSE2: Boolean; inline;
begin
  Result := True; // SSE2 is part of the x86_64 baseline
end;
{$ENDIF}

{$IFDEF CPUARM}
function CPUHasNEON: Boolean;
begin
  {$IFDEF FPC_HAS_NEON}
  Result := True;
  {$ELSE}
  // could check /proc/cpuinfo or getauxval(AT_HWCAP)
  Result := FileExists('/proc/self/auxv'); // simplified
  {$ENDIF}
end;
{$ENDIF}
                                                                                
{///////////////////////////////////////////////////////////////////////////////
 === Dynamic initialization =================================================
///////////////////////////////////////////////////////////////////////////////}

procedure InitMemOps;
var
  i: Integer;
begin
  if not Assigned(OpList) then begin
    OpList:=TBlockOpList.Create;
    OpList.Sorted:=true;
  end;

  //not optimized, available on any modern architecture.
  OpList.Add( 8, OpSet(@MemXor_64bits, @MemSum_64bits));
  OpList.Add( 4, OpSet(@MemXor_32bits, @MemSum_32bits));
  OpList.Add( 2, OpSet(@MemXor_16bits, @MemSum_16bits));
  OpList.Add( 1, OpSet(@MemXor_8bits , @MemSum_8bits));

  {$IF DEFINED(CPUX86_64)}
  if CPUHasAVX2   then   OpList.Add(32, OpSet(@MemXor_AVX2,   @MemSum_AVX2));
                         OpList.Add(16, OpSet(@MemXor_SSE2,   @MemSum_SSE2)); //sse2 has been around for at least 20 years.
  {$ELSEIF DEFINED(CPUARM)}
  //TODO: register NEON once MemSum_NEON exists (SumProc cannot be nil).
  //if CPUHasNEON then OpList.Add(16, OpSet(@MemXor_NEON, @MemSum_NEON));
  {$ENDIF}
end;

////////////////////////////////////////////////////////////////////////////////
{=== Public function ======================================================}   
////////////////////////////////////////////////////////////////////////////////

procedure MemXorAuto(Dst, Src: Pointer; Count: SizeUInt);
var
  RemainingBytes:SizeUInt;
  aDst,
  aSrc: Pointer;
  i: Integer;
begin
  if not Assigned(OpList) then
    InitMemOps;

  RemainingBytes:=Count;
  aSrc:=Src;
  aDst:=Dst;
  while RemainingBytes>0 do begin
    for i:=OpList.Count-1 downto 0 do begin //from the largest block to the smallest
      if OpList.Keys[i]<=RemainingBytes then begin
        OpList.Data[i].XorProc(aDst, aSrc, RemainingBytes);
        Break;
      end;
    end;
  end;
end;

function MemSumAuto(Src: Pointer; Count: SizeUInt): QWord;
var
  RemainingBytes:SizeUInt;
  aSrc: Pointer;
  i: Integer;
begin
  if not Assigned(OpList) then
    InitMemOps;

  Result:=0;;
  RemainingBytes:=Count;
  aSrc:=Src;
  while RemainingBytes>0 do begin
    for i:=OpList.Count-1 downto 0 do begin //from the largest block to the smallest
      if OpList.Keys[i]<=RemainingBytes then begin
        Result:=Result+OpList.Data[i].SumProc(aSrc, RemainingBytes);
        Break;
      end;
    end;
  end;
end;

procedure SwapRB_SetA(data: PByte; size: NativeInt; AlphaValue:Byte = 255);
begin
  if size < 4 then Exit;

  {$IFDEF CPUX86_64}
  if CPUHasAVX2 then begin
    SwapRB_SetA_AVX2(data, size, AlphaValue);
    Exit;
  end;

  if CPUHasSSE2 then begin
    SwapRB_SetA_SSE2(data, size, AlphaValue);
    Exit;
  end;
  {$ENDIF}

  {$IFDEF CPUARM}
  {$ENDIF}

  // fallback
  SwapRB_SetA_Scalar(data, size, AlphaValue);
end;

initialization
  {$IFDEF CPUX86_64}
  GHasAVX2 := DetectAVX2;
  {$ENDIF}

finalization
  if Assigned(OpList) then
    FreeAndNil(OpList);

end.

