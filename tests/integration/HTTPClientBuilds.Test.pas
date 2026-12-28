{ HTTPClientBuilds.Test — the builds of the httpclient package a program can
  choose beyond the default one (#630):

  - HTTPClient.Types alone, for a layer that only describes requests. It
    brings no socket or TLS unit in.
  - HTTPCLIENT_NO_SOCKETS, for a target without sockets. The whole client then
    brings none in either, and every request fails with a reason: that of the
    default build where it needs no lookup to refuse the host. Such a
    target can be neither Unix nor Windows, which a build with UNIX undefined
    stands in for.
  - HTTPCLIENT_UNICODE_STRINGS, for a program whose string type is
    UnicodeString. The test programs in source/ and the HTTP/2 requests pass
    in it; `lwpt test` runs them without it.

  - TRANSPORT_SECURITY_NO_FSTATAT, which opens an identity file as on the BSDs.
    TransportSecurity.Test passes in it.

  A canary compiles the client with neither define, so that the checks for
  absent units cannot pass because the compiler's output changed. }

program HTTPClientBuilds.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  Classes,
  {$IFDEF UNIX}
  DateUtils,
  {$ENDIF}
  SysUtils,

  TestingPascalLibrary,
  Tests.ProcessSupport,
  Tests.Scratch;

const
  HTTPCLIENT_SOURCE = 'packages/httpclient/source';
  TESTING_SOURCE = 'packages/testing/source';
  { How the compiler reports, under -vu, each unit a compilation uses. }
  REGISTERED_UNIT_MARKER = 'Registering new unit ';
  NO_SOCKETS_FLAG = '-dHTTPCLIENT_NO_SOCKETS';
  {$IFDEF UNIX}
  NOT_UNIX_FLAG = '-uUNIX';
  NO_FSTATAT_FLAG = '-dTRANSPORT_SECURITY_NO_FSTATAT';
  {$ENDIF}
  UNICODE_STRINGS_FLAG = '-dHTTPCLIENT_UNICODE_STRINGS';
  HTTP2_REQUESTS_PROGRAM =
    'packages/httpclient/tests/e2e/HTTP2Requests.E2E.Test.pas';
  TESTING_FLAG = '-dHTTPCLIENT_TESTING';
  { A define the package does not know. }
  DEFAULT_FLAG = '-dHTTPCLIENT_DEFAULT_BUILD';

type
  THTTPClientBuilds = class(TTestSuite)
  private
    FScratch: string;
    { Compiles AProgram, a source file, and returns its executable. }
    function Compile(const AName, AProgram: string;
      const AFlags: array of string; out ALog: string): string;
    { The socket, TLS and decoder units that a program with AUnit in its uses
      clause brings in, a space before each. }
    function WatchedUnits(const AName, AUnit, AFlag: string): string;
    { AProgram passes in a build with AFlag. }
    procedure ExpectPass(const AName, AProgram, AFlag: string);
    { A program that uses AUnit links each of AParts, and one that uses
      HTTPClient alone links none. }
    procedure ExpectLinkedOnlyWhenNamed(const AUnit: string;
      const AParts: array of string);
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestClientUsesSockets;
    procedure TestDecodersAreNamed;
    procedure TestSharedConnectionsAreNamed;
    procedure TestTypesUseNoSockets;
    procedure TestClientWithoutSockets;
    {$IFDEF UNIX}
    procedure TestClientOnOtherTargets;
    procedure TestIdentityFilesAsOnBSD;
    {$ENDIF}
    procedure TestProgramsWithUnicodeStrings;
  end;

function WithExecutableExtension(const APath: string): string;
begin
  Result := APath {$IFDEF WINDOWS} + '.exe' {$ENDIF};
end;

procedure THTTPClientBuilds.BeforeAll;
begin
  FScratch := CreateScratchRoot('httpclient-builds');
end;

procedure THTTPClientBuilds.AfterAll;
begin
  RecursiveDelete(FScratch);
end;

function THTTPClientBuilds.Compile(const AName, AProgram: string;
  const AFlags: array of string; out ALog: string): string;
var
  Arguments: array of string;
  Directory: string;
  ExitStatus, I: Integer;
begin
  Directory := FScratch + '/' + AName;
  ForceDirectories(Directory);
  Result := WithExecutableExtension(Directory + '/' +
    ChangeFileExt(ExtractFileName(AProgram), ''));
  Arguments := ['-Fu' + ExpandFileName(HTTPCLIENT_SOURCE),
    '-Fi' + ExpandFileName(HTTPCLIENT_SOURCE),
    '-Fu' + ExpandFileName(TESTING_SOURCE),
    '-Fi' + ExpandFileName(TESTING_SOURCE),
    '-FU' + Directory, '-o' + Result, ExpandFileName(AProgram)];
  for I := 0 to High(AFlags) do
    Insert(AFlags[I], Arguments, 0);
  ExitStatus := RunChildCommand(Directory, TestCompilerExecutable, Arguments,
    ALog);
  if ExitStatus <> 0 then
    Fail(Format('%s did not compile (exit %d):'#10'%s',
      [AProgram, ExitStatus, CapturedOutputTail(ALog)]));
end;

function THTTPClientBuilds.WatchedUnits(const AName, AUnit,
  AFlag: string): string;
const
  WATCHED_UNITS: array[0..13] of string = ('SOCKETS', 'WINSOCK2', 'CNETDB',
    'TRANSPORTSECURITY', 'HTTPCLIENT.CONNECTION',
    'HTTPCLIENT.BROTLIDECODER', 'HTTPCLIENT.INFLATE',
    'HTTPCLIENT.CONTENTCODINGS', 'HTTPCLIENT.COMPRESSEDDATA',
    'HTTPCLIENT.BROTLIDATA', 'HTTPCLIENT.CONNECTIONS',
    'HTTPCLIENT.HTTP2CONNECTION', 'HTTPCLIENT.HTTP2SESSION',
    'HTTPCLIENT.HPACK');
var
  Lines: TStringList;
  Line, Log, WatchedUnit, ProgramFile: string;
begin
  ProgramFile := FScratch + '/' + AName + '.pas';
  WriteTextFile(ProgramFile,
      'program ' + AName + ';'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses ' + AUnit + ';'#10
    + 'begin'#10
    + 'end.'#10);
  Compile(AName, ProgramFile, ['-B', '-Cn', '-vu', AFlag], Log);
  Result := '';
  Lines := TStringList.Create;
  try
    Lines.Text := UpperCase(Log);
    for Line in Lines do
      for WatchedUnit in WATCHED_UNITS do
        if Copy(Line, Pos(UpperCase(REGISTERED_UNIT_MARKER), Line),
           MaxInt).TrimRight = UpperCase(REGISTERED_UNIT_MARKER) +
           WatchedUnit then
          Result := Result + ' ' + WatchedUnit;
  finally
    Lines.Free;
  end;
end;

procedure THTTPClientBuilds.ExpectPass(const AName, AProgram,
  AFlag: string);
var
  ExitStatus: Integer;
  Log: string;
begin
  ExitStatus := RunChildCommand('', Compile(AName, AProgram,
    [AFlag, TESTING_FLAG], Log), [], Log);
  if ExitStatus <> 0 then
    Fail(Format('%s failed (exit %d):'#10'%s',
      [AProgram, ExitStatus, CapturedOutputTail(Log)]));
  Expect<Integer>(ExitStatus).ToBe(0);
end;

procedure THTTPClientBuilds.TestClientUsesSockets;
var
  Units: string;
begin
  Units := WatchedUnits('canary', 'HTTPClient', DEFAULT_FLAG);
  Expect<Boolean>(Pos({$IFDEF WINDOWS}' WINSOCK2'{$ELSE}' SOCKETS'{$ENDIF},
    Units) > 0).ToBe(True);
  Expect<Boolean>(Pos(' TRANSPORTSECURITY', Units) > 0).ToBe(True);
end;

procedure THTTPClientBuilds.ExpectLinkedOnlyWhenNamed(const AUnit: string;
  const AParts: array of string);
var
  Named, Part, Plain: string;
begin
  Plain := WatchedUnits('plain', 'HTTPClient', DEFAULT_FLAG);
  Named := WatchedUnits('named', AUnit, DEFAULT_FLAG);
  for Part in AParts do
  begin
    Expect<Boolean>(Pos(' ' + Part + ' ', Plain + ' ') > 0).ToBe(False);
    Expect<Boolean>(Pos(' ' + Part + ' ', Named + ' ') > 0).ToBe(True);
  end;
end;

procedure THTTPClientBuilds.TestDecodersAreNamed;
begin
  ExpectLinkedOnlyWhenNamed('HTTPClient.ContentCodings',
    ['HTTPCLIENT.CONTENTCODINGS', 'HTTPCLIENT.COMPRESSEDDATA',
     'HTTPCLIENT.INFLATE', 'HTTPCLIENT.BROTLIDECODER',
     'HTTPCLIENT.BROTLIDATA']);
end;

procedure THTTPClientBuilds.TestSharedConnectionsAreNamed;
begin
  ExpectLinkedOnlyWhenNamed('HTTPClient.Connections',
    ['HTTPCLIENT.CONNECTIONS', 'HTTPCLIENT.HTTP2CONNECTION',
     'HTTPCLIENT.HTTP2SESSION', 'HTTPCLIENT.HPACK']);
end;

procedure THTTPClientBuilds.TestTypesUseNoSockets;
begin
  Expect<string>(WatchedUnits('types', 'HTTPClient.Types', DEFAULT_FLAG))
    .ToBe('');
end;

procedure THTTPClientBuilds.TestClientWithoutSockets;
var
  Log, Output, ProgramFile, Refused: string;
begin
  Expect<string>(WatchedUnits('nosockets', 'HTTPClient', NO_SOCKETS_FLAG))
    .ToBe('');
  Expect<string>(WatchedUnits('nopool', 'HTTPClient.Connections',
    NO_SOCKETS_FLAG)).ToBe(' HTTPCLIENT.CONNECTIONS');
  { In a directory of its own, as othertarget below. }
  ProgramFile := FScratch + '/refusals/refusals.pas';
  WriteTextFile(ProgramFile,
      'program Refusals;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses {$IFDEF UNIX}cthreads,{$ENDIF} HTTPClient, '
    + 'HTTPClient.Connections;'#10
    + 'var Options: THTTPRequestOptions;'#10
    + 'procedure Request(const AURL: string);'#10
    + 'begin'#10
    + '  try'#10
    + '    HTTPGet(AURL, nil, Options);'#10
    + '  except'#10
    + '    on E: EHTTPError do WriteLn(E.Message);'#10
    + '  end;'#10
    + 'end;'#10
    + 'begin'#10
    + '  Options := DefaultHTTPRequestOptions;'#10
    + '  Request(''http://a.invalid/'');'#10
    + '  Options.Destination.PrivateAddressPolicy := papDeny;'#10
    + '  Request(''http://localhost/'');'#10
    + '  Request(''http://[::1]/'');'#10
    + '  Options.ConnectAddress := ''127.0.0.1'';'#10
    + '  Request(''http://example.test/'');'#10
    + '  Options.ConnectAddress := ''a.invalid'';'#10
    + '  Request(''http://example.test/'');'#10
    + '  Options.ConnectAddress := '''';'#10
    + '  {$IFDEF HTTPCLIENT_NO_SOCKETS}'#10
    + '  Options.Connections := THTTPConnectionPool.Create;'#10
    + '  Request(''http://example.test/'');'#10
    + '  Options.Destination.PrivateAddressPolicy := papAllow;'#10
    + '  Request(''http://127.0.0.1/'');'#10
    + '  Options.Connections.Free;'#10
    + '  {$ENDIF}'#10
    + 'end.'#10);
  Expect<Integer>(RunChildCommand('', Compile('online', ProgramFile,
    [DEFAULT_FLAG], Log), [], Refused)).ToBe(0);
  Expect<Boolean>(Pos('a.invalid (an .invalid name never resolves)',
    Refused) > 0).ToBe(True);
  Expect<Integer>(RunChildCommand('', Compile('offline', ProgramFile,
    [NO_SOCKETS_FLAG], Log), [], Output)).ToBe(0);
  { What needs no lookup is refused as in the build above. }
  Expect<string>(Trim(Output)).ToBe(Refused +
    'Failed to connect to host: example.test (this build has no network ' +
    'sockets)' + LineEnding +
    'Failed to connect to host: 127.0.0.1 (this build has no network ' +
    'sockets)');
end;

{$IFDEF UNIX}
procedure THTTPClientBuilds.TestClientOnOtherTargets;
var
  After, Before, Started: Int64;
  Client, Log, Output, ProgramFile: string;
begin
  { In a directory of its own: DateUtils uses the run-time library's Types,
    which another test's types.pas beside it would hide. }
  ProgramFile := FScratch + '/othertarget/othertarget.pas';
  WriteTextFile(ProgramFile,
      'program OtherTarget;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses HTTPClient;'#10
    + 'type'#10
    + '  TObserver = class'#10
    + '    procedure Print(const AExchange: THTTPExchange);'#10
    + '  end;'#10
    + 'procedure TObserver.Print(const AExchange: THTTPExchange);'#10
    + 'begin'#10
    + '  if AExchange.FinishedNanoseconds >= AExchange.StartedNanoseconds'#10
    + '  then Write(AExchange.StartedEpochNanoseconds div 1000000000);'#10
    + 'end;'#10
    + 'var Options: THTTPRequestOptions;'#10
    + 'begin'#10
    + '  Options := DefaultHTTPRequestOptions;'#10
    + '  Options.OnExchange := TObserver.Create.Print;'#10
    + '  try'#10
    + '    HTTPGet(''http://example.test/'', nil, Options);'#10
    + '  except'#10
    + '    on E: EHTTPError do;'#10
    + '  end;'#10
    + 'end.'#10);
  Client := Compile('othertarget', ProgramFile,
    [NO_SOCKETS_FLAG, NOT_UNIX_FLAG], Log);
  Before := DateTimeToUnix(Now, False);
  Expect<Integer>(RunChildCommand('', Client, [], Output)).ToBe(0);
  After := DateTimeToUnix(Now, False);
  Started := StrToInt64Def(Trim(Output), 0);
  Expect<Boolean>((Started >= Before) and (Started <= After)).ToBe(True);
end;

procedure THTTPClientBuilds.TestIdentityFilesAsOnBSD;
begin
  ExpectPass('nofstatat', HTTPCLIENT_SOURCE + '/TransportSecurity.Test.pas',
    NO_FSTATAT_FLAG);
end;
{$ENDIF}

procedure THTTPClientBuilds.TestProgramsWithUnicodeStrings;
var
  Count: Integer;
  Search: TSearchRec;
begin
  Count := 0;
  if FindFirst(HTTPCLIENT_SOURCE + '/*.Test.pas', faAnyFile, Search) = 0 then
  try
    repeat
      Inc(Count);
      ExpectPass('unicode', HTTPCLIENT_SOURCE + '/' + Search.Name,
        UNICODE_STRINGS_FLAG);
    until FindNext(Search) <> 0;
  finally
    FindClose(Search);
  end;
  Expect<Boolean>(Count > 0).ToBe(True);
  { An end-to-end test, so not in source/ with the others. }
  ExpectPass('unicode', HTTP2_REQUESTS_PROGRAM, UNICODE_STRINGS_FLAG);
end;

procedure THTTPClientBuilds.SetupTests;
begin
  Test('a program that uses the client registers its socket units',
    TestClientUsesSockets);
  Test('only a program that names the content codings gets their decoders',
    TestDecodersAreNamed);
  Test('only a program that names the connections gets HTTP/2',
    TestSharedConnectionsAreNamed);
  Test('a program that uses only the types registers none',
    TestTypesUseNoSockets);
  Test('a client without sockets registers none and refuses every request',
    TestClientWithoutSockets);
  {$IFDEF UNIX}
  Test('a client without sockets compiles for a target that is neither Unix '
    + 'nor Windows, and its clock tells the time', TestClientOnOtherTargets);
  Test('identity files open safely without fstatat, as on the BSDs',
    TestIdentityFilesAsOnBSD);
  {$ENDIF}
  Test('the httpclient source tests and the HTTP/2 requests pass with '
    + 'UnicodeString as the string type', TestProgramsWithUnicodeStrings);
end;

begin
  TestRunnerProgram.AddSuite(THTTPClientBuilds.Create(
    'HTTPClientBuilds: what a program with the httpclient package links'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.
