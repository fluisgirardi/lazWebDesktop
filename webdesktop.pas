{ This file was automatically created by Lazarus. Do not edit!
  This source is only used to compile and install the package.
 }

unit webdesktop;

{$warn 5023 off : no warning about unused units}
interface

uses
  WebDesktopServer, wd_register, wd_auth, wd_session, wd_capture, wd_xdisplay, 
  wd_protocol, wd_simd, wd_zstd, wd_xtest, wd_utils, wd_xrandr, wd_password, 
  LazarusPackageIntf;

implementation

procedure Register;
begin
  RegisterUnit('wd_register', @wd_register.Register);
end;

initialization
  RegisterPackage('webdesktop', @Register);
end.
