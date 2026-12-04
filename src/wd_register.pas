unit wd_register;

{$mode objfpc}{$H+}

interface

uses
  Classes, WebDesktopServer, wd_auth, wd_winauth;

procedure Register;

implementation

procedure Register;
begin
  RegisterComponents('WebDesktop', [TWebDesktopServer, TWDUserListAuthenticator,
    TWDWindowsAuthenticator]);
end;

end.
