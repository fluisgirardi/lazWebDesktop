unit wd_protocol;

(* Protocolo WebDesktop v1 (WebSocket).

  Servidor -> cliente, mensagem BINARIA, cabecalho fixo de 32 bytes (little endian):
    0  u8   MsgType   (constantes WD_MSG_xxx)
    1  u8   Flags     (bit0 = payload comprimido com zstd)
    2  u16  Version   (WD_PROTOCOL_VERSION)
    4  u16  Width     largura total do desktop (cursor: largura do cursor)
    6  u16  Height    altura total do desktop  (cursor: altura do cursor)
    8  u16  RectX     regiao coberta pelo payload (cursor: hotspot X)
    10 u16  RectY                                  (cursor: hotspot Y)
    12 u16  RectW
    14 u16  RectH
    16 u32  RawSize   tamanho do payload descomprimido
    20 i16  PointerX  posicao do ponteiro no desktop virtual
    22 i16  PointerY
    24 u32  Sequence  numero sequencial do quadro
    28 u32  TimeMs    timestamp (ms, relogio monotonic do servidor, truncado)
    32 ...  payload

  KEYFRAME : payload = pixels RGBA (top-down) da regiao Rect -> substitui.
  XORDELTA : payload = XOR RGBA entre quadro atual e anterior na regiao Rect.
  CURSOR   : payload = RGBA nao comprimido do cursor (Width x Height).
  POINTER  : sem payload, so atualiza PointerX/PointerY.

  Servidor -> cliente, mensagem TEXTO: JSON de controle
    {"t":"hello","session":"..","user":"..","w":W,"h":H}
    {"t":"error","msg":".."}   {"t":"bye","reason":".."}

  Cliente -> servidor, mensagem TEXTO, campos separados por espaco:
    a <token>          autentica a conexao (primeira mensagem obrigatoria)
    m <x> <y>          move ponteiro
    b <botao> <0|1>    botao X11 (1 esq, 2 meio, 3 dir, 4/5 roda, 8/9 voltar/avancar)
    k <keysym> <0|1>   tecla (keysym X11)
    r                  solicita keyframe
    z <w> <h>          (reservado) pedido de redimensionamento
    p                  ping (keep-alive)
*)

{$mode objfpc}{$H+}

interface

uses
  SysUtils;

const
  WD_PROTOCOL_VERSION = 1;
  WD_HEADER_SIZE      = 32;

  WD_MSG_KEYFRAME = 1;
  WD_MSG_XORDELTA = 2;
  WD_MSG_CURSOR   = 3;
  WD_MSG_POINTER  = 4;

  WD_FLAG_ZSTD    = $01;

type
  TWDFrameHeader = packed record
    MsgType: Byte;
    Flags: Byte;
    Version: Word;
    Width, Height: Word;
    RectX, RectY, RectW, RectH: Word;
    RawSize: LongWord;
    PointerX, PointerY: SmallInt;
    Sequence: LongWord;
    TimeMs: LongWord;
  end;
  PWDFrameHeader = ^TWDFrameHeader;

  TWDInputKind = (ikNone, ikAuth, ikMotion, ikButton, ikKey, ikRefresh,
                  ikResize, ikPing,
                  ikReleaseAll); // interno: solta teclas/botoes presos (cliente saiu)

  TWDInputEvent = record
    Kind: TWDInputKind;
    A, B: Integer;   // m: x,y | b: botao,pressionado | k: keysym,pressionado | z: w,h
    Text: String;    // a: token
  end;

function ParseInputMessage(const S: String; out Ev: TWDInputEvent): Boolean;
function JSONEscape(const S: String): String;

implementation

{$IF SizeOf(TWDFrameHeader) <> WD_HEADER_SIZE}
  {$ERROR TWDFrameHeader deve ter 32 bytes}
{$ENDIF}

function NextField(const S: String; var P: Integer): String;
var
  Start: Integer;
begin
  while (P <= Length(S)) and (S[P] = ' ') do Inc(P);
  Start := P;
  while (P <= Length(S)) and (S[P] <> ' ') do Inc(P);
  Result := Copy(S, Start, P - Start);
end;

function ParseInputMessage(const S: String; out Ev: TWDInputEvent): Boolean;
var
  P: Integer;
  Cmd: String;
begin
  Ev.Kind := ikNone;
  Ev.A := 0;
  Ev.B := 0;
  Ev.Text := '';
  Result := False;
  if S = '' then Exit;
  P := 1;
  Cmd := NextField(S, P);
  if Length(Cmd) <> 1 then Exit;
  case Cmd[1] of
    'a': begin Ev.Kind := ikAuth; Ev.Text := NextField(S, P); end;
    'm': begin
           Ev.Kind := ikMotion;
           if not TryStrToInt(NextField(S, P), Ev.A) then Exit;
           if not TryStrToInt(NextField(S, P), Ev.B) then Exit;
         end;
    'b': begin
           Ev.Kind := ikButton;
           if not TryStrToInt(NextField(S, P), Ev.A) then Exit;
           if not TryStrToInt(NextField(S, P), Ev.B) then Exit;
           if (Ev.A < 1) or (Ev.A > 9) then Exit;
         end;
    'k': begin
           Ev.Kind := ikKey;
           if not TryStrToInt(NextField(S, P), Ev.A) then Exit;
           if not TryStrToInt(NextField(S, P), Ev.B) then Exit;
           if Ev.A <= 0 then Exit;
         end;
    'r': Ev.Kind := ikRefresh;
    'z': begin
           Ev.Kind := ikResize;
           if not TryStrToInt(NextField(S, P), Ev.A) then Exit;
           if not TryStrToInt(NextField(S, P), Ev.B) then Exit;
         end;
    'p': Ev.Kind := ikPing;
  else
    Exit;
  end;
  Result := True;
end;

function JSONEscape(const S: String): String;
var
  C: Char;
begin
  Result := '';
  for C in S do
    case C of
      '"': Result := Result + '\"';
      '\': Result := Result + '\\';
      #0..#31: Result := Result + '\u' + IntToHex(Ord(C), 4);
    else
      Result := Result + C;
    end;
end;

end.
