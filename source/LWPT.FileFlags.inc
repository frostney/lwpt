{ Platform file-open flags missing from one or more FPC 3.2.2 targets. }
  {$IFDEF UNIX}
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
  NonBlockingFlag = $00000800;
  {$ELSE}
  {$IFDEF DARWIN}
  NoFollowStatusFlag = $00000020;
  RemoveDirectoryFlag = $00000080;
  DirectoryFlag = $00100000;
  NoFollowFlag = $00000100;
  NonBlockingFlag = $00000004;
  {$ELSE}
  NoFollowStatusFlag = AT_SYMLINK_NOFOLLOW;
  RemoveDirectoryFlag = AT_REMOVEDIR;
  DirectoryFlag = O_DIRECTORY;
  NoFollowFlag = O_NOFOLLOW;
  NonBlockingFlag = O_NONBLOCK;
  {$ENDIF}
  {$ENDIF}
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  BackupSemantics = $02000000;
  OpenReparsePoint = $00200000;
  ReadAttributes = $00000080;
  DeleteAccess = $00010000;
  {$ENDIF}
