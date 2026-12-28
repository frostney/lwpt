{ Platform file-open flags missing from one or more FPC 3.2.2 targets. }
  {$IFDEF UNIX}
  NonBlockingFlag = O_NONBLOCK;
  {$IFDEF LINUX}
  NoFollowStatusFlag = $00000100;
  RemoveDirectoryFlag = $00000200;
  { Linux gives these processors its own directory and no-follow bits. FPC
    3.2.2 declares the generic values for AArch64, so the values here follow
    the kernel's headers and not the run-time library. }
  {$IF DEFINED(CPUAARCH64) OR DEFINED(CPUARM) OR DEFINED(CPUPOWERPC) OR
    DEFINED(CPUM68K)}
  DirectoryFlag = $00004000;
  NoFollowFlag = $00008000;
  {$ELSE}
  DirectoryFlag = $00010000;
  NoFollowFlag = $00020000;
  {$ENDIF}
  {$ELSE}
  {$IFDEF DARWIN}
  NoFollowStatusFlag = $00000020;
  RemoveDirectoryFlag = $00000080;
  DirectoryFlag = $00100000;
  NoFollowFlag = $00000100;
  {$ELSE}
  { FPC's units do not declare all of these for the BSDs. }
  {$IF DEFINED(FREEBSD) OR DEFINED(NETBSD)}
  NoFollowStatusFlag = $00000200;
  RemoveDirectoryFlag = $00000800;
  {$ENDIF}
  {$IFDEF OPENBSD}
  NoFollowStatusFlag = $00000002;
  RemoveDirectoryFlag = $00000008;
  {$ENDIF}
  {$IFDEF DRAGONFLY}
  NoFollowStatusFlag = $00000001;
  RemoveDirectoryFlag = $00000002;
  DirectoryFlag = $08000000;
  {$ENDIF}
  {$IF DEFINED(FREEBSD) OR DEFINED(OPENBSD)}
  DirectoryFlag = $00020000;
  {$ENDIF}
  {$IFDEF NETBSD}
  DirectoryFlag = $00200000;
  {$ENDIF}
  NoFollowFlag = $00000100;
  {$ENDIF}
  {$ENDIF}
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  BackupSemantics = $02000000;
  OpenReparsePoint = $00200000;
  ReadAttributes = $00000080;
  DeleteAccess = $00010000;
  {$ENDIF}
