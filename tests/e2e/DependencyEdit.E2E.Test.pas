{ DependencyEdit.E2E.Test — verify the command's response to a second
  writer changing the lock after planning, before publication. }
program DependencyEdit.E2E.Test;

{$mode delphi}{$H+}

uses
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

const
  TruncateMode = '--truncate';
  ReplacementMode = '--replace-lock';

type
  TLWPTDependencyEdits = class(TTestSuite)
  private
    FRoot, FManifest, FLock, FOriginal, FConfig, FModule: string;
    function InterruptRemove(const AMode: string): TLwptResult;
  public
    procedure SetupTests; override;
    procedure TestTruncatedLock;
    procedure TestReplacedLock;
  end;

function TLWPTDependencyEdits.InterruptRemove(const AMode: string): TLwptResult;
var
  Run: TLwptResult;
  Name, Manifest, Config, Child: string;
begin
  Name := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FRoot := CreateScratchRoot('edit' + AMode);
  FManifest := FRoot + '/' + Name + '.toml';
  FLock := FRoot + '/' + Name + '.lock';
  FConfig := FRoot + '/' + Name + '.cfg';
  FModule := FRoot + '/.' + Name + '/modules/leaf/' + Name + '.toml';
  WriteTextFile(FManifest, '[package]'#10'name = "app"'#10'version = "1.0.0"'#10);
  WriteTextFile(FRoot + '/vendor/leaf/' + Name + '.toml',
    '[package]'#10'name = "leaf"'#10'version = "1.0.0"'#10);
  Run := RunLwpt(['add', './vendor/leaf'], FRoot);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  FOriginal := ReadBinaryFile(FLock);
  Config := ReadBinaryFile(FConfig);
  Child := StringReplace(StringReplace(ExpandFileName(ParamStr(0)),
    '\', '\\', [rfReplaceAll]), '"', '\"', [rfReplaceAll]);
  Manifest := ReadBinaryFile(FManifest) + '[preinstall]'#10
    + 'edit = { command = "' + Child + '", args = ["'
    + AMode + '", "' + Name + '.lock"] }'#10;
  WriteTextFile(FManifest, Manifest);
  Manifest := ReadBinaryFile(FManifest);
  Result := RunLwpt(['remove', 'leaf'], FRoot);
  Expect<Boolean>(Result.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadBinaryFile(FManifest)).ToBe(Manifest);
  Expect<string>(ReadBinaryFile(FConfig)).ToBe(Config);
  Expect<Boolean>(FileExists(FModule)).ToBe(True);
end;

procedure TLWPTDependencyEdits.TestTruncatedLock;
var
  Run: TLwptResult;
begin
  Run := InterruptRemove(TruncateMode);
  Expect<string>(Trim(ReadBinaryFile(FLock))).ToBe('');
  Expect<Boolean>(Pos('changed while planning', Run.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('retry', Run.Stderr) > 0).ToBe(True);
  Expect<Integer>(Pos('Delete', Run.Stderr)).ToBe(0);
  { A retry after restoring the interrupted file reads a fresh plan. }
  WriteTextFile(FLock, FOriginal);
  Run := RunLwpt(['remove', 'leaf'], FRoot);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(FileExists(FModule)).ToBe(False);
  Run := RunLwpt(['install', '--frozen'], FRoot);
  Expect<Integer>(Run.ExitCode).ToBe(0);
end;

procedure TLWPTDependencyEdits.TestReplacedLock;
var
  Run: TLwptResult;
begin
  Run := InterruptRemove(ReplacementMode);
  Expect<string>(Trim(ReadBinaryFile(FLock))).ToBe('version = 3');
  Expect<Boolean>(Pos('changed while planning', Run.Stderr) > 0).ToBe(True);
  Expect<Integer>(Pos('repair', Run.Stderr)).ToBe(0);
end;

procedure TLWPTDependencyEdits.SetupTests;
begin
  Test('an interrupted lock write permits a fresh retry', TestTruncatedLock);
  Test('a replacement lock also invalidates a pending plan', TestReplacedLock);
end;

begin
  if (ParamStr(1) = TruncateMode) or (ParamStr(1) = ReplacementMode) then
  begin
    if FileExists('entered') then Halt(0);
    WriteTextFile(ExpandFileName('entered'), 'yes');
    if ParamStr(1) = ReplacementMode then
      WriteTextFile(ExpandFileName(ParamStr(2)), 'version = 3'#10)
    else
      WriteTextFile(ExpandFileName(ParamStr(2)), '');
    Halt(0);
  end;
  TestRunnerProgram.AddSuite(TLWPTDependencyEdits.Create('dependency edits'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.
