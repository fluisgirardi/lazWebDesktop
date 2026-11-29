unit wd_auth;

{ Autenticacao de usuarios do WebDesktop.

  - TWDCustomAuthenticator: classe base. Para integrar com PAM, LDAP, banco de
    dados etc., herde dela e implemente DoAuthenticate.
  - TWDUserListAuthenticator: lista de usuarios configuravel no Object
    Inspector. Senha em texto puro ou 'sha256:<hex>' (sha256 da senha).
  - TWDTokenStore: tokens de acesso emitidos no login (usados pelo WebSocket).

  IMPORTANTE: Authenticate e chamado na thread HTTP, nao na thread principal. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils;

type
  { Dados do usuario autenticado; tambem carrega ajustes por usuario
    (0 / '' = usar o padrao do TWebDesktopServer). }
  TWDAuthInfo = record
    UserName: String;
    { Identificador do usuario no seu sistema (id do banco, uidNumber do LDAP,
      GUID...). Exportado para a sessao como WEBDESKTOP_UID ('' = UserName). }
    UserId: String;
    IsAdmin: Boolean;
    Width, Height: Integer;
    SessionCommand: String;
    HomeDir: String;      // HOME dos apps da sessao ('' = UserHomeBase/<usuario>)
    SystemUser: String;   // reservado: executar a sessao como outro usuario do SO
  end;

  { TWDCustomAuthenticator }

  TWDCustomAuthenticator = class(TComponent)
  protected
    function DoAuthenticate(const AUser, APassword: String;
      var AInfo: TWDAuthInfo): Boolean; virtual; abstract;
  public
    function Authenticate(const AUser, APassword: String;
      out AInfo: TWDAuthInfo): Boolean;
  end;

  { TWDUserItem }

  TWDUserItem = class(TCollectionItem)
  private
    FUserName, FUserId, FPassword, FSessionCommand, FHomeDir, FSystemUser: String;
    FEnabled, FIsAdmin: Boolean;
    FWidth, FHeight: Integer;
  protected
    function GetDisplayName: String; override;
  public
    constructor Create(ACollection: TCollection); override;
    procedure Assign(Source: TPersistent); override;
  published
    property UserName: String read FUserName write FUserName;
    property UserId: String read FUserId write FUserId;
    { Texto puro ou 'sha256:<hex minusculo>' }
    property Password: String read FPassword write FPassword;
    property Enabled: Boolean read FEnabled write FEnabled default True;
    property IsAdmin: Boolean read FIsAdmin write FIsAdmin default False;
    property Width: Integer read FWidth write FWidth default 0;
    property Height: Integer read FHeight write FHeight default 0;
    property SessionCommand: String read FSessionCommand write FSessionCommand;
    property HomeDir: String read FHomeDir write FHomeDir;
    property SystemUser: String read FSystemUser write FSystemUser;
  end;

  { TWDUserCollection }

  TWDUserCollection = class(TOwnedCollection)
  private
    function GetItem(Index: Integer): TWDUserItem;
  public
    function Add: TWDUserItem;
    function Find(const AUserName: String): TWDUserItem;
    property Items[Index: Integer]: TWDUserItem read GetItem; default;
  end;

  { TWDUserListAuthenticator }

  TWDUserListAuthenticator = class(TWDCustomAuthenticator)
  private
    FUsers: TWDUserCollection;
    FLock: TRTLCriticalSection;
    procedure SetUsers(AValue: TWDUserCollection);
  protected
    function DoAuthenticate(const AUser, APassword: String;
      var AInfo: TWDAuthInfo): Boolean; override;
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;
    { Use estes metodos para alterar a lista com o servidor ativo (thread-safe). }
    procedure AddUser(const AUserName, APassword: String; AIsAdmin: Boolean = False;
      const AUserId: String = '');
    procedure RemoveUser(const AUserName: String);
    class function HashPassword(const APassword: String): String;
  published
    property Users: TWDUserCollection read FUsers write SetUsers;
  end;

  { TWDTokenStore - thread-safe }

  TWDTokenStore = class
  private
    FLock: TRTLCriticalSection;
    FTokens: TStringList;  // token -> TWDTokenEntry
    FLifetimeSec: Integer;
  public
    constructor Create;
    destructor Destroy; override;
    function Issue(const AInfo: TWDAuthInfo): String;
    function Validate(const AToken: String; out AInfo: TWDAuthInfo): Boolean;
    procedure Revoke(const AToken: String);
    procedure RevokeUser(const AUserName: String);
    procedure Purge;
    property LifetimeSec: Integer read FLifetimeSec write FLifetimeSec;
  end;

implementation

uses
  fpsha256, wd_utils;

type
  TWDTokenEntry = class
    Info: TWDAuthInfo;
    Expires: QWord; // GetTickCount64
  end;

{ TWDCustomAuthenticator }

function TWDCustomAuthenticator.Authenticate(const AUser, APassword: String;
  out AInfo: TWDAuthInfo): Boolean;
begin
  AInfo := Default(TWDAuthInfo);
  AInfo.UserName := AUser;
  Result := (AUser <> '') and DoAuthenticate(AUser, APassword, AInfo);
end;

{ TWDUserItem }

constructor TWDUserItem.Create(ACollection: TCollection);
begin
  inherited Create(ACollection);
  FEnabled := True;
end;

function TWDUserItem.GetDisplayName: String;
begin
  Result := FUserName;
  if Result = '' then Result := inherited GetDisplayName;
end;

procedure TWDUserItem.Assign(Source: TPersistent);
var
  S: TWDUserItem;
begin
  if Source is TWDUserItem then begin
    S := TWDUserItem(Source);
    FUserName := S.FUserName;
    FUserId := S.FUserId;
    FPassword := S.FPassword;
    FEnabled := S.FEnabled;
    FIsAdmin := S.FIsAdmin;
    FWidth := S.FWidth;
    FHeight := S.FHeight;
    FSessionCommand := S.FSessionCommand;
    FHomeDir := S.FHomeDir;
    FSystemUser := S.FSystemUser;
  end else
    inherited Assign(Source);
end;

{ TWDUserCollection }

function TWDUserCollection.GetItem(Index: Integer): TWDUserItem;
begin
  Result := TWDUserItem(inherited GetItem(Index));
end;

function TWDUserCollection.Add: TWDUserItem;
begin
  Result := TWDUserItem(inherited Add);
end;

function TWDUserCollection.Find(const AUserName: String): TWDUserItem;
var
  i: Integer;
begin
  for i := 0 to Count - 1 do
    if Items[i].UserName = AUserName then Exit(Items[i]);
  Result := nil;
end;

{ TWDUserListAuthenticator }

constructor TWDUserListAuthenticator.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  FUsers := TWDUserCollection.Create(Self, TWDUserItem);
  InitCriticalSection(FLock);
end;

destructor TWDUserListAuthenticator.Destroy;
begin
  FUsers.Free;
  DoneCriticalSection(FLock);
  inherited Destroy;
end;

procedure TWDUserListAuthenticator.SetUsers(AValue: TWDUserCollection);
begin
  EnterCriticalSection(FLock);
  try
    FUsers.Assign(AValue);
  finally
    LeaveCriticalSection(FLock);
  end;
end;

class function TWDUserListAuthenticator.HashPassword(const APassword: String): String;
var
  Hex: AnsiString;
begin
  TSHA256.DigestHexa(TEncoding.UTF8.GetBytes(UnicodeString(APassword)), Hex);
  Result := 'sha256:' + LowerCase(Hex);
end;

function TWDUserListAuthenticator.DoAuthenticate(const AUser, APassword: String;
  var AInfo: TWDAuthInfo): Boolean;
var
  U: TWDUserItem;
  Stored: String;
begin
  Result := False;
  EnterCriticalSection(FLock);
  try
    U := FUsers.Find(AUser);
    if (U = nil) or not U.Enabled then Exit;
    Stored := U.Password;
    if Copy(Stored, 1, 7) = 'sha256:' then
      Result := SecureEquals(LowerCase(Stored), HashPassword(APassword))
    else
      Result := SecureEquals(Stored, APassword);
    if Result then begin
      AInfo.UserId := U.UserId;
      AInfo.IsAdmin := U.IsAdmin;
      AInfo.Width := U.Width;
      AInfo.Height := U.Height;
      AInfo.SessionCommand := U.SessionCommand;
      AInfo.HomeDir := U.HomeDir;
      AInfo.SystemUser := U.SystemUser;
    end;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TWDUserListAuthenticator.AddUser(const AUserName, APassword: String;
  AIsAdmin: Boolean; const AUserId: String);
var
  U: TWDUserItem;
begin
  EnterCriticalSection(FLock);
  try
    U := FUsers.Find(AUserName);
    if U = nil then U := FUsers.Add;
    U.UserName := AUserName;
    U.Password := APassword;
    U.IsAdmin := AIsAdmin;
    U.UserId := AUserId;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TWDUserListAuthenticator.RemoveUser(const AUserName: String);
var
  U: TWDUserItem;
begin
  EnterCriticalSection(FLock);
  try
    U := FUsers.Find(AUserName);
    if U <> nil then U.Free;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

{ TWDTokenStore }

constructor TWDTokenStore.Create;
begin
  inherited Create;
  InitCriticalSection(FLock);
  FTokens := TStringList.Create;
  FTokens.Sorted := True;
  FTokens.OwnsObjects := True;
  FLifetimeSec := 12 * 3600;
end;

destructor TWDTokenStore.Destroy;
begin
  FTokens.Free;
  DoneCriticalSection(FLock);
  inherited Destroy;
end;

function TWDTokenStore.Issue(const AInfo: TWDAuthInfo): String;
var
  E: TWDTokenEntry;
begin
  Result := RandomHex(24);
  E := TWDTokenEntry.Create;
  E.Info := AInfo;
  E.Expires := GetTickCount64 + QWord(FLifetimeSec) * 1000;
  EnterCriticalSection(FLock);
  try
    FTokens.AddObject(Result, E);
  finally
    LeaveCriticalSection(FLock);
  end;
end;

function TWDTokenStore.Validate(const AToken: String; out AInfo: TWDAuthInfo): Boolean;
var
  i: Integer;
  E: TWDTokenEntry;
begin
  AInfo := Default(TWDAuthInfo);
  Result := False;
  EnterCriticalSection(FLock);
  try
    i := FTokens.IndexOf(AToken);
    if i < 0 then Exit;
    E := TWDTokenEntry(FTokens.Objects[i]);
    if E.Expires < GetTickCount64 then begin
      FTokens.Delete(i);
      Exit;
    end;
    AInfo := E.Info;
    Result := True;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TWDTokenStore.Revoke(const AToken: String);
var
  i: Integer;
begin
  EnterCriticalSection(FLock);
  try
    i := FTokens.IndexOf(AToken);
    if i >= 0 then FTokens.Delete(i);
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TWDTokenStore.RevokeUser(const AUserName: String);
var
  i: Integer;
begin
  EnterCriticalSection(FLock);
  try
    for i := FTokens.Count - 1 downto 0 do
      if TWDTokenEntry(FTokens.Objects[i]).Info.UserName = AUserName then
        FTokens.Delete(i);
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TWDTokenStore.Purge;
var
  i: Integer;
  Now_: QWord;
begin
  Now_ := GetTickCount64;
  EnterCriticalSection(FLock);
  try
    for i := FTokens.Count - 1 downto 0 do
      if TWDTokenEntry(FTokens.Objects[i]).Expires < Now_ then
        FTokens.Delete(i);
  finally
    LeaveCriticalSection(FLock);
  end;
end;

end.
