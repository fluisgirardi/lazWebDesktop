{ This file was automatically created by Lazarus. Do not edit!
  This source is only used to compile and install the package.
 }

unit webdesktop;

{$warn 5023 off : no warning about unused units}
interface

uses
  WebDesktopServer, wd_register, wd_auth, wd_session, wd_ipc, wd_sessionapp, 
  wd_capture, wd_protocol, wd_simd, wd_zstd, wd_utils, wd_password, 
  wd_backend, wd_winauth, LazarusPackageIntf;

implementation

procedure Register;
begin
  RegisterUnit('wd_register', @wd_register.Register);
end;

initialization
  RegisterPackage('webdesktop', @Register);
end.
