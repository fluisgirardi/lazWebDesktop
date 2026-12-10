unit wd_protocol;

(* WebDesktop protocol v1 (WebSocket).

  Server -> client, BINARY message, fixed 32-byte header (little endian):
    0  u8   MsgType   (WD_MSG_xxx constants)
    1  u8   Flags     (bit0 = payload compressed with zstd)
    2  u16  Version   (WD_PROTOCOL_VERSION)
    4  u16  Width     total desktop width   (cursor: cursor width)
    6  u16  Height    total desktop height  (cursor: cursor height)
    8  u16  RectX     region covered by the payload (cursor: hotspot X)
    10 u16  RectY                                   (cursor: hotspot Y)
    12 u16  RectW
    14 u16  RectH
    16 u32  RawSize   uncompressed payload size
    20 i16  PointerX  pointer position on the virtual desktop
    22 i16  PointerY
    24 u32  Sequence  frame sequence number
    28 u32  TimeMs    timestamp (ms, server monotonic clock, truncated)
    32 ...  payload

  KEYFRAME : payload = RGBA pixels (top-down) of region Rect -> replaces.
              Width/Height may change (desktop resized): resize the canvas.
  XORDELTA : payload = RGBA XOR between current and previous frame in Rect.
  CURSOR   : payload = uncompressed RGBA of the cursor (Width x Height).
  POINTER  : no payload, only updates PointerX/PointerY.

  Server -> client, TEXT message: control JSON
    {"t":"hello","session":"..","user":"..","uid":"..","display":"..",
     "w":W,"h":H,"resize":true|false,"form":"<class>|"}
    {"t":"error","code":"..","args":[..],"msg":"..","auth":true?}
    {"t":"bye","code":"..","args":[..],"reason":"..","logout":true|false}
    code/args: a message the client translates (table WDReason below; the
    client keeps the same keys, with {0} {1} for the args). msg/reason: the
    same text in English, shown when the client does not know the code. A
    reason without code (CloseSession with a custom text) is shown as is.
    HTTP API errors: {"error":"<English text>","code":".."}.

  Client -> server, TEXT message, space-separated fields:
    a <token> [w h [form [lang]]]  authenticates the connection (mandatory
                       first message); w h = resolution wanted by the client
                       (optional; 0 0 = none); form = class name of a
                       /screen/<class> page (its own session showing that
                       form), '-' = none; lang = the browser's language
                       (BCP 47, e.g. pt-BR), given to the session programs
                       as WEBDESKTOP_LANG
    m <x> <y>          move pointer
    b <button> <0|1>   X11 button (1 left, 2 middle, 3 right, 4/5 wheel, 8/9 back/forward)
    k <keysym> <0|1>   key (X11 keysym)
    r                  request a keyframe
    z <w> <h>          resize request (honored in rmClientDynamic)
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
                  ikReleaseAll); // internal: release stuck keys/buttons (client left)

  TWDInputEvent = record
    Kind: TWDInputKind;
    A, B: Integer;   // m: x,y | b: button,pressed | k: keysym,pressed | z, a: w,h
    Text: String;    // a: token
    Arg: String;     // a: form class ('' = normal desktop session)
    Lang: String;    // a: browser language ('' = unknown)
  end;

  { A message for the browser: Code + Args are translated by the client;
    Text is the English fallback (or a custom text when Code = ''). }
  TWDReason = record
    Code: String;
    Args: array of String;
    Text: String;
  end;

const
  WD_MIN_WIDTH = 320;
  WD_MIN_HEIGHT = 200;

function ParseInputMessage(const S: String; out Ev: TWDInputEvent): Boolean;
function JSONEscape(const S: String): String;

{ Reason with a library message code (English text from the table) }
function WDReason(const ACode: String; const AArgs: array of String): TWDReason;
{ Reason with a text of the application (no code: shown as is) }
function WDCustomReason(const AText: String): TWDReason;
{ {"t":"error",...} and {"t":"bye",...} control messages }
function WDErrorJSON(const R: TWDReason; AAuth: Boolean = False): String;
function WDByeJSON(const R: TWDReason; ALogout: Boolean): String;
{ {"error":"..","code":".."} body of the HTTP API }
function WDHttpErrorJSON(const R: TWDReason): String;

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

// BCP 47 tag, loosely: letters, digits and '-', up to 35 chars
function ValidLang(const S: String): Boolean;
var
  C: Char;
begin
  Result := (S <> '') and (Length(S) <= 35);
  if Result then
    for C in S do
      if not (C in ['A'..'Z', 'a'..'z', '0'..'9', '-']) then Exit(False);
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
  Ev.Arg := '';
  Ev.Lang := '';
  Result := False;
  if S = '' then Exit;
  P := 1;
  Cmd := NextField(S, P);
  if Length(Cmd) <> 1 then Exit;
  case Cmd[1] of
    'a': begin
           // a <token> [width height]  (resolution wanted by the client)
           Ev.Kind := ikAuth;
           Ev.Text := NextField(S, P);
           if not TryStrToInt(NextField(S, P), Ev.A) then Ev.A := 0;
           if not TryStrToInt(NextField(S, P), Ev.B) then Ev.B := 0;
           Ev.Arg := NextField(S, P);
           if Ev.Arg = '-' then Ev.Arg := '';
           Ev.Lang := NextField(S, P);
           if not ValidLang(Ev.Lang) then Ev.Lang := '';
         end;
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

const
  { English texts of the message codes; client/webdesktop.js has the same
    keys (and their translations). }
  ReasonTexts: array[0..15, 0..1] of String = (
    ('bad_login',          'Invalid user name or password'),
    ('too_many_attempts',  'Too many attempts. Wait a few seconds.'),
    ('access_denied',      'Access denied'),
    ('session_not_found',  'Session not found'),
    ('login_expired',      'Login expired or invalid'),
    ('screen_unavailable', 'Screen "{0}" is not available'),
    ('session_limit',      'Session limit reached'),
    ('backend_unavailable', 'Backend "{0}" is not available on this platform'),
    ('backend_max_sessions', 'The backend "{0}" allows only {1} session(s) (use SessionPolicy = spShared)'),
    ('start_failed',       'The session could not be started: {0}'),
    ('display_ended',      'The session display ended ({0})'),
    ('app_exited',         'The program ended (exit code {0})'),
    ('idle',               'Session closed after being idle'),
    ('server_stopped',     'Server stopped'),
    ('closed_by_admin',    'Closed by the administrator'),
    ('closed',             'Session closed')
  );

function WDReason(const ACode: String; const AArgs: array of String): TWDReason;
var
  i: Integer;
  T: String;
begin
  Result.Code := ACode;
  SetLength(Result.Args, Length(AArgs));
  for i := 0 to High(AArgs) do Result.Args[i] := AArgs[i];
  T := ACode;
  for i := 0 to High(ReasonTexts) do
    if ReasonTexts[i, 0] = ACode then T := ReasonTexts[i, 1];
  for i := 0 to High(AArgs) do
    T := StringReplace(T, '{' + IntToStr(i) + '}', AArgs[i], [rfReplaceAll]);
  Result.Text := T;
end;

function WDCustomReason(const AText: String): TWDReason;
begin
  Result.Code := '';
  Result.Args := nil;
  Result.Text := AText;
end;

function CodeArgsJSON(const R: TWDReason): String;
var
  i: Integer;
begin
  Result := '';
  if R.Code = '' then Exit;
  Result := '"code":"' + JSONEscape(R.Code) + '","args":[';
  for i := 0 to High(R.Args) do begin
    if i > 0 then Result := Result + ',';
    Result := Result + '"' + JSONEscape(R.Args[i]) + '"';
  end;
  Result := Result + '],';
end;

function WDErrorJSON(const R: TWDReason; AAuth: Boolean): String;
begin
  Result := '{"t":"error",' + CodeArgsJSON(R) + '"msg":"' + JSONEscape(R.Text) + '"';
  if AAuth then Result := Result + ',"auth":true';
  Result := Result + '}';
end;

function WDByeJSON(const R: TWDReason; ALogout: Boolean): String;
begin
  Result := '{"t":"bye",' + CodeArgsJSON(R) + '"reason":"' + JSONEscape(R.Text) +
    '","logout":' + BoolToStr(ALogout, 'true', 'false') + '}';
end;

function WDHttpErrorJSON(const R: TWDReason): String;
begin
  Result := '{"error":"' + JSONEscape(R.Text) + '"';
  if R.Code <> '' then Result := Result + ',"code":"' + JSONEscape(R.Code) + '"';
  Result := Result + '}';
end;

end.
