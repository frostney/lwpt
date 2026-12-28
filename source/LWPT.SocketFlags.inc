{ Keeps one send to a closed peer from raising SIGPIPE: MSG_NOSIGNAL, which
  FPC 3.2.2 does not declare for every target. macOS sets SO_NOSIGPIPE on the
  socket instead. }
  SilentSendFlag = {$IF DEFINED(LINUX)}$4000
    {$ELSEIF DEFINED(FREEBSD)}$20000
    {$ELSEIF DEFINED(OPENBSD) OR DEFINED(NETBSD) OR DEFINED(DRAGONFLY)}$400
    {$ELSE}0{$ENDIF};
