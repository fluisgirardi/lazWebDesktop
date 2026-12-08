{ This file was automatically created by Lazarus. Do not edit!
  This source is only used to compile and install the package.
 }

unit webdesktop_lcl;

{$warn 5023 off : no warning about unused units}
interface

uses
  wd_lclsession, LazarusPackageIntf;

implementation

procedure Register;
begin
end;

initialization
  RegisterPackage('webdesktop_lcl', @Register);
end.
