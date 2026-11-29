unit wd_simd;

{$mode ObjFPC}{$H+}
{$asmmode intel}
{$linklib c}

interface

uses
  Classes, SysUtils;

procedure MemXorAuto(Dst, Src: Pointer; Count: SizeUInt);
function  MemSumAuto(Src: Pointer; Count: SizeUInt):QWord;
//procedure MemMoveSIMD(Dst, Src: Pointer; Count: SizeInt); inline;
//procedure MemMove_AVX2(Dst, Src: Pointer; Count: SizeInt);
//procedure FlipVertical_AVX2(Dst, Src: PByte; Width, Height, LineSize: SizeInt);
procedure SwapRB_SetA(data: PByte; size: NativeInt; AlphaValue:Byte = 255);

// variantes expostas para testes/benchmark
procedure SwapRB_SetA_Scalar(data: PByte; size: NativeInt; AlphaValue:Byte = 255);
{$ifdef CPUX86_64}
procedure SwapRB_SetA_SSE2(data: PByte; size: NativeInt; AlphaValue:Byte = 255);
procedure SwapRB_SetA_AVX2(data: PByte; size: NativeInt; AlphaValue:Byte = 255);
{$endif}

function memcpy(dst, src: Pointer; n: NativeUInt): Pointer; cdecl;
  external 'c' name 'memcpy';

implementation

uses
  fgl
  {$IFDEF CPUARM}, simd {$ENDIF} // no FPC ARM NEON intrinsics
  ;

type
  TMemXorProc = procedure(var Dst, Src: Pointer; var Count: SizeUInt);
  TMemSumProc = function (var Src: Pointer; var Count: SizeUInt):QWord;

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

{ Variantes escalares: processam o maior multiplo do tamanho do bloco,
  avancam Dst/Src e deixam em Count o resto (bytes nao processados).
  Obs.: nada de variaveis locais inicializadas (seriam estaticas em FPC). }

procedure MemXor_8bits(var Dst, Src: Pointer; var Count: SizeUInt);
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

procedure MemXor_16bits(var Dst, Src: Pointer; var Count: SizeUInt);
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

procedure MemXor_32bits(var Dst, Src: Pointer; var Count: SizeUInt);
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

procedure MemXor_64bits(var Dst, Src: Pointer; var Count: SizeUInt);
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
procedure MemXor_SSE2(var Dst, Src: Pointer; var Count: SizeUInt);
assembler; nostackframe;
asm
  // Entradas:
  //   rdi = @Dst
  //   rsi = @Src
  //   rdx = @Count

  push rbx
  mov     rax, [rdi]        // Dst = conteúdo de @Dst
  mov     rbx, [rsi]        // Src = conteúdo de @Src
  mov     rcx, [rdx]        // Count = número de bytes a processar

  shr     rcx, 4            // divide Count / 16 = número de blocos SSE2 (16 bytes)
  jz      @remainder        // se menor que 16 bytes, pula para resto

@loop:
  movdqu  xmm0, [rax]       // lê 16 bytes de Dst (não alinhado)
  movdqu  xmm1, [rbx]       // le 16 bytes de Src (SSE legado exige alinhamento
  pxor    xmm0, xmm1        // em operando de memoria: carrega antes com movdqu)
  movdqu  [rax], xmm0       // grava resultado em Dst
  add     rax, 16           // avança ponteiros
  add     rbx, 16
  dec     rcx
  jnz     @loop             // repete até terminar blocos

@remainder:
  // trata os bytes restantes (< 16)
  mov     rcx, [rdx]
  and     rcx, 15           // rcx = Count mod 16
  push    rdx
  jz      @done             // nenhum resto → termina

@tail:
  mov     dl, [rax]         // lê 1 byte de Dst
  xor     dl, [rbx]         // faz XOR com Src
  mov     [rax], dl         // grava de volta
  inc     rax
  inc     rbx
  dec     rcx
  jnz     @tail

@done:
  pop     rdx
  // atualiza ponteiros e contador
  mov     [rdi], rax        // salva novo Dst
  mov     [rsi], rbx        // salva novo Src
  mov     [rdx], rcx        // Salva contagem restante.

  pop     rbx
end;

procedure MemXor_AVX2(var Dst, Src: Pointer; var Count: SizeUInt);
assembler; nostackframe;
asm
    // Entrada:
    //   [rdi] → Dst (ponteiro destino)
    //   [rsi] → Src (ponteiro origem)
    //   [rdx] → Count (tamanho em bytes)
    //
    // Saída:
    //   [rdi], [rsi], [rdx] atualizados após o processamento

    push rbx
    mov     rax, [rdi]        // Dst
    mov     rbx, [rsi]        // Src
    mov     rcx, [rdx]        // Count (em bytes)

    cmp     rcx, 32
    jb      @tail             // se menor que 32 bytes, pula direto pro tail

    // ----------------------------------------------------------
    // Loop principal AVX2 - processa blocos de 32 bytes
    // ----------------------------------------------------------
    shr     rcx, 5            // divide por 32 → número de blocos
@loop:
    vmovdqu ymm0, [rax]       // carrega 32 bytes de Dst
    vpxor   ymm0, ymm0, [rbx] // XOR com Src
    vmovdqu [rax], ymm0       // grava de volta em Dst
    add     rax, 32
    add     rbx, 32
    dec     rcx
    jnz     @loop

    // ----------------------------------------------------------
    // Tail (restante menor que 32 bytes)
    // ----------------------------------------------------------
@tail:
    mov     rcx, [rdx]        // Count total
    and     rcx, 31           // Count % 32 → bytes restantes
    push    rdx               //salva rdx
    jz      @done             // se não há resto, encerra

@tail_loop:
    mov     dl, [rbx]         // lê 1 byte de Src
    xor     [rax], dl         // aplica XOR sobre Dst
    inc     rax               // avança Dst
    inc     rbx               // avança Src
    dec     rcx               // decrementa contador de tail
    jnz     @tail_loop        // repete até zerar

    // ----------------------------------------------------------
    // Atualização de ponteiros e contador
    // ----------------------------------------------------------
@done:
    pop     rdx
    mov     [rdi], rax        // atualiza Dst (posição final)
    mov     [rsi], rbx        // atualiza Src (posição final)
    mov     [rdx], rcx

    vzeroupper                // limpa partes altas YMM → evita penalidade AVX/SSE
    pop     rbx
end;

{$ENDIF}

{$IFDEF CPUARM}
procedure MemXor_NEON(var Dst, Src: Pointer; var Count: SizeUInt);
assembler; nostackframe;
asm
  // Registros de entrada (endereços dos vars):
  //   x0 = &DstVar
  //   x1 = &SrcVar
  //   x2 = &CountVar
  //
  // Vamos carregar o conteúdo:
  ldr     x3, [x0]           ; x3 := Dst (ponteiro destino)
  ldr     x4, [x1]           ; x4 := Src (ponteiro origem)
  ldr     x5, [x2]           ; x5 := Count (nº de bytes)

  // Se Count < 16, pula direto para tail (tratamento escalar)
  cmp     x5, #16
  blt     @tail

  // preparar contador de blocos: nBlocks = Count >> 4  (16 bytes por bloco)
  lsr     x6, x5, #4         ; x6 := Count div 16

@loop:
  // carregar 16 bytes de Src e 16 bytes de Dst (sem post-increment)
  ld1     {v0.16b}, [x4]     ; v0 = src[0..15]
  ld1     {v1.16b}, [x3]     ; v1 = dst[0..15]

  // realizar XOR vetorial: v2 = v1 XOR v0  (dst XOR src)
  eor     v2.16b, v1.16b, v0.16b

  // armazenar resultado em Dst
  st1     {v2.16b}, [x3]     ; dst[0..15] := v2

  // avançar ponteiros em 16 bytes para o próximo bloco
  add     x4, x4, #16        ; src += 16
  add     x3, x3, #16        ; dst += 16

  // decrementar contador de blocos e repetir se necessário
  subs    x6, x6, #1
  bne     @loop

  // agora processa o tail (Count % 16)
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
  // grava de volta os ponteiros atualizados nos vars passados por referência
  str     x3, [x0]           ; grava Dst atual (ponteiro final)
  str     x4, [x1]           ; grava Src atual (ponteiro final)

  // atualiza Count := Count % 16 e grava de volta
  and     x5, x5, #15
  str     x5, [x2]

  // retorna (R0..R7 não precisam ser restaurados aqui — nostackframe)
end;
{$ENDIF}

////////////////////////////////////////////////////////////////////////////////
// SUM PROCs
////////////////////////////////////////////////////////////////////////////////

{ Todas as variantes retornam a soma dos BYTES (mesma semantica do psadbw);
  a captura so depende de "soma = 0 <=> todos os bytes = 0". }

function MemSum_8bits(var Src: Pointer; var Count: SizeUInt):QWord;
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
  // soma os 8 bytes de V em paralelo (SWAR)
  V := (V and $00FF00FF00FF00FF) + ((V shr 8) and $00FF00FF00FF00FF);
  V := (V and $0000FFFF0000FFFF) + ((V shr 16) and $0000FFFF0000FFFF);
  Result := (V and $00000000FFFFFFFF) + (V shr 32);
end;

function MemSum_16bits(var Src: Pointer; var Count: SizeUInt):QWord;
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

function MemSum_32bits(var Src: Pointer; var Count: SizeUInt):QWord;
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

function MemSum_64bits(var Src: Pointer; var Count: SizeUInt):QWord;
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

function MemSum_SSE2(var Src: Pointer; var Count: SizeUInt): QWord;
assembler; nostackframe;
asm
  push rbx
  push r12

  mov     rbx, [rdi]          // RBX = Src
  mov     rcx, [rsi]          // RCX = Count

  pxor    xmm0, xmm0          // acumulador SSE2
  pxor    xmm7, xmm7          // zero constante
  xor     rax, rax            // acumulador final

  cmp     rcx, 16
  jb      @Resto

@Loop16:
  movdqu  xmm1, [rbx]         // lê 16 bytes
  psadbw  xmm1, xmm7          // soma [0..7] e [8..15]

  paddq   xmm0, xmm1          // acumula em xmm0 (dois QWORDs)

  add     rbx, 16
  sub     rcx, 16
  cmp     rcx, 16
  jae     @Loop16

@ReduceXMM0:
  // xmm0 contém: [HighQword | LowQword]
  // Queremos: RAX = LowQword + HighQword

  movdqa  xmm2, xmm0          // cópia
  psrldq  xmm2, 8             // move HighQword para posição de LowQword
  paddq   xmm0, xmm2          // xmm0.low = soma das duas metades
  movq    rax, xmm0           // extrai o QWORD final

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
  mov     [rdi], rbx          // devolve Src atualizado
  mov     [rsi], rcx          // devolve Count restante (idealmente 0)

  pop     r12
  pop     rbx
end;

function MemSum_AVX2(var Src: Pointer; var Count: SizeUInt): QWord; 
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
  vpxor   ymm7, ymm7, ymm7    // ymm7 = zero (constante)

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
{=== Funcoes inverter R <-> B e A:=255 ========================================}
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
{ BGRX -> RGBA com A := AlphaValue. Rotinas assembler puras (ABI SysV):
  rdi = data, rsi = size (bytes), dl = AlphaValue.
  Pixel como dword LE: 0xXXRRGGBB -> 0xAABBGGRR
  out = (p and $FF00) or ((p shr 16) and $FF) or ((p and $FF) shl 16) or (A shl 24)
  Usa so instrucoes SSE2 / AVX2 de fato (sem pshufb = SSSE3) e nenhuma
  constante em memoria (sem requisitos de alinhamento). }

procedure SwapRB_SetA_SSE2(data: PByte; size: NativeInt; AlphaValue:Byte = 255);
assembler; nostackframe;
asm
  movzx  r10d, dl
  shl    r10d, 24              // r10d = A shl 24
  movd   xmm5, r10d
  pshufd xmm5, xmm5, 0         // alpha
  mov    eax, $FF00
  movd   xmm6, eax
  pshufd xmm6, xmm6, 0         // mascara G
  mov    eax, $FF
  movd   xmm7, eax
  pshufd xmm7, xmm7, 0         // mascara byte baixo

  mov    rcx, rsi
  shr    rcx, 4                // blocos de 16 bytes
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
  shr    rcx, 2                // pixels restantes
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

procedure SwapRB_SetA_AVX2(data: PByte; size: NativeInt; AlphaValue:Byte = 255);
assembler; nostackframe;
asm
  movzx  r10d, dl
  shl    r10d, 24
  vmovd  xmm5, r10d
  vpbroadcastd ymm5, xmm5      // alpha
  mov    eax, $FF00
  vmovd  xmm6, eax
  vpbroadcastd ymm6, xmm6      // mascara G
  mov    eax, $FF
  vmovd  xmm7, eax
  vpbroadcastd ymm7, xmm7      // mascara byte baixo

  mov    rcx, rsi
  shr    rcx, 5                // blocos de 32 bytes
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
{$endif}


////////////////////////////////////////////////////////////////////////////////
{=== Funcoes para fazer flip vertical =========================================}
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
//  dec r9                      // último índice (Height-1)
//  imul r9, r8                 // r9 = (Height-1)*LineSize -> offset inicial
//
//@NextLine:
//  mov r10, r8                 // r10 = contador de bytes por linha
//  lea r11, [rsi + r9]         // r11 = ponteiro da linha src correspondente (de baixo pra cima)
//  mov r12, rdi                // r12 = ponteiro destino da linha top-down
//
//@CopyLoop:
//  cmp r10, 128
//  jb @Tail
//
//  // Unroll x4 — 4 × 32 B = 128 bytes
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
//  // copiar byte-a-byte o resto (≤31 bytes)
//@BLoop:
//  mov al, [r11]
//  mov [r12], al
//  inc r11
//  inc r12
//  dec r10
//  jnz @BLoop
//
//@Next:
//  add rdi, r8       // próxima linha destino (top-down)
//  sub r9, r8        // próxima linha origem (bottom-up)
//  dec rcx
//  jnz @NextLine
//
//  vzeroupper
//end;

//{$ENDIF}

////////////////////////////////////////////////////////////////////////////////
{=== Funcoes para mover dados SIMD ============================================}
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
//  jz @Done                // nada a fazer
//
//  //-----------------------------------------
//  // Ajustar ambos ponteiros para o FINAL
//  //-----------------------------------------
//  lea rsi, [rsi + rdx - 1]       // src -> ultimo byte
//  lea rdi, [rdi + rdx - 1]       // dst -> ultimo byte
//
//  //-----------------------------------------
//  // Cópia com blocos de 32 bytes (AVX2)
//  //-----------------------------------------
//  cmp rdx, 32
//  jb @Tail                       // menos que 32 bytes? vai pro tail
//
//@Loop32:
//  // mover rsi e rdi de 32 bytes para trás
//  sub rsi, 31
//  sub rdi, 31
//
//  vmovdqu ymm0, [rsi]
//  vmovdqu [rdi], ymm0
//
//  sub rsi, 1      // equivalente a rsi -= 32
//  sub rdi, 1
//  sub rdx, 32
//  cmp rdx, 32
//  jae @Loop32
//
//@Tail:
//  //-----------------------------------------
//  // Tail COPY (sempre backward)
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
{=== Detecta instruções em tempo de execução ===============================}
////////////////////////////////////////////////////////////////////////////////

{$IFDEF CPUX86_64}
{ Deteccao de AVX2: precisa da instrucao (CPUID.7.0:EBX[5]) E do suporte do
  SO ao estado YMM (CPUID.1:ECX OSXSAVE+AVX e XGETBV(0) bits 1,2).
  cpuid sobrescreve RBX (callee-saved): salvar sempre; nunca usar inline. }
function DetectAVX2: Boolean; assembler; nostackframe;
asm
  push   rbx
  xor    eax, eax
  cpuid
  cmp    eax, 7
  jb     @no                      // folha 7 indisponivel
  mov    eax, 1
  cpuid
  and    ecx, $18000000           // OSXSAVE (27) + AVX (28)
  cmp    ecx, $18000000
  jne    @no
  xor    ecx, ecx
  xgetbv                          // edx:eax = XCR0
  and    eax, 6
  cmp    eax, 6                   // SO salva XMM e YMM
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
  GHasAVX2: Boolean = False;  // definido na initialization

function CPUHasAVX2: Boolean; inline;
begin
  Result := GHasAVX2;
end;

function CPUHasSSE2: Boolean; inline;
begin
  Result := True; // SSE2 faz parte da base do x86_64
end;
{$ENDIF}

{$IFDEF CPUARM}
function CPUHasNEON: Boolean;
begin
  {$IFDEF FPC_HAS_NEON}
  Result := True;
  {$ELSE}
  // pode testar via /proc/cpuinfo ou getauxval(AT_HWCAP)
  Result := FileExists('/proc/self/auxv'); // simplificado
  {$ENDIF}
end;
{$ENDIF}
                                                                                
{///////////////////////////////////////////////////////////////////////////////
 === Inicialização dinâmica ===============================================
///////////////////////////////////////////////////////////////////////////////}

procedure InitMemOps;
var
  i: Integer;
begin
  if not Assigned(OpList) then begin
    OpList:=TBlockOpList.Create;
    OpList.Sorted:=true;
  end;

  //nao otimizados, disponiveis em qualquer arquitetura moderna.
  OpList.Add( 8, OpSet(@MemXor_64bits, @MemSum_64bits));
  OpList.Add( 4, OpSet(@MemXor_32bits, @MemSum_32bits));
  OpList.Add( 2, OpSet(@MemXor_16bits, @MemSum_16bits));
  OpList.Add( 1, OpSet(@MemXor_8bits , @MemSum_8bits));

  {$IF DEFINED(CPUX86_64)}
  if CPUHasAVX2   then   OpList.Add(32, OpSet(@MemXor_AVX2,   @MemSum_AVX2));
                         OpList.Add(16, OpSet(@MemXor_SSE2,   @MemSum_SSE2)); //sse2 existe a pelo menos 20 anos.
  {$ELSEIF DEFINED(CPUARM)}
  //TODO: registrar NEON quando MemSum_NEON existir (SumProc nao pode ser nil).
  //if CPUHasNEON then OpList.Add(16, OpSet(@MemXor_NEON, @MemSum_NEON));
  {$ENDIF}
end;

////////////////////////////////////////////////////////////////////////////////
{=== Função pública ========================================================}   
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
    for i:=OpList.Count-1 downto 0 do begin //do maior bloco para o menor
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
    for i:=OpList.Count-1 downto 0 do begin //do maior bloco para o menor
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

