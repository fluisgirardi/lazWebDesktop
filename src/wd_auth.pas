unit wd_auth;

{ WebDesktop user authentication.

  - TWDCustomAuthenticator: base class. To integrate with PAM, LDAP, a
    database etc., inherit from it and implement DoAuthenticate.
  - TWDUserListAuthenticator: user list editable in the Object Inspector.
    Passwords are stored as slow salted hashes (PBKDF2-HMAC-SHA256, see
    wd_password); generate them with HashPassword. Any other stored value
    (e.g. plain text) never matches.
  - TWDTokenStore: access tokens issued at login (used by the WebSocket).

  IMPORTANT: Authenticate is called on the HTTP thread, not the main thread. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils;

type
  { Authenticated user data; also carries per-user settings
    (0 / '' = use the TWebDesktopServer default). }
  TWDAuthInfo = record
    UserName: String;
    { User identifier in your system (database id, LDAP uidNumber,
      GUID...). Exported to the session as WEBDESKTOP_UID ('' = UserName). }
    UserId: String;
    IsAdmin: Boolean;
    Width, Height: Integer;
    SessionCommand: String;
    HomeDir: String;      // HOME for the session's apps ('' = UserHomeBase/<user>)
    { OS account the session runs as. Used by bkWinTerminalServices (filled
      by TWDWindowsAuthenticator); the password is kept only in memory,
      while the login token is valid, to log the session on. }
    SystemUser: String;
    SystemDomain: String;
    SystemPassword: String;
    { IP address (RemoteAddress) of the browser that logged in. Filled by the
      server from the login request, after the authenticator: an authenticator
      does not set it. Exported to the session (WDSession.RemoteIP). }
    RemoteIP: String;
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
    { 'pbkdf2_sha256$...' from TWDUserListAuthenticator.HashPassword (or
      webdesktopconsole --hash). Plain text is NOT accepted. }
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

  { Called on the HTTP thread after a successful login whose stored hash used
    fewer iterations than the current default (WDPasswordIterations).
    ANewHash already replaced it in memory; persist it if you
    load users from a file/database. }
  TWDPasswordUpgradeEvent = procedure(Sender: TObject; const AUserName,
    ANewHash: String) of object;

  TWDUserListAuthenticator = class(TWDCustomAuthenticator)
  private
    FUsers: TWDUserCollection;
    FLock: TRTLCriticalSection;
    FAutoUpgrade: Boolean;
    FOnPasswordUpgrade: TWDPasswordUpgradeEvent;
    procedure SetUsers(AValue: TWDUserCollection);
  protected
    function DoAuthenticate(const AUser, APassword: String;
      var AInfo: TWDAuthInfo): Boolean; override;
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;
    { Use these methods to change the list while the server is active (thread-safe).
      APassword is the STORED value: pass HashPassword(plain). }
    procedure AddUser(const AUserName, APassword: String; AIsAdmin: Boolean = False;
      const AUserId: String = '');
    procedure RemoveUser(const AUserName: String);
    { Slow salted hash (PBKDF2-HMAC-SHA256, ~300 ms). Thread-safe. }
    class function HashPassword(const APassword: String): String;
  published
    property Users: TWDUserCollection read FUsers write SetUsers;
    { On login, replace hashes weaker than WDPasswordIterations with a new one. }
    property AutoUpgradePasswords: Boolean read FAutoUpgrade write FAutoUpgrade default True;
    property OnPasswordUpgrade: TWDPasswordUpgradeEvent read FOnPasswordUpgrade write FOnPasswordUpgrade;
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
  wd_utils, wd_password;

type
  TWDTokenEntry = class
    Info: TWDAuthInfo;
    Expires: QWord; // GetTickCount64
    destructor Destroy; override;
  end;

destructor TWDTokenEntry.Destroy;
begin
  // don't leave a Windows password behind in freed memory
  if Info.SystemPassword <> '' then begin
    UniqueString(Info.SystemPassword);
    FillChar(Info.SystemPassword[1], Length(Info.SystemPassword), 0);
  end;
  inherited Destroy;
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
  FAutoUpgrade := True;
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
begin
  Result := WDHashPassword(APassword);
end;

function TWDUserListAuthenticator.DoAuthenticate(const AUser, APassword: String;
  var AInfo: TWDAuthInfo): Boolean;
var
  U: TWDUserItem;
  Stored, NewHash: String;
  Found, NeedsRehash: Boolean;
begin
  Result := False;
  // copy what we need under the lock; the slow hash runs outside it so
  // concurrent logins don't queue behind each other
  EnterCriticalSection(FLock);
  try
    U := FUsers.Find(AUser);
    Found := (U <> nil) and U.Enabled;
    if Found then Stored := U.Password;
  finally
    LeaveCriticalSection(FLock);
  end;
  if not Found then begin
    WDDummyVerify(APassword); // same timing as a real user: no enumeration
    Exit;
  end;
  if not WDVerifyPassword(APassword, Stored, NeedsRehash) then Exit;

  NewHash := '';
  if NeedsRehash and FAutoUpgrade then
    NewHash := WDHashPassword(APassword);

  EnterCriticalSection(FLock);
  try
    U := FUsers.Find(AUser);
    // removed, disabled or password changed while we were hashing
    if (U = nil) or not U.Enabled or (U.Password <> Stored) then Exit;
    if NewHash <> '' then U.Password := NewHash;
    AInfo.UserId := U.UserId;
    AInfo.IsAdmin := U.IsAdmin;
    AInfo.Width := U.Width;
    AInfo.Height := U.Height;
    AInfo.SessionCommand := U.SessionCommand;
    AInfo.HomeDir := U.HomeDir;
    AInfo.SystemUser := U.SystemUser;
    Result := True;
  finally
    LeaveCriticalSection(FLock);
  end;
  if (NewHash <> '') and Assigned(FOnPasswordUpgrade) then
    FOnPasswordUpgrade(Self, AUser, NewHash);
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
