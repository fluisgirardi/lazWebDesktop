unit wd_xtest;

{ Bindings for the XTEST extension (libXtst), used to inject keyboard/mouse
  into the virtual X server. FPC does not ship this unit. }

{$mode objfpc}{$H+}

interface

uses
  ctypes, x, xlib;

const
  LIBXTST = 'Xtst';

function XTestQueryExtension(dpy: PDisplay; event_base, error_base,
  major_version, minor_version: Pcint): TBool; cdecl; external LIBXTST;
function XTestFakeKeyEvent(dpy: PDisplay; keycode: cuint; is_press: TBool;
  delay: culong): cint; cdecl; external LIBXTST;
function XTestFakeButtonEvent(dpy: PDisplay; button: cuint; is_press: TBool;
  delay: culong): cint; cdecl; external LIBXTST;
function XTestFakeMotionEvent(dpy: PDisplay; screen: cint; x, y: cint;
  delay: culong): cint; cdecl; external LIBXTST;

implementation

end.
