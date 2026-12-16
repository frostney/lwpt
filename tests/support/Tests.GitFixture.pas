{ Shared setup and cleanup for private, offline Git repositories. }
unit Tests.GitFixture;

{$mode delphi}{$H+}
{$J-}

interface

procedure GitFixtureCommand(const ARoot: string; const AArguments: array of string);
procedure InitGitFixture(const ARoot: string);
procedure CleanGitFixture(const ARoot: string);

implementation

uses
  SysUtils,

  Tests.ProcessSupport;

procedure GitFixtureCommand(const ARoot: string; const AArguments: array of string);
var
  Output: string;
begin
  if RunChildCommand(ARoot, 'git', AArguments, Output) <> 0 then
    raise Exception.Create('git command failed: ' + Output);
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
