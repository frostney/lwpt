{ Shared setup and cleanup for private, offline Git repositories. }
unit Tests.GitFixture;

{$mode delphi}{$H+}
{$J-}

interface

uses
  Tests.LwptSubprocess;

function GitFixtureQuery(const AArguments: array of string; const ARoot: string;
  const AExtra: array of string; const AInput: string = ''): TLwptResult; overload;
function GitFixtureQuery(const AArguments: array of string;
  const ARoot: string): TLwptResult; overload;
procedure GitFixtureCommand(const ARoot: string; const AArguments: array of string);
procedure InitGitFixture(const ARoot: string);
procedure CleanGitFixture(const ARoot: string);

implementation

uses
  Process,
  StrUtils,
  SysUtils,

  Tests.ProcessSupport;

function RunInFixture(const AExecutable, ARoot: string;
  const AArguments, AExtra: array of string; const AInput: string): TLwptResult;
var
  P: TProcess;
  I: Integer;
  Item: string;
begin
  { These test queries consume only short, fixed records. }
  if Length(AInput) > 256 then raise Exception.Create('fixture input is too large');
  Result := Default(TLwptResult);
  P := TProcess.Create(nil);
  try
    P.Executable := AExecutable;
    P.CurrentDirectory := ARoot;
    P.Options := [poUsePipes];
    for Item in AArguments do P.Parameters.Add(Item);
    { Inherited Git paths can direct an init or commit outside ARoot.
      Also avoid global ignores, signing defaults and hook templates. }
    for I := 1 to GetEnvironmentVariableCount do
    begin
      Item := GetEnvironmentString(I);
      if not StartsText('GIT_', Item) then P.Environment.Add(Item);
    end;
    P.Environment.Add('GIT_CONFIG_NOSYSTEM=1');
    P.Environment.Add('GIT_CONFIG_GLOBAL=' + ARoot + '/.git/empty-global');
    { Even with no global configuration Git reads the user's default
      excludes file unless core.excludesFile is set explicitly. }
    P.Environment.Add('GIT_CONFIG_COUNT=1');
    P.Environment.Add('GIT_CONFIG_KEY_0=core.excludesFile');
    P.Environment.Add('GIT_CONFIG_VALUE_0=' + ARoot + '/.git/empty-excludes');
    P.Environment.Add('GIT_TERMINAL_PROMPT=0');
    for Item in AExtra do P.Environment.Values[Copy(Item, 1, Pos('=', Item) - 1)] :=
      Copy(Item, Pos('=', Item) + 1, MaxInt);
    ExecuteOwnedChild(P);
    try
      if AInput <> '' then P.Input.WriteBuffer(AInput[1], Length(AInput));
      P.CloseInput;
      Result.ExitCode := FinishChild(P, Result.Stdout, Result.Stderr);
      Result.ProcessExitCode := P.ExitCode;
      Result.ProcessExitStatus := P.ExitStatus;
    finally
      ReapChild(P);
    end;
  finally
    P.Free;
  end;
end;

function GitFixtureQuery(const AArguments: array of string; const ARoot: string;
  const AExtra: array of string; const AInput: string): TLwptResult;
begin
  Result := RunInFixture(LwptBinaryPath, ARoot, AArguments, AExtra, AInput);
end;

function GitFixtureQuery(const AArguments: array of string;
  const ARoot: string): TLwptResult;
begin
  Result := GitFixtureQuery(AArguments, ARoot, []);
end;

procedure GitFixtureCommand(const ARoot: string; const AArguments: array of string);
var
  Run: TLwptResult;
begin
  Run := RunInFixture('git', ARoot, AArguments, [], '');
  if Run.ExitCode <> 0 then
    raise Exception.Create('git command failed: ' + Run.Stderr + Run.Stdout);
end;

procedure InitGitFixture(const ARoot: string);
begin
  GitFixtureCommand(ARoot, ['init', '-q']);
  GitFixtureCommand(ARoot, ['config', 'user.name', 'Test Author']);
  GitFixtureCommand(ARoot, ['config', 'user.email', 'author@example.invalid']);
  GitFixtureCommand(ARoot, ['config', 'commit.gpgSign', 'false']);
end;

procedure CleanGitFixture(const ARoot: string);
{$IFDEF MSWINDOWS}
var
  Output: string;
{$ENDIF}
begin
  { Git for Windows marks loose objects read-only. Limit the attribute
    change to this suite's private repository before removing it. }
  {$IFDEF MSWINDOWS}
  if DirectoryExists(ARoot + '/.git/objects') then
    if RunChildCommand(ARoot, 'attrib.exe',
        ['-R', '.git\objects\*', '/S'], Output) <> 0 then
      raise Exception.Create('cannot clean fixture Git objects: ' + Output);
  {$ENDIF}
end;

end.
