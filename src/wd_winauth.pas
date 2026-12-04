unit wd_winauth;

{ TWDWindowsAuthenticator - web login with a Windows account (local or
  domain), checked by Windows itself (LogonUserW, network logon: no profile
  is loaded). Nothing is stored: the password lives only in the login
  token's TWDAuthInfo (SystemPassword), which the Terminal Services backend
  (bkWinTerminalServices) needs to log the RDP session on.

  User names accepted: "user", "DOMAIN\user", "user@domain" (UPN). The web
  user name becomes the account's canonical name ("user" for local
  accounts, "DOMAIN\user" otherwise), so "ANA" and "ana" share a session.
  UserId = the account's SID.

  AllowedGroup: if set, only members of that group may log in (e.g.
  "Remote Desktop Users"). AdminGroup (default "Administrators"): members
  are WebDesktop admins (/api/sessions). Membership is read from the
  logon token's groups, including deny-only ones (UAC filtered tokens of
  administrators).

  On other platforms the component exists (forms load) but rejects every
  login. }

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, wd_auth;

type

  { TWDWindowsAuthenticator }

  TWDWindowsAuthenticator = class(TWDCustomAuthenticator)
  private
    FDefaultDomain: String;
    FAllowedGroup: String;
    FAdminGroup: String;
  protected
    function DoAuthenticate(const AUser, APassword: String;
      var AInfo: TWDAuthInfo): Boolean; override;
  public
    constructor Create(AOwner: TComponent); override;
  published
    { Domain for names typed without one. '' = this computer (local accounts). }
    property DefaultDomain: String read FDefaultDomain write FDefaultDomain;
    { Only members of this group may log in ('' = any account Windows accepts). }
    property AllowedGroup: String read FAllowedGroup write FAllowedGroup;
    { Members of this group are WebDesktop admins ('' = nobody). }
    property AdminGroup: String read FAdminGroup write FAdminGroup;
  end;

implementation

{$IFDEF WINDOWS}

uses
  Windows;

{$PACKRECORDS C}

const
  LOGON32_LOGON_NETWORK = 3;
  LOGON32_PROVIDER_DEFAULT = 0;
  TokenUserClass = 1;
  TokenGroupsClass = 2;

type
  TWDSidAndAttributes = record
    Sid: PSID;
    Attributes: DWORD;
  end;
  TWDTokenGroups = record
    GroupCount: DWORD;
    Groups: array[0..0] of TWDSidAndAttributes;
  end;
  PWDTokenGroups = ^TWDTokenGroups;

function WD_LogonUserW(lpszUsername, lpszDomain, lpszPassword: PWideChar;
  dwLogonType, dwLogonProvider: DWORD; var phToken: THandle): BOOL; stdcall;
  external 'advapi32.dll' name 'LogonUserW';
function WD_GetTokenInformation(TokenHandle: THandle; TokenInformationClass: Integer;
  TokenInformation: Pointer; TokenInformationLength: DWORD;
  var ReturnLength: DWORD): BOOL; stdcall;
  external 'advapi32.dll' name 'GetTokenInformation';
function WD_LookupAccountSidW(lpSystemName: PWideChar; Sid: PSID; Name: PWideChar;
  var cchName: DWORD; ReferencedDomainName: PWideChar; var cchReferencedDomainName: DWORD;
  var peUse: DWORD): BOOL; stdcall; external 'advapi32.dll' name 'LookupAccountSidW';
function WD_LookupAccountNameW(lpSystemName, lpAccountName: PWideChar; Sid: PSID;
  var cbSid: DWORD; ReferencedDomainName: PWideChar; var cchReferencedDomainName: DWORD;
  var peUse: DWORD): BOOL; stdcall; external 'advapi32.dll' name 'LookupAccountNameW';
function WD_ConvertSidToStringSidW(Sid: PSID; var StringSid: PWideChar): BOOL; stdcall;
  external 'advapi32.dll' name 'ConvertSidToStringSidW';
function WD_EqualSid(pSid1, pSid2: PSID): BOOL; stdcall;
  external 'advapi32.dll' name 'EqualSid';

function TokenInfo(AToken: THandle; AClass: Integer): TBytes;
var
  N: DWORD;
begin
  Result := nil;
  N := 0;
  WD_GetTokenInformation(AToken, AClass, nil, 0, N);
  if N = 0 then Exit;
  SetLength(Result, N);
  if not WD_GetTokenInformation(AToken, AClass, @Result[0], N, N) then Result := nil;
end;

function GroupSid(const AName: String): TBytes;
var
  N, DN, Use: DWORD;
  Dom: array[0..255] of WideChar;
begin
  Result := nil;
  N := 0;
  DN := Length(Dom);
  WD_LookupAccountNameW(nil, PWideChar(UnicodeString(AName)), nil, N, @Dom[0], DN, Use);
  if N = 0 then Exit;
  SetLength(Result, N);
  DN := Length(Dom);
  if not WD_LookupAccountNameW(nil, PWideChar(UnicodeString(AName)), @Result[0], N,
    @Dom[0], DN, Use) then Result := nil;
end;

{ Group membership from the token's group list (deny-only groups count). }
function InGroup(const AGroups: TBytes; const AGroup: String): Boolean;
var
  G: PWDTokenGroups;
  Sid: TBytes;
  i: Integer;
  P: ^TWDSidAndAttributes;
begin
  Result := False;
  if (AGroup = '') or (Length(AGroups) = 0) then Exit;
  Sid := GroupSid(AGroup);
  if Sid = nil then Exit;
  G := PWDTokenGroups(@AGroups[0]);
  P := @G^.Groups[0];
  for i := 0 to Integer(G^.GroupCount) - 1 do begin
    if WD_EqualSid(P^.Sid, @Sid[0]) then Exit(True);
    Inc(P);
  end;
end;

{$ENDIF}

{ TWDWindowsAuthenticator }

constructor TWDWindowsAuthenticator.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  FAdminGroup := 'Administrators';
end;

function TWDWindowsAuthenticator.DoAuthenticate(const AUser, APassword: String;
  var AInfo: TWDAuthInfo): Boolean;
{$IFDEF WINDOWS}
var
  User, Dom: String;
  PDom: PWideChar;
  WUser, WDom, WPass: UnicodeString;
  Tok: THandle;
  UInfo, Groups: TBytes;
  AccName, RefDom: array[0..255] of WideChar;
  NN, DN, Use: DWORD;
  SidStr: PWideChar;
  i: Integer;
begin
  Result := False;
  if (AUser = '') or (APassword = '') then Exit;
  i := Pos('\', AUser);
  if i > 0 then begin
    Dom := Copy(AUser, 1, i - 1);
    User := Copy(AUser, i + 1, MaxInt);
  end else if Pos('@', AUser) > 0 then begin
    User := AUser;   // UPN: no domain
    Dom := '';
  end else begin
    User := AUser;
    Dom := FDefaultDomain;
    if Dom = '' then Dom := '.';
  end;
  if User = '' then Exit;

  WUser := UnicodeString(User);
  WDom := UnicodeString(Dom);
  WPass := UnicodeString(APassword);
  if Dom = '' then PDom := nil else PDom := PWideChar(WDom);
  Tok := 0;
  try
    if not WD_LogonUserW(PWideChar(WUser), PDom, PWideChar(WPass),
      LOGON32_LOGON_NETWORK, LOGON32_PROVIDER_DEFAULT, Tok) then Exit;
  finally
    if WPass <> '' then begin
      UniqueString(WPass);
      FillChar(WPass[1], Length(WPass) * SizeOf(WideChar), 0);
    end;
  end;
  try
    // canonical account name and SID
    UInfo := TokenInfo(Tok, TokenUserClass);
    if Length(UInfo) = 0 then Exit;
    NN := Length(AccName);
    DN := Length(RefDom);
    if not WD_LookupAccountSidW(nil, PSID(PPointer(@UInfo[0])^), @AccName[0], NN,
      @RefDom[0], DN, Use) then Exit;
    AInfo.SystemUser := String(UnicodeString(PWideChar(@AccName[0])));
    AInfo.SystemDomain := String(UnicodeString(PWideChar(@RefDom[0])));
    if SameText(AInfo.SystemDomain, SysUtils.GetEnvironmentVariable('COMPUTERNAME')) then
      AInfo.UserName := AInfo.SystemUser
    else
      AInfo.UserName := AInfo.SystemDomain + '\' + AInfo.SystemUser;
    SidStr := nil;
    if WD_ConvertSidToStringSidW(PSID(PPointer(@UInfo[0])^), SidStr) then begin
      AInfo.UserId := String(UnicodeString(SidStr));
      LocalFree(HLOCAL(SidStr));
    end;

    Groups := TokenInfo(Tok, TokenGroupsClass);
    if (FAllowedGroup <> '') and not InGroup(Groups, FAllowedGroup) then Exit;
    AInfo.IsAdmin := InGroup(Groups, FAdminGroup);
    AInfo.SystemPassword := APassword;
    Result := True;
  finally
    CloseHandle(Tok);
  end;
end;
{$ELSE}
begin
  Result := False;
end;
{$ENDIF}

end.
