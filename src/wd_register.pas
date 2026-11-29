unit wd_register;

{$mode objfpc}{$H+}

interface

uses
  Classes, WebDesktopServer, wd_auth;

procedure Register;

implementation

procedure Register;
begin
  RegisterComponents('WebDesktop', [TWebDesktopServer, TWDUserListAuthenticator]);
end;

end.
