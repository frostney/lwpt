{ Use the same clock for a reported interval and its component phases. }
unit LWPT.Timing;

{$I Shared.inc}
{$J-}

interface

const
  {$IFDEF DARWIN}
  TimingClockName = 'CLOCK_MONOTONIC';
  {$ELSE}
  TimingClockName = 'GetTickCount64';
  {$ENDIF}

function TimingMilliseconds: QWord; inline;

implementation

{$IFDEF DARWIN}
const
  DARWIN_CLOCK_MONOTONIC = 6;

function DarwinClockNanoseconds(AClockID: Integer): QWord; cdecl;
  external 'c' name 'clock_gettime_nsec_np';
{$ELSE}
uses
  SysUtils;
{$ENDIF}

function TimingMilliseconds: QWord;
begin
  {$IFDEF DARWIN}
  { FPC 3.2.2 backs GetTickCount64 with wall time on macOS. }
  Result := DarwinClockNanoseconds(DARWIN_CLOCK_MONOTONIC) div 1000000;
  {$ELSE}
  Result := GetTickCount64;
  {$ENDIF}
end;

end.
