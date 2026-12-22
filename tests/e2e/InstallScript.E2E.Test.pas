{ InstallScript.E2E.Test — exercise scripts/install.sh end-to-end
  against the current published GitHub release.

  This is the test that would have caught the macOS .zip regression:
  release.yml shipped macOS archives as .zip while install.sh downloads
  .tar.gz (the `*win*` substring matched `darwin`). PR #8 fixed it, but
  nothing caught it first. This test runs the real install script
  against a real release — the script constructs the asset URL, curls
  it from GitHub Releases, verifies the checksum, extracts the archive,
  and installs the binary — then asserts the installed binary reports
  the resolved tag. An asset-name mismatch (the .zip bug class) surfaces
  as a 404 against a release we know exists, which fails hard here.

  No pinned version constant. The test resolves "latest" the same way
  install.sh does — GET /releases/latest, which returns the newest
  release NOT flagged `prerelease: true` (see CONTEXT.md "Prerelease":
  the GitHub flag is orthogonal to pre-1.0; `0.1.0` published without a
  hyphen IS a normal release and IS returned). The resolved tag is the
  single source of truth: it is passed to install.sh AND the expected
  `lwpt --version` is derived from it (binary == tag). Because release
  binaries stamp the version from the git tag (ADR-0026), that equality
  holds for every stamp-from-tag release; the assertion is *relative*
  (the install path works and the binary self-reports its tag), so it
  never breaks on version drift — only on a genuine install.sh defect.

  Until the first normal (non-prerelease-flagged) release exists, an
  explicit 404 from /releases/latest skips the live smoke; the
  per-release install check in release.yml covers prerelease-flagged
  rc.x meanwhile. Connectivity failures matching the narrow transient
  matcher also skip. GitHub API 403/429 responses skip only when their
  diagnostic identifies a rate limit. Other curl failures, HTTP errors,
  and malformed successful responses fail.

  Unix-only: install.sh is /bin/sh. The Windows install.ps1 smoke test
  is a separate future addition.

  Skip semantics (each logs a "[skip]" line and passes):
    - non-Unix host                  → skip (install.sh is sh)
    - LWPT_ENABLE_NETWORK unset or not 1 → skip
    - curl unavailable               → skip (environment, not a defect)
    - no normal release published    → skip (nothing to smoke yet)
    - GitHub API rate limit          → skip (distinct from connectivity)
    - clean connect/DNS failure to
      github.com (transient downtime) → skip
    - root user                      → skip the three cases that need a
      folder the user cannot write to (root can write anywhere)
  Resolve-time HTTP/API errors, unclassified curl failures, and empty
  or malformed successful responses fail hard.
  A 404 / checksum mismatch / missing binary AFTER a tag resolved is NOT
  a network outage and fails hard — that's the regression class this
  guards. }

program InstallScript.E2E.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  fpjson,
  jsonparser,
  Process,
  SysUtils,

  LWPT.Timing,
  TestingPascalLibrary,
  Tests.Scratch,
  Tests.LwptSubprocess,
  Tests.ProcessSupport;

type
  TLatestTagOutcome = (
    ltoResolved,
    ltoNoRelease,
    ltoTransientFailure,
    ltoRateLimited,
    ltoFailure
  );

  TLatestTagResolution = record
    CurlExitCode: Integer;
    HTTPStatus: string;
    ResponseBody: string;
    Tag: string;
    Stderr: string;
  end;

  TLatestTagResolutionTests = class(TTestSuite)
  private
    FBinDir, FCurlPath, FScratch: string;
    FSkipped: Boolean;
    function ResolveMode(const AMode: string): TLatestTagResolution;
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestSuccessfulResponseResolves;
    procedure TestExplicitNotFoundSkips;
    procedure TestConnectivityFailureSkips;
    procedure TestRateLimitFailuresSkipDistinctly;
    procedure TestHTTPFailuresFail;
    procedure TestUnclassifiedCurlFailureFails;
    procedure TestInvalidSuccessfulResponseFails;
  end;

  TInstallScriptVerificationTests = class(TTestSuite)
  private
    FBinDir, FInstallPath, FNoSudoBinDir, FScratch, FSudoCalls: string;
    FSkipped: Boolean;
    function RunInstall(const AMode, AInstallDir, ASearchPath: string;
      out AStderr: string;
      const ATimeoutMilliseconds: QWord): Integer;
    function RunMode(const AMode: string; out AStderr: string): Integer;
    function SearchPathWithSudo: string;
    function RunIntoLockedFolder(const ASearchPath: string;
      const AInstallDirExists: Boolean; out AInstallDir, AStderr: string;
      out AExitCode: Integer): Boolean;
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestMissingChecksumsFileFails;
    procedure TestMissingChecksumEntryFails;
    procedure TestMissingInstallDirIsMadeWithoutSudo;
    procedure TestInstallDirThisUserCannotMakeAsksSudo;
    procedure TestUnwritableInstallDirAsksSudo;
    procedure TestRelativeInstallDirIsUnderTheStartingFolder;
    procedure TestInstallDirThisUserCannotMakeStopsWithoutSudo;
    procedure ExpectStalledDownloadTerminated;
    procedure TestStalledDownloadIsTerminatedWithItsDescendants;
    procedure TestStalledDownloadUnderASubreaper;
    procedure TestZombieOnlyGroupIsFinished;
  end;

  TInstallScriptE2E = class(TTestSuite)
  private
    FOrigDir, FScratch, FBinDir, FRepoRoot, FResolvedTag: string;
    FSkipped: Boolean;
    FInstallExitCode: Integer;
    FInstallStderr, FResolveFailure: string;
  protected
    procedure BeforeAll; override;
    procedure AfterAll;  override;
  public
    procedure SetupTests; override;
    procedure TestLatestReleaseResolved;
    procedure TestInstallScriptExitsZero;
    procedure TestBinaryInstalledAndExecutable;
    procedure TestInstalledBinaryReportsVersion;
  end;

{ Executable-bit check. Unix uses access(2) X_OK; the test self-skips
  on non-Unix so the fallback is only there to compile. }
function FileIsExecutable(const APath: string): Boolean;
begin
  {$IFDEF UNIX}
  Result := fpAccess(APath, X_OK) = 0;
  {$ELSE}
  Result := FileExists(APath);
  {$ENDIF}
end;

{ The GitHub repo install.sh + this test resolve releases from. Honors
  LWPT_REPO for symmetry with install.sh (default frostney/lwpt). }
function ReleasesRepo: string;
begin
  Result := GetEnvironmentVariable('LWPT_REPO');
  if Result = '' then Result := 'frostney/lwpt';
end;

{ SemVer 2.0.0 has no leading `v`; release tags may carry one for git
  convention (ADR-0009). Strip it so the derived expected matches what
  the stamped binary prints. }
function StripLeadingV(const ATag: string): string;
begin
  Result := ATag;
  if (Length(Result) > 1) and (Result[1] = 'v')
     and (Result[2] >= '0') and (Result[2] <= '9') then
    Result := Copy(Result, 2, Length(Result));
end;

const
  { install.sh downloads a release archive; this leaves room for a slow
    network while keeping a hung curl from outliving the test. }
  SH_RUN_TIMEOUT_MILLISECONDS = 300000;

{$IFDEF UNIX}
function SetProcessGroup(APid, AGroup: TPid): LongInt; cdecl;
  external 'c' name 'setpgid';

{$IFDEF LINUX}
const
  PR_SET_CHILD_SUBREAPER = 36;

function prctl(AOption: LongInt; AArgument: PtrUInt): LongInt; cdecl;
  external 'c' name 'prctl';
{$ENDIF}
{$ENDIF}

{ Run a /bin/sh program (script file or `-c` command), capturing exit
  code + stderr + stdout. Self-contained (does not go through RunLwpt,
  which targets the lwpt binary). AArgs are the args after /bin/sh. The
  run is bounded: output is drained in available-byte snapshots, so a
  stalled writer never blocks the deadline check, and past
  ATimeoutMilliseconds the shell and its descendants are ended and the
  run raises with its output. The shell is started through
  ExecuteOwnedChild with a process group of its own, because it forwards no
  signal to its curl: termination signals the whole group and waits until
  no member runs. That group is outside the test runner's own; on Linux the
  shell itself still dies with this program. }
function RunSh(const AArgs: array of string; const AInDir: string;
  const AExtraEnv: array of string; out AStdout, AStderr: string;
  const ATimeoutMilliseconds: QWord = SH_RUN_TIMEOUT_MILLISECONDS): Integer;
var
  P: TProcess;
  i: Integer;
  Outp, Errp: string;
  StartedAt: QWord;
  TimedOut, Terminated: Boolean;
begin
  Result := -1;
  Outp := '';
  Errp := '';
  TimedOut := False;
  Terminated := True;
  P := TProcess.Create(nil);
  try
    P.Executable := '/bin/sh';
    for i := Low(AArgs) to High(AArgs) do P.Parameters.Add(AArgs[i]);
    P.Options := [poUsePipes];
    if AInDir <> '' then P.CurrentDirectory := AInDir;

    ConfigureProcessEnvironment(P, AExtraEnv);

    ExecuteOwnedChild(P, True);
    StartedAt := GetTickCount64;
    while P.Running
      and (GetTickCount64 - StartedAt < ATimeoutMilliseconds) do
    begin
      Outp := Outp + DrainAvailableStream(P.Output);
      Errp := Errp + DrainAvailableStream(P.Stderr);
      Sleep(10);
    end;
    TimedOut := P.Running;
    if TimedOut then
      Terminated := TerminateChildProcess(P, Outp, Errp)
    else
    begin
      Outp := Outp + DrainAvailableStream(P.Output);
      Errp := Errp + DrainAvailableStream(P.Stderr);
      Result := P.ExitCode;
    end;
  finally
    P.Free;
  end;
  AStdout := Outp;
  AStderr := Errp;
  if TimedOut then
    raise Exception.Create('/bin/sh ' + AArgs[0] + ' exceeded its '
      + IntToStr(ATimeoutMilliseconds) + ' ms deadline and was '
      + BoolToStr(Terminated, 'terminated with its process group',
        'NOT terminated') + '; stdout: ' + Outp + '; stderr: ' + Errp);
end;

{ Extract tag_name only from a complete JSON object. Parsing the whole
  response prevents a valid-looking property in a truncated document from
  turning a malformed HTTP 200 into a resolved release. }
function ExtractLatestTag(const AResponse: string): string;
var
  JSONData, TagData: TJSONData;
begin
  Result := '';
  JSONData := nil;
  try
    try
      JSONData := GetJSON(AResponse);
    except
      Exit;
    end;
    if JSONData = nil then Exit;
    if JSONData.JSONType <> jtObject then Exit;
    TagData := TJSONObject(JSONData).Find('tag_name');
    if (TagData = nil) or (TagData.JSONType <> jtString) then Exit;
    Result := TagData.AsString;
  finally
    JSONData.Free;
  end;
end;

{ Did the install fail because the host was unreachable / curl missing,
  as opposed to a real install.sh defect (404 asset mismatch, checksum
  mismatch, missing binary)? Narrow on transient/environment signals
  only — a 404 ("returned error: 404") is deliberately NOT matched so
  the asset-naming regression class fails hard. }
function InstallFailureIsSkippable(const AStderr: string): Boolean;
var E: string;
begin
  E := LowerCase(AStderr);
  Result := (Pos('could not resolve host', E) > 0)
         or (Pos('could not resolve', E) > 0)
         or (Pos('failed to connect', E) > 0)
         or (Pos('connection refused', E) > 0)
         or (Pos('connection timed out', E) > 0)
         or (Pos('could not connect', E) > 0)
         or (Pos('curl is required', E) > 0)
         or (Pos('resolving timed out', E) > 0);
end;

{ GitHub documents rate-limit failures as 403 or 429 plus a primary or
  secondary rate-limit diagnostic. Keep this separate from the general
  transient matcher so an unrelated permission failure still fails. }
function ResolutionIsRateLimited(
  const AResolution: TLatestTagResolution): Boolean;
var E: string;
begin
  if (AResolution.HTTPStatus <> '403')
    and (AResolution.HTTPStatus <> '429') then Exit(False);
  E := LowerCase(AResolution.ResponseBody);
  Result := (Pos('api rate limit exceeded', E) > 0)
         or (Pos('secondary rate limit', E) > 0);
end;

{ Resolve the newest non-prerelease-flagged release tag while keeping
  curl's transport exit, HTTP status, response body, and stderr distinct.
  Positional shell parameters keep the scratch path and repository URL
  out of shell syntax. }
function ResolveLatestTag(const AResponsePath: string;
  const AExtraEnv: array of string): TLatestTagResolution;
var
  Cmd, HTTPOutput: string;
begin
  Result.CurlExitCode := -1;
  Result.HTTPStatus := '';
  Result.ResponseBody := '';
  Result.Tag := '';
  Result.Stderr := '';

  Cmd := 'command -v curl >/dev/null 2>&1 '
       + '|| { printf ''curl is required\n'' >&2; exit 127; }; '
       + 'github_request() { '
       + 'if [ -n "${GITHUB_TOKEN:-}" ]; then '
       + 'curl -sSL -H "Authorization: Bearer $GITHUB_TOKEN" "$@"; '
       + 'else curl -sSL "$@"; fi; }; '
       + 'HTTPStatus=$(github_request -o "$1" '
       + '-w ''%{http_code}'' "$2"); CurlExit=$?; '
       + 'printf ''%s'' "$HTTPStatus"; '
       + 'exit "$CurlExit"';
  Result.CurlExitCode := RunSh(
    ['-c', Cmd, 'resolve-latest', AResponsePath,
     'https://api.github.com/repos/' + ReleasesRepo + '/releases/latest'],
    '',
    AExtraEnv,
    HTTPOutput,
    Result.Stderr);
  Result.HTTPStatus := Trim(HTTPOutput);
  if FileExists(AResponsePath) then
  begin
    Result.ResponseBody := ReadBinaryFile(AResponsePath);
    Result.Tag := ExtractLatestTag(Result.ResponseBody);
  end;
end;

function LatestTagOutcome(
  const AResolution: TLatestTagResolution): TLatestTagOutcome;
begin
  if AResolution.CurlExitCode <> 0 then
  begin
    if InstallFailureIsSkippable(AResolution.Stderr) then
      Exit(ltoTransientFailure);
    Exit(ltoFailure);
  end;
  if AResolution.HTTPStatus = '404' then Exit(ltoNoRelease);
  if ResolutionIsRateLimited(AResolution) then Exit(ltoRateLimited);
  if AResolution.HTTPStatus <> '200' then Exit(ltoFailure);
  if AResolution.Tag = '' then Exit(ltoFailure);
  Result := ltoResolved;
end;

function LatestTagFailureMessage(
  const AResolution: TLatestTagResolution): string;
begin
  if AResolution.CurlExitCode <> 0 then
    Result := Format('curl exited %d while resolving the latest release',
      [AResolution.CurlExitCode])
  else if (AResolution.HTTPStatus <> '')
    and (AResolution.HTTPStatus <> '000')
    and (AResolution.HTTPStatus <> '200') then
    Result := 'latest-release API returned HTTP ' + AResolution.HTTPStatus
  else if (AResolution.HTTPStatus = '')
    or (AResolution.HTTPStatus = '000') then
    Result := 'curl did not report an HTTP status for the latest release'
  else
    Result := 'latest-release API returned HTTP 200 without a valid tag_name';
  if Trim(AResolution.ResponseBody) <> '' then
    Result := Result + LineEnding + Trim(AResolution.ResponseBody);
  if Trim(AResolution.Stderr) <> '' then
    Result := Result + LineEnding + Trim(AResolution.Stderr);
end;

function TLatestTagResolutionTests.ResolveMode(
  const AMode: string): TLatestTagResolution;
begin
  Result := ResolveLatestTag(
    FScratch + '/response-' + AMode + '.json',
    ['PATH=' + FBinDir + ':' + GetEnvironmentVariable('PATH'),
     'INSTALL_RESOLVE_MODE=' + AMode,
     'GITHUB_TOKEN=',
     'EXPECTED_AUTHORIZATION=']);
end;

procedure TLatestTagResolutionTests.BeforeAll;
begin
  FSkipped := False;
  {$IFNDEF UNIX}
  FSkipped := True;
  WriteLn('  [skip] latest-release resolver classification requires /bin/sh; '
        + 'skipped on non-Unix');
  Exit;
  {$ENDIF}

  FScratch := CreateScratchRoot('latest-tag-resolution');
  FBinDir := FScratch + '/bin';
  FCurlPath := FBinDir + '/curl';
  ForceDirectories(FBinDir);
  WriteTextFile(FCurlPath,
    '#!/bin/sh'#10 +
    'Output=""'#10 +
    'Authorization=""'#10 +
    'while [ "$#" -gt 0 ]; do'#10 +
    '  case "$1" in'#10 +
    '    -H) Authorization="$2"; shift 2 ;;'#10 +
    '    -o) Output="$2"; shift 2 ;;'#10 +
    '    -w) shift 2 ;;'#10 +
    '    *) shift ;;'#10 +
    '  esac'#10 +
    'done'#10 +
    'if [ "${EXPECTED_AUTHORIZATION+x}" = x ] '
      + '&& [ "$Authorization" != "$EXPECTED_AUTHORIZATION" ]; then'#10 +
    '  printf ''unexpected Authorization header: %s\n'' '
      + '"$Authorization" >&2'#10 +
    '  exit 97'#10 +
    'fi'#10 +
    ': > "$Output"'#10 +
    'case "${INSTALL_RESOLVE_MODE:-success}" in'#10 +
    '  success)'#10 +
    '    printf ''%s'' ''{"tag_name":"v1.2.3"}'' > "$Output"'#10 +
    '    printf ''200'' ;;'#10 +
    '  not-found)'#10 +
    '    printf ''%s'' ''{"message":"Not Found"}'' > "$Output"'#10 +
    '    printf ''404'' ;;'#10 +
    '  not-found-curl-error)'#10 +
    '    printf ''%s'' ''{"message":"Not Found"}'' > "$Output"'#10 +
    '    printf ''404'''#10 +
    '    printf ''curl: (23) Failure writing output\n'' >&2'#10 +
    '    exit 23 ;;'#10 +
    '  forbidden)'#10 +
    '    printf ''%s'' ''{"message":"Resource not accessible by integration"}'' '
      + '> "$Output"'#10 +
    '    printf ''403'' ;;'#10 +
    '  unauthorized)'#10 +
    '    printf ''%s'' ''{"message":"Bad credentials"}'' > "$Output"'#10 +
    '    printf ''401'' ;;'#10 +
    '  unprocessable)'#10 +
    '    printf ''%s'' ''{"message":"Validation Failed"}'' > "$Output"'#10 +
    '    printf ''422'' ;;'#10 +
    '  primary-rate-limit)'#10 +
    '    printf ''%s'' ''{"message":"API rate limit exceeded for 192.0.2.1."}'' '
      + '> "$Output"'#10 +
    '    printf ''403'' ;;'#10 +
    '  rate-limit-curl-error)'#10 +
    '    printf ''%s'' ''{"message":"API rate limit exceeded for 192.0.2.1."}'' '
      + '> "$Output"'#10 +
    '    printf ''403'''#10 +
    '    printf ''curl: (23) Failure writing output\n'' >&2'#10 +
    '    exit 23 ;;'#10 +
    '  secondary-rate-limit)'#10 +
    '    printf ''%s'' ''{"message":"You have exceeded a secondary rate limit."}'' '
      + '> "$Output"'#10 +
    '    printf ''429'' ;;'#10 +
    '  server-error)'#10 +
    '    printf ''%s'' ''{"message":"server error"}'' > "$Output"'#10 +
    '    printf ''500'' ;;'#10 +
    '  connectivity)'#10 +
    '    printf ''000'''#10 +
    '    printf ''curl: (6) Could not resolve host: api.github.com\n'' >&2'#10 +
    '    exit 6 ;;'#10 +
    '  curl-error)'#10 +
    '    printf ''000'''#10 +
    '    printf ''curl: (23) Failure writing output\n'' >&2'#10 +
    '    exit 23 ;;'#10 +
    '  malformed)'#10 +
    '    printf ''%s'' ''{"tag_name":'' > "$Output"'#10 +
    '    printf ''200'' ;;'#10 +
    '  truncated-object)'#10 +
    '    printf ''%s'' ''{"tag_name":"v1.2.3"'' > "$Output"'#10 +
    '    printf ''200'' ;;'#10 +
    '  empty)'#10 +
    '    printf ''%s'' ''{}'' > "$Output"'#10 +
    '    printf ''200'' ;;'#10 +
    'esac'#10);
  {$IFDEF UNIX}
  if FpChmod(PChar(FCurlPath), &755) <> 0 then RaiseLastOSError;
  {$ENDIF}
end;

procedure TLatestTagResolutionTests.AfterAll;
begin
  if not FSkipped then RecursiveDelete(FScratch);
end;

procedure TLatestTagResolutionTests.TestSuccessfulResponseResolves;
var Resolution: TLatestTagResolution;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  Resolution := ResolveLatestTag(
    FScratch + '/response-success.json',
    ['PATH=' + FBinDir + ':' + GetEnvironmentVariable('PATH'),
     'INSTALL_RESOLVE_MODE=success',
     'GITHUB_TOKEN=test-token',
     'EXPECTED_AUTHORIZATION=Authorization: Bearer test-token']);
  Expect<Integer>(Ord(LatestTagOutcome(Resolution))).ToBe(Ord(ltoResolved));
  Expect<string>(Resolution.ResponseBody).ToBe('{"tag_name":"v1.2.3"}');
  Expect<string>(Resolution.Tag).ToBe('v1.2.3');
  Expect<string>(Resolution.Stderr).ToBe('');
end;

procedure TLatestTagResolutionTests.TestExplicitNotFoundSkips;
var Resolution: TLatestTagResolution;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  Resolution := ResolveMode('not-found');
  Expect<Integer>(Ord(LatestTagOutcome(Resolution))).ToBe(Ord(ltoNoRelease));
  Resolution := ResolveMode('not-found-curl-error');
  Expect<Integer>(Ord(LatestTagOutcome(Resolution))).ToBe(Ord(ltoFailure));
  Expect<Boolean>(Pos('curl exited 23',
    LatestTagFailureMessage(Resolution)) > 0).ToBe(True);
  Expect<Boolean>(Pos('Not Found',
    LatestTagFailureMessage(Resolution)) > 0).ToBe(True);
  Expect<Boolean>(Pos('Failure writing output',
    LatestTagFailureMessage(Resolution)) > 0).ToBe(True);
end;

procedure TLatestTagResolutionTests.TestConnectivityFailureSkips;
var Resolution: TLatestTagResolution;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  Resolution := ResolveMode('connectivity');
  Expect<Integer>(Ord(LatestTagOutcome(Resolution))).ToBe(
    Ord(ltoTransientFailure));
  Expect<Boolean>(Pos('Could not resolve host', Resolution.Stderr) > 0).ToBe(
    True);
  Resolution := ResolveLatestTag(
    FScratch + '/response-missing-curl.json',
    ['PATH=' + FScratch + '/missing']);
  Expect<Integer>(Ord(LatestTagOutcome(Resolution))).ToBe(
    Ord(ltoTransientFailure));
  Expect<Boolean>(Pos('curl is required', Resolution.Stderr) > 0).ToBe(True);
end;

procedure TLatestTagResolutionTests.TestRateLimitFailuresSkipDistinctly;
var Resolution: TLatestTagResolution;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  Resolution := ResolveMode('primary-rate-limit');
  Expect<Integer>(Ord(LatestTagOutcome(Resolution))).ToBe(
    Ord(ltoRateLimited));
  Expect<Boolean>(Pos('API rate limit exceeded',
    Resolution.ResponseBody) > 0).ToBe(True);
  Expect<string>(Resolution.Stderr).ToBe('');
  Resolution := ResolveMode('secondary-rate-limit');
  Expect<Integer>(Ord(LatestTagOutcome(Resolution))).ToBe(
    Ord(ltoRateLimited));
  Resolution := ResolveMode('rate-limit-curl-error');
  Expect<Integer>(Ord(LatestTagOutcome(Resolution))).ToBe(Ord(ltoFailure));
  Expect<Boolean>(Pos('curl exited 23',
    LatestTagFailureMessage(Resolution)) > 0).ToBe(True);
  Expect<Boolean>(Pos('API rate limit exceeded',
    LatestTagFailureMessage(Resolution)) > 0).ToBe(True);
  Expect<Boolean>(Pos('Failure writing output',
    LatestTagFailureMessage(Resolution)) > 0).ToBe(True);
end;

procedure TLatestTagResolutionTests.TestHTTPFailuresFail;
var Resolution: TLatestTagResolution;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  Resolution := ResolveMode('forbidden');
  Expect<Integer>(Ord(LatestTagOutcome(Resolution))).ToBe(Ord(ltoFailure));
  Expect<Boolean>(Pos('Resource not accessible',
    Resolution.ResponseBody) > 0).ToBe(True);
  Expect<string>(Resolution.Stderr).ToBe('');
  Expect<Boolean>(Pos('HTTP 403',
    LatestTagFailureMessage(Resolution)) > 0).ToBe(True);
  Expect<Boolean>(Pos('Resource not accessible',
    LatestTagFailureMessage(Resolution)) > 0).ToBe(True);
  Resolution := ResolveMode('unauthorized');
  Expect<Integer>(Ord(LatestTagOutcome(Resolution))).ToBe(Ord(ltoFailure));
  Expect<Boolean>(Pos('Bad credentials',
    LatestTagFailureMessage(Resolution)) > 0).ToBe(True);
  Resolution := ResolveMode('unprocessable');
  Expect<Integer>(Ord(LatestTagOutcome(Resolution))).ToBe(Ord(ltoFailure));
  Expect<Boolean>(Pos('Validation Failed',
    LatestTagFailureMessage(Resolution)) > 0).ToBe(True);
  Resolution := ResolveMode('server-error');
  Expect<Integer>(Ord(LatestTagOutcome(Resolution))).ToBe(Ord(ltoFailure));
  Expect<Boolean>(Pos('HTTP 500',
    LatestTagFailureMessage(Resolution)) > 0).ToBe(True);
  Expect<Boolean>(Pos('server error',
    LatestTagFailureMessage(Resolution)) > 0).ToBe(True);
end;

procedure TLatestTagResolutionTests.TestUnclassifiedCurlFailureFails;
var Resolution: TLatestTagResolution;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  Resolution := ResolveMode('curl-error');
  Expect<Integer>(Ord(LatestTagOutcome(Resolution))).ToBe(Ord(ltoFailure));
  Expect<Boolean>(Pos('Failure writing output',
    LatestTagFailureMessage(Resolution)) > 0).ToBe(True);
end;

procedure TLatestTagResolutionTests.TestInvalidSuccessfulResponseFails;
var Resolution: TLatestTagResolution;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  Resolution := ResolveMode('malformed');
  Expect<Integer>(Ord(LatestTagOutcome(Resolution))).ToBe(Ord(ltoFailure));
  Expect<Boolean>(Pos('valid tag_name',
    LatestTagFailureMessage(Resolution)) > 0).ToBe(True);
  Resolution := ResolveMode('empty');
  Expect<Integer>(Ord(LatestTagOutcome(Resolution))).ToBe(Ord(ltoFailure));
  Resolution := ResolveMode('truncated-object');
  Expect<Integer>(Ord(LatestTagOutcome(Resolution))).ToBe(Ord(ltoFailure));
end;

procedure TLatestTagResolutionTests.SetupTests;
begin
  Test('HTTP 200 with a valid tag resolves',
    TestSuccessfulResponseResolves);
  Test('explicit latest-release 404 is no release',
    TestExplicitNotFoundSkips);
  Test('narrow connectivity failure is transient',
    TestConnectivityFailureSkips);
  Test('GitHub API rate limits are a distinct skip',
    TestRateLimitFailuresSkipDistinctly);
  Test('non-rate-limit HTTP errors fail with API details',
    TestHTTPFailuresFail);
  Test('unclassified curl failure fails with stderr',
    TestUnclassifiedCurlFailureFails);
  Test('empty or malformed HTTP 200 fails resolution',
    TestInvalidSuccessfulResponseFails);
end;

{ Every run of install.sh in this suite starts here, in FScratch, so its
  environment is set in one place. The timeout has no default because the
  shell helper's own default is declared after this class. }
function TInstallScriptVerificationTests.RunInstall(const AMode, AInstallDir,
  ASearchPath: string; out AStderr: string;
  const ATimeoutMilliseconds: QWord): Integer;
var InstallOut: string;
begin
  Result := RunSh(
    [FInstallPath],
    FScratch,
    ['PATH=' + ASearchPath,
     'LWPT_VERSION=v1.2.3',
     'INSTALL_DIR=' + AInstallDir,
     'INSTALL_CHECKSUM_MODE=' + AMode,
     'SUDO_CALLS_LOG=' + FSudoCalls],
    InstallOut,
    AStderr,
    ATimeoutMilliseconds);
end;

{ The fake curl and the fake sudo first, then the system's tools. }
function TInstallScriptVerificationTests.SearchPathWithSudo: string;
begin
  Result := FBinDir + ':/usr/bin:/bin';
end;

function TInstallScriptVerificationTests.RunMode(const AMode: string;
  out AStderr: string): Integer;
begin
  Result := RunInstall(AMode, FScratch + '/install', SearchPathWithSudo,
    AStderr, SH_RUN_TIMEOUT_MILLISECONDS);
end;

{ Installs the stand-in release into a folder this user cannot write to:
  that folder itself when AInstallDirExists, and else one that does not
  exist under it. False for root, which can write anywhere. }
function TInstallScriptVerificationTests.RunIntoLockedFolder(
  const ASearchPath: string; const AInstallDirExists: Boolean;
  out AInstallDir, AStderr: string; out AExitCode: Integer): Boolean;
var Locked: string;
begin
  Result := False;
  AInstallDir := '';
  AStderr := '';
  AExitCode := -1;
  {$IFDEF UNIX}
  if FpGetuid = 0 then
  begin
    WriteLn('  [skip] root can write to any folder, so it never needs sudo');
    Exit;
  end;
  if AInstallDirExists then
  begin
    Locked := FScratch + '/locked-itself';
    AInstallDir := Locked;
  end
  else
  begin
    Locked := FScratch + '/locked';
    AInstallDir := Locked + '/bin';
  end;
  ForceDirectories(Locked);
  if FpChmod(PChar(Locked), &555) <> 0 then RaiseLastOSError;
  try
    AExitCode := RunInstall('installable', AInstallDir, ASearchPath, AStderr,
      SH_RUN_TIMEOUT_MILLISECONDS);
  finally
    if FpChmod(PChar(Locked), &755) <> 0 then RaiseLastOSError;
  end;
  Result := True;
  {$ENDIF}
end;

procedure TInstallScriptVerificationTests.BeforeAll;
const
  { What install.sh and the fake curl run, apart from sudo. }
  TOOLS: array[0..16] of string = ('awk', 'basename', 'chmod', 'dirname',
    'grep', 'gzip', 'head', 'mkdir', 'mktemp', 'mv', 'rm', 'sed', 'sha256sum',
    'shasum', 'sleep', 'tar', 'uname');
var
  CurlPath, SudoPath, Tool: string;
  i: Integer;
begin
  FSkipped := False;
  {$IFNDEF UNIX}
  FSkipped := True;
  WriteLn('  [skip] install.sh checksum fixtures require /bin/sh; '
        + 'skipped on non-Unix');
  Exit;
  {$ENDIF}

  FScratch := CreateScratchRoot('install-script-verification');
  FBinDir := FScratch + '/bin';
  FInstallPath := GetCurrentDir + '/scripts/install.sh';
  ForceDirectories(FBinDir);
  CurlPath := FBinDir + '/curl';
  WriteTextFile(CurlPath,
    '#!/bin/sh'#10 +
    'Output=""'#10 +
    'URL=""'#10 +
    'while [ "$#" -gt 0 ]; do'#10 +
    '  case "$1" in'#10 +
    '    -o) Output="$2"; shift 2 ;;'#10 +
    '    -*) shift ;;'#10 +
    '    *) URL="$1"; shift ;;'#10 +
    '  esac'#10 +
    'done'#10 +
    { A stalled transfer: report this curl and its child, then block. }
    'if [ "$INSTALL_CHECKSUM_MODE" = stalled ]; then'#10 +
    '  sleep 300 &'#10 +
    '  printf ''stalled-pid %s\nstalled-pid %s\n'' "$$" "$!" >&2'#10 +
    '  wait'#10 +
    '  exit 1'#10 +
    'fi'#10 +
    'case "$URL" in'#10 +
    '  *-checksums.txt)'#10 +
    '    case "$INSTALL_CHECKSUM_MODE" in'#10 +
    '      missing-file)'#10 +
    '        printf ''curl: (22) The requested URL returned error: 404\n'' >&2'#10 +
    '        exit 22 ;;'#10 +
    '      missing-entry)'#10 +
    '        printf ''deadbeef  another-asset.tar.gz\n'' > "$Output" ;;'#10 +
    { The checksum of the stand-in archive this curl wrote just before. }
    '      installable)'#10 +
    '        for Archive in "$(dirname "$Output")"/*.tar.gz; do'#10 +
    '          if command -v sha256sum >/dev/null 2>&1; then'#10 +
    '            Sum=$(sha256sum "$Archive" | awk ''{print $1}'')'#10 +
    '          else'#10 +
    '            Sum=$(shasum -a 256 "$Archive" | awk ''{print $1}'')'#10 +
    '          fi'#10 +
    '          printf ''%s  %s\n'' "$Sum" "$(basename "$Archive")" > "$Output"'#10 +
    '        done ;;'#10 +
    '    esac ;;'#10 +
    '  *)'#10 +
    { A stand-in release: the archive install.sh expects, holding a script
      named lwpt. }
    '    if [ "$INSTALL_CHECKSUM_MODE" = installable ]; then'#10 +
    '      Base=$(basename "$URL" .tar.gz)'#10 +
    '      Work=$(mktemp -d)'#10 +
    '      mkdir "$Work/$Base"'#10 +
    '      printf ''#!/bin/sh\necho stand-in\n'' > "$Work/$Base/lwpt"'#10 +
    '      tar czf "$Output" -C "$Work" "$Base"'#10 +
    '      rm -rf "$Work"'#10 +
    '    else'#10 +
    '      printf ''not-an-archive'' > "$Output"'#10 +
    '    fi ;;'#10 +
    'esac'#10);
  { A sudo that records what it was asked to run and refuses. }
  FSudoCalls := FScratch + '/sudo-calls';
  SudoPath := FBinDir + '/sudo';
  WriteTextFile(SudoPath,
    '#!/bin/sh'#10 +
    'printf ''%s\n'' "$*" >> "$SUDO_CALLS_LOG"'#10 +
    'exit 1'#10);
  {$IFDEF UNIX}
  if FpChmod(PChar(CurlPath), &755) <> 0 then RaiseLastOSError;
  if FpChmod(PChar(SudoPath), &755) <> 0 then RaiseLastOSError;
  { A PATH with no sudo on it: the fake curl and links to the system's
    tools. A tool this system lacks, such as sha256sum on macOS, is left
    out. }
  FNoSudoBinDir := FScratch + '/no-sudo-bin';
  ForceDirectories(FNoSudoBinDir);
  if FpSymlink(PChar(CurlPath), PChar(FNoSudoBinDir + '/curl')) <> 0 then
    RaiseLastOSError;
  for i := Low(TOOLS) to High(TOOLS) do
  begin
    { No options: the default also looks in the current folder. }
    Tool := FileSearch(TOOLS[i], '/usr/bin:/bin', []);
    if (Tool <> '')
      and (FpSymlink(PChar(Tool), PChar(FNoSudoBinDir + '/' + TOOLS[i])) <> 0) then
      RaiseLastOSError;
  end;
  {$ENDIF}
end;

procedure TInstallScriptVerificationTests.AfterAll;
begin
  if not FSkipped then RecursiveDelete(FScratch);
end;

procedure TInstallScriptVerificationTests.TestMissingChecksumsFileFails;
var InstallStderr: string;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  Expect<Boolean>(RunMode('missing-file', InstallStderr) <> 0).ToBe(True);
  Expect<Boolean>(Pos('could not download checksums file',
    InstallStderr) > 0).ToBe(True);
end;

procedure TInstallScriptVerificationTests.TestMissingChecksumEntryFails;
var InstallStderr: string;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  Expect<Boolean>(RunMode('missing-entry', InstallStderr) <> 0).ToBe(True);
  Expect<Boolean>(Pos('checksums file has no entry',
    InstallStderr) > 0).ToBe(True);
end;

{ An INSTALL_DIR that does not exist yet, under a folder this user can write
  to, needs no sudo (#550). }
procedure TInstallScriptVerificationTests.TestMissingInstallDirIsMadeWithoutSudo;
var
  InstallDir, InstallStderr: string;
  InstallCode: Integer;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  DeleteFile(FSudoCalls);
  InstallDir := FScratch + '/fresh/nested/bin';
  InstallCode := RunInstall('installable', InstallDir, SearchPathWithSudo,
    InstallStderr, SH_RUN_TIMEOUT_MILLISECONDS);
  if InstallCode <> 0 then WriteLn('  install.sh stderr: ', InstallStderr);
  Expect<Integer>(InstallCode).ToBe(0);
  Expect<Boolean>(FileExists(InstallDir + '/lwpt')).ToBe(True);
  Expect<Boolean>(FileExists(FSudoCalls)).ToBe(False);
end;

{ sudo is still asked to make a folder this user cannot make. The fake sudo
  refuses, so the install stops there and the folder is not made. }
procedure TInstallScriptVerificationTests.TestInstallDirThisUserCannotMakeAsksSudo;
var
  InstallDir, InstallStderr, SudoCalls: string;
  InstallCode: Integer;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  DeleteFile(FSudoCalls);
  if not RunIntoLockedFolder(SearchPathWithSudo, False, InstallDir,
    InstallStderr, InstallCode) then
  begin
    Expect<Boolean>(True).ToBe(True);
    Exit;
  end;
  SudoCalls := '';
  if FileExists(FSudoCalls) then SudoCalls := ReadBinaryFile(FSudoCalls);
  if (InstallCode = 0) or (SudoCalls = '') then
    WriteLn('  install.sh stderr: ', InstallStderr);
  Expect<Boolean>(InstallCode <> 0).ToBe(True);
  Expect<Boolean>(DirectoryExists(InstallDir)).ToBe(False);
  Expect<Boolean>(Pos('mkdir -p ' + InstallDir, SudoCalls) > 0).ToBe(True);
end;

{ A folder that exists and that this user cannot write to still goes through
  sudo, as the default /usr/local/bin does. }
procedure TInstallScriptVerificationTests.TestUnwritableInstallDirAsksSudo;
var
  InstallDir, InstallStderr, SudoCalls: string;
  InstallCode: Integer;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  DeleteFile(FSudoCalls);
  if not RunIntoLockedFolder(SearchPathWithSudo, True, InstallDir,
    InstallStderr, InstallCode) then
  begin
    Expect<Boolean>(True).ToBe(True);
    Exit;
  end;
  SudoCalls := '';
  if FileExists(FSudoCalls) then SudoCalls := ReadBinaryFile(FSudoCalls);
  if (InstallCode = 0) or (SudoCalls = '') then
    WriteLn('  install.sh stderr: ', InstallStderr);
  Expect<Boolean>(InstallCode <> 0).ToBe(True);
  Expect<Boolean>(FileExists(InstallDir + '/lwpt')).ToBe(False);
  Expect<Boolean>(Pos('mkdir -p ' + InstallDir, SudoCalls) > 0).ToBe(True);
end;

{ A relative INSTALL_DIR is under the folder install.sh was started in, not
  under the temporary folder it downloads into and removes. }
procedure TInstallScriptVerificationTests.TestRelativeInstallDirIsUnderTheStartingFolder;
var
  InstallStderr: string;
  InstallCode: Integer;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  DeleteFile(FSudoCalls);
  InstallCode := RunInstall('installable', 'relative/bin', SearchPathWithSudo,
    InstallStderr, SH_RUN_TIMEOUT_MILLISECONDS);
  if InstallCode <> 0 then WriteLn('  install.sh stderr: ', InstallStderr);
  Expect<Integer>(InstallCode).ToBe(0);
  Expect<Boolean>(FileExists(FScratch + '/relative/bin/lwpt')).ToBe(True);
  Expect<Boolean>(FileExists(FSudoCalls)).ToBe(False);
end;

{ With no sudo on PATH, the same folder stops the install with a message
  that says what to do. }
procedure TInstallScriptVerificationTests.TestInstallDirThisUserCannotMakeStopsWithoutSudo;
var
  InstallDir, InstallStderr: string;
  InstallCode: Integer;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  if not RunIntoLockedFolder(FNoSudoBinDir, False, InstallDir, InstallStderr,
    InstallCode) then
  begin
    Expect<Boolean>(True).ToBe(True);
    Exit;
  end;
  Expect<Boolean>(InstallCode <> 0).ToBe(True);
  Expect<Boolean>(DirectoryExists(InstallDir)).ToBe(False);
  Expect<string>(Trim(InstallStderr)).ToBe('install.sh: ' + InstallDir
    + ' is not writable and sudo is not available — set INSTALL_DIR to a'
    + ' writable location');
end;

{ install.sh prints "Downloading" and then waits on curl, which forwards
  nothing: a stalled transfer must not hold the test past its deadline,
  and neither the shell nor the curl it started may survive it. }
procedure TInstallScriptVerificationTests.ExpectStalledDownloadTerminated;
const
  DEADLINE_MILLISECONDS = 1500;
var
  InstallStderr, Failure, Line: string;
  Lines: TStringList;
  StartedAt, Elapsed: QWord;
  Pids: array of LongInt;
  Pid: LongInt;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  Failure := '';
  StartedAt := GetTickCount64;
  try
    RunInstall('stalled', FScratch + '/install', SearchPathWithSudo,
      InstallStderr, DEADLINE_MILLISECONDS);
  except
    on E: Exception do Failure := E.Message;
  end;
  Elapsed := GetTickCount64 - StartedAt;
  Expect<Boolean>(Pos('exceeded its ' + IntToStr(DEADLINE_MILLISECONDS)
    + ' ms deadline and was terminated with its process group', Failure) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('Downloading', Failure) > 0).ToBe(True);
  Expect<Boolean>(Elapsed < DEADLINE_MILLISECONDS
    + CHILD_TERMINATION_GRACE_MILLISECONDS + CHILD_KILL_MILLISECONDS + 3000)
    .ToBe(True);
  Pids := nil;
  Lines := TStringList.Create;
  try
    Lines.Text := StringReplace(Failure, '; ', LineEnding, [rfReplaceAll]);
    for Line in Lines do
      if Pos('stalled-pid ', Line) > 0 then
      begin
        SetLength(Pids, Length(Pids) + 1);
        Pids[High(Pids)] := StrToInt(Trim(Copy(Line,
          Pos('stalled-pid ', Line) + 12, MaxInt)));
      end;
  finally
    Lines.Free;
  end;
  { The fake curl and the sleep it started. }
  Expect<Boolean>(Length(Pids) >= 2).ToBe(True);
  for Pid in Pids do Expect<Boolean>(ProcessIsLive(Pid)).ToBe(False);
end;

procedure TInstallScriptVerificationTests.TestStalledDownloadIsTerminatedWithItsDescendants;
begin
  ExpectStalledDownloadTerminated;
end;

{ An adopting subreaper that defers reaping keeps exited descendants as
  zombies in the shell's group, which kill(-group, 0) still reports. This
  program becomes that subreaper: the killed curl and sleep are its
  zombies until the group wait reaps them, and the wait must still end. }
procedure TInstallScriptVerificationTests.TestStalledDownloadUnderASubreaper;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  {$IFDEF LINUX}
  Expect<Integer>(prctl(PR_SET_CHILD_SUBREAPER, 1)).ToBe(0);
  try
    ExpectStalledDownloadTerminated;
  finally
    prctl(PR_SET_CHILD_SUBREAPER, 0);
  end;
  {$ENDIF}
end;

{ A group whose only member is a zombie that is not this program's to reap
  counts as finished, although kill(-group, 0) still succeeds for it. A
  forked child that leads its own group and exits stands in for a zombie
  whose adopting parent defers reaping. }
procedure TInstallScriptVerificationTests.TestZombieOnlyGroupIsFinished;
{$IFDEF LINUX}
var
  Child: TPid;
  State: Char;
  Parent, Group: LongInt;
  StartedAt: QWord;
{$ENDIF}
begin
  {$IFDEF LINUX}
  Child := FpFork;
  if Child = 0 then
  begin
    SetProcessGroup(0, 0);
    FpExit(0);
  end;
  Expect<Boolean>(Child > 0).ToBe(True);
  try
    SetProcessGroup(Child, Child);
    StartedAt := GetTickCount64;
    repeat
      if ReadProcessStat(Child, State, Parent, Group) and (State = 'Z')
        and (Group = Child) then Break;
      Sleep(5);
    until GetTickCount64 - StartedAt >= 5000;
    Expect<Boolean>(State = 'Z').ToBe(True);
    Expect<Integer>(Group).ToBe(Child);
    Expect<Integer>(FpKill(-Child, 0)).ToBe(0);
    { The zombie is passed as the shell, which the wait never reaps. }
    Expect<Boolean>(ProcessGroupHasLiveMembers(Child, Child)).ToBe(False);
    Expect<Boolean>(ProcessIsLive(Child)).ToBe(False);
  finally
    { Bounded: the child normally is the observed zombie already; one that
      is not is killed first. }
    if Child > 0 then
    begin
      FpKill(Child, SIGKILL);
      StartedAt := GetTickCount64;
      while (FpWaitpid(Child, nil, WNOHANG) = 0)
        and (GetTickCount64 - StartedAt < 5000) do
        Sleep(5);
    end;
  end;
  {$ELSE}
  Expect<Boolean>(True).ToBe(True);
  {$ENDIF}
end;

procedure TInstallScriptVerificationTests.SetupTests;
begin
  Test('missing checksums file fails closed',
    TestMissingChecksumsFileFails);
  Test('missing asset entry fails closed',
    TestMissingChecksumEntryFails);
  Test('an INSTALL_DIR that does not exist yet is made without sudo',
    TestMissingInstallDirIsMadeWithoutSudo);
  Test('an INSTALL_DIR this user cannot make asks sudo to make it',
    TestInstallDirThisUserCannotMakeAsksSudo);
  Test('an INSTALL_DIR that exists and is not writable asks sudo',
    TestUnwritableInstallDirAsksSudo);
  Test('a relative INSTALL_DIR is under the folder install.sh started in',
    TestRelativeInstallDirIsUnderTheStartingFolder);
  Test('an INSTALL_DIR this user cannot make stops the install without sudo',
    TestInstallDirThisUserCannotMakeStopsWithoutSudo);
  Test('a stalled download is terminated with its descendants',
    TestStalledDownloadIsTerminatedWithItsDescendants);
  {$IFDEF LINUX}
  Test('a stalled download ends under a subreaper that keeps zombies',
    TestStalledDownloadUnderASubreaper);
  Test('a process group of unreaped zombies counts as finished',
    TestZombieOnlyGroupIsFinished);
  {$ELSE}
  Skip('a stalled download ends under a subreaper that keeps zombies',
    TestStalledDownloadUnderASubreaper, 'child subreapers are Linux-only');
  Skip('a process group of unreaped zombies counts as finished',
    TestZombieOnlyGroupIsFinished, 'procfs process states are Linux-only');
  {$ENDIF}
end;

procedure TInstallScriptE2E.BeforeAll;
var
  StartedAt: QWord;
  InstallOut: string;
  Resolution: TLatestTagResolution;
begin
  FOrigDir  := GetCurrentDir;
  FRepoRoot := GetCurrentDir;   { lwpt test sets CWD to the project root }
  FScratch  := CreateScratchRoot('install-script-e2e');
  FBinDir   := FScratch + '/bin';

  FSkipped := SkipNetworkTests;
  FInstallExitCode := -1;
  FInstallStderr := '';
  FResolveFailure := '';
  {$IFNDEF UNIX}
  FSkipped := True;
  {$ENDIF}

  if FSkipped then
  begin
    {$IFNDEF UNIX}
    WriteLn('  [skip] install.sh is Unix-only; Windows install.ps1 smoke is separate');
    {$ELSE}
    WriteLn('  [skip] LWPT_ENABLE_NETWORK=1 not set; install-script test skipped');
    {$ENDIF}
    Exit;
  end;

  { Resolve "latest" — the single source of truth. Only an explicit 404,
    a documented GitHub rate-limit response, or a narrowly classified
    connectivity failure skips. }
  StartedAt := TimingMilliseconds;
  Resolution := ResolveLatestTag(FScratch + '/latest-release.json', []);
  RecordLiveOperation(StartedAt);
  case LatestTagOutcome(Resolution) of
    ltoNoRelease:
      begin
        WriteLn('  [skip] no normal (non-prerelease) release published yet; '
              + 'release.yml''s per-release install check covers prereleases');
        FSkipped := True;
        Exit;
      end;
    ltoTransientFailure:
      begin
        WriteLn('  [skip] github.com unreachable or curl missing (transient/env); '
              + 'install-script test skipped');
        FSkipped := True;
        Exit;
      end;
    ltoRateLimited:
      begin
        WriteLn('  [skip] GitHub latest-release API rate limit reached; '
              + 'install-script test skipped');
        FSkipped := True;
        Exit;
      end;
    ltoFailure:
      begin
        FResolveFailure := LatestTagFailureMessage(Resolution);
        Exit;
      end;
    ltoResolved:
      FResolvedTag := Resolution.Tag;
  end;

  if FResolvedTag = '' then
  begin
    FResolveFailure := 'latest-release resolution produced no tag';
    Exit;
  end;

  RecursiveDelete(FScratch);
  ForceDirectories(FBinDir);

  { Pass the resolved tag explicitly so install.sh installs exactly what
    we resolved (no re-resolution race) and we know the expected version. }
  StartedAt := TimingMilliseconds;
  FInstallExitCode := RunSh(
    [FRepoRoot + '/scripts/install.sh'],
    FRepoRoot,
    ['LWPT_VERSION=' + FResolvedTag, 'INSTALL_DIR=' + FBinDir],
    InstallOut,
    FInstallStderr);
  RecordLiveOperation(StartedAt);

  if (FInstallExitCode <> 0) and InstallFailureIsSkippable(FInstallStderr) then
  begin
    WriteLn('  [skip] github.com unreachable (transient); install-script test skipped');
    FSkipped := True;
  end;
end;

procedure TInstallScriptE2E.AfterAll;
begin
  SetCurrentDir(FOrigDir);
end;

procedure TInstallScriptE2E.TestLatestReleaseResolved;
begin
  if FSkipped then begin Expect<Boolean>(True).ToBe(True); Exit; end;
  if FResolveFailure <> '' then
    WriteLn('--- latest-release resolution failure ---'#10,
      FResolveFailure, #10'---');
  Expect<string>(FResolveFailure).ToBe('');
end;

procedure TInstallScriptE2E.TestInstallScriptExitsZero;
begin
  if FSkipped or (FResolveFailure <> '') then
    begin Expect<Boolean>(True).ToBe(True); Exit; end;
  if FInstallExitCode <> 0 then
    WriteLn('--- install.sh stderr ---'#10, FInstallStderr, #10'---');
  Expect<Integer>(FInstallExitCode).ToBe(0);
end;

procedure TInstallScriptE2E.TestBinaryInstalledAndExecutable;
var BinPath: string;
begin
  if FSkipped or (FResolveFailure <> '') then
    begin Expect<Boolean>(True).ToBe(True); Exit; end;
  BinPath := FBinDir + '/lwpt';
  Expect<Boolean>(FileExists(BinPath)).ToBe(True);
  Expect<Boolean>(FileIsExecutable(BinPath)).ToBe(True);
end;

procedure TInstallScriptE2E.TestInstalledBinaryReportsVersion;
var R: TLwptResult;
begin
  if FSkipped or (FResolveFailure <> '') then
    begin Expect<Boolean>(True).ToBe(True); Exit; end;
  { Point RunLwpt at the freshly-installed binary + ask its version.
    Expected is DERIVED from the resolved tag (binary == tag, per the
    stamp-from-tag policy in ADR-0026) — one source of truth, no second
    constant to drift. Proves the binary is the right architecture, not
    corrupt, and runnable. }
  SetLwptBinaryPath(FBinDir + '/lwpt');
  R := RunLwpt(['--version']);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(Trim(R.Stdout)).ToBe('lwpt ' + StripLeadingV(FResolvedTag));
end;

procedure TInstallScriptE2E.SetupTests;
begin
  Test('latest published release resolves without hidden failure',
    TestLatestReleaseResolved);
  Test('install.sh exits zero installing the latest published release',
    TestInstallScriptExitsZero);
  Test('binary lands in INSTALL_DIR and is executable',
    TestBinaryInstalledAndExecutable);
  Test('installed binary reports the resolved tag as its version',
    TestInstalledBinaryReportsVersion);
end;

begin
  TestRunnerProgram.AddSuite(TLatestTagResolutionTests.Create(
    'latest-release resolution classification (E2E)'));
  TestRunnerProgram.AddSuite(TInstallScriptVerificationTests.Create(
    'install.sh: checksum verification (E2E)'));
  TestRunnerProgram.AddSuite(TInstallScriptE2E.Create(
    'install.sh: latest-release smoke (E2E)'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.
