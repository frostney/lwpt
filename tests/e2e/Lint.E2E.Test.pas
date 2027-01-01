{ Exercise only the installed command surface and observable file effects. }
program Lint.E2E.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF MSWINDOWS}
  Process,
  Windows,
  Tests.ProcessSupport,
  {$ELSE}
  BaseUnix,
  {$ENDIF}
  Classes,
  SysUtils,

  fpjson,
  jsonparser,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

const
  TeamPolicy = '[lint]'#10'rulesets = ["team.rules"]'#10;
  Header = 'ruleset Team version 1 ast 1;'#10;
  Names = Header + 'rule Names warning;'#10
    + 'begin for f in files do report(f, f.name) end;'#10'end.'#10;

type
  TLWPTLintE2E = class(TTestSuite)
  private
    FRoot, FTool, FManifest, FRuleFile, FFile: string;
    procedure Configure(const APolicy: string);
    procedure Workspace(const AName, AConfig: string);
    function Query(const AArgs: array of string; const ACode: Integer = 0): string;
    procedure Failure(const AReason: string);
  protected
    procedure BeforeEach; override;
  public
    procedure SetupTests; override;
    procedure TestNoRules;
    procedure TestSelection;
    procedure TestWorkspaceInventory;
    procedure TestSourceAccess;
    procedure TestSelectorEncoding;
    procedure TestEscapedNames;
    procedure TestModifierNames;
    procedure TestModifierSyntax;
    procedure TestModifierContexts;
    procedure TestParserGaps;
    procedure TestPolicy;
    procedure TestAST;
    procedure TestDirectives;
    procedure TestInactiveInclude;
    procedure TestIncludeForms;
    procedure TestAggregate;
    procedure TestRecommended;
    procedure TestSyntax;
    procedure TestInvalidPolicy;
    procedure TestSandbox;
    procedure TestBudget;
    procedure TestFCLForms;
  end;

procedure TLWPTLintE2E.Configure(const APolicy: string);
begin
  WriteTextFile(FManifest, '[package]'#10'name = "root"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10
    + '[workspaces]'#10'include = ["members/*"]'#10
    + '[compiler]'#10'default = "project"'#10'[compiler.profiles.project]'#10
    + 'driver = "fpc"'#10'command = "' + StringReplace(StringReplace(ExpandFileName(ParamStr(0)),
      '\', '\\', [rfReplaceAll]), '"', '\"', [rfReplaceAll]) + '"'#10
    + '[analysis]'#10'include = ["extra/**/*.pas"]'#10'exclude = ["src/Bad.pas"]'#10
    + APolicy);
end;

procedure TLWPTLintE2E.Workspace(const AName, AConfig: string);
var
  Dir: string;
begin
  Dir := FRoot + '/members/' + AName;
  WriteTextFile(Dir + '/' + ExtractFileName(FManifest),
    '[package]'#10'name = "' + AName + '"'#10'version = "1.0.0"'#10'units = ["src"]'#10 + AConfig);
  WriteTextFile(Dir + '/src/Child.pp', 'unit Child; interface implementation end.');
end;

procedure TLWPTLintE2E.BeforeEach;
begin
  FTool := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FRoot := CreateScratchRoot('lint') + '/project';
  FManifest := FRoot + '/' + FTool + '.toml';
  FRuleFile := FRoot + '/team.rules';
  FFile := FRoot + '/src/Demo.pas';
  WriteTextFile(FFile, 'program Demo; begin end.');
  WriteTextFile(FRuleFile, Names);
  Configure(TeamPolicy);
end;

function TLWPTLintE2E.Query(const AArgs: array of string; const ACode: Integer): string;
var
  Run: TLwptResult;
begin
  Run := RunLwpt(AArgs, FRoot, ['LINT_COMPILER_MARKER=' + FRoot + '/called',
    UpperCase(FTool) + '_FPC=' + ExpandFileName(ParamStr(0))]);
  if Run.ExitCode <> ACode then Fail(Run.Stderr + Run.Stdout);
  Expect<Boolean>(FileExists(FRoot + '/called')).ToBe(False);
  Result := Run.Stdout;
end;

procedure TLWPTLintE2E.Failure(const AReason: string);
var
  Doc: TJSONData;
  MessageText: string;
begin
  Doc := GetJSON(Query(['lint', '--json'], 1));
  try
    Expect<Integer>(Doc.GetPath('payload.findings').Count).ToBe(0);
    MessageText := Doc.GetPath('diagnostics[0]').AsString;
    if Pos(AReason, MessageText) = 0 then Fail('Expected ' + AReason + ', got ' + MessageText);
  finally
    Doc.Free;
  end;
end;

procedure TLWPTLintE2E.TestNoRules;
var
  Doc: TJSONData;
begin
  Configure('');
  WriteTextFile(FFile, 'no analysis necessary');
  Expect<Boolean>(Pos('0 rules run', Query(['lint'])) > 0).ToBe(True);
  Doc := GetJSON(Query(['lint', '--json']));
  try
    Expect<string>(Doc.GetPath('schema').AsString).ToBe(FTool + '.analysis');
    Expect<Integer>(Doc.GetPath('schemaVersion').AsInteger).ToBe(1);
    Expect<string>(Doc.GetPath('command.name').AsString).ToBe('lint');
    Expect<Integer>(Doc.GetPath('command.schemaVersion').AsInteger).ToBe(1);
    Expect<Integer>(Doc.GetPath('payload.rulesRun').AsInteger).ToBe(0);
    Expect<Integer>(Doc.GetPath('payload.findings').Count).ToBe(0);
  finally
    Doc.Free;
  end;
  Query(['lint', 'missing'], 1);
end;

procedure TLWPTLintE2E.TestSelection;
var
  Doc: TJSONData;
  Text: string;
begin
  WriteTextFile(FRoot + '/src/Bad.pas', 'excluded');
  WriteTextFile(FRoot + '/extra/nested/More.pas', 'program More; begin end.');
  WriteTextFile(FRoot + '/.' + FTool + '/modules/pkg/Toolkit.pas', 'protected');
  WriteTextFile(FRoot + '/outside.pas', 'not in the manifest');
  Text := Query(['lint', 'extra/', 'src/D?mo.pas', 'src/Demo.pas', 'extra/**/*.pas', '--json']);
  Expect<string>(Query(['lint', '--json', 'src/*.pas', 'extra'])).ToBe(Text);
  Expect<string>(Query(['lint', '--json'])).ToBe(Text);
  Doc := GetJSON(Text);
  try
    Expect<Integer>(Doc.GetPath('files').Count).ToBe(2);
    Expect<Integer>(Doc.GetPath('payload.findings').Count).ToBe(2);
    Expect<string>(Doc.GetPath('files[0]').AsString).ToBe('extra/nested/More.pas');
    Expect<string>(Doc.GetPath('files[1]').AsString).ToBe('src/Demo.pas');
  finally
    Doc.Free;
  end;
  Query(['lint', 'src', 'missing'], 1);
  Query(['lint', 'src/Bad.pas'], 1);
  Query(['lint', '../outside.pas'], 1);
  Query(['lint', 'outside.pas'], 1);
  Query(['lint', ExpandFileName(FFile)], 1);
  Query(['lint', '.' + FTool + '/modules/pkg/Toolkit.pas'], 1);
end;

procedure TLWPTLintE2E.TestWorkspaceInventory;
var
  Text: string;
begin
  Workspace('first', '');
  WriteTextFile(FRoot + '/members/first/src/vendor/Owned.pas', 'generated state');
  Configure(TeamPolicy + '[' + FTool + ']'#10'modules-dir = "members/first/src/vendor"'#10);
  Text := Query(['lint']);
  Expect<Boolean>(Pos('2 files, 2 findings', Text) > 0).ToBe(True);
  Query(['lint', 'members/first/src/vendor/Owned.pas'], 1);
  if not DirectoryExists(FRoot + '/members/FIRST') then
  begin
    Workspace('FIRST', '');
    WriteTextFile(FRoot + '/members/FIRST/' + ExtractFileName(FManifest),
      '[package]'#10'name = "upper"'#10'version = "1.0.0"'#10'units = ["src"]'#10);
    Text := Query(['lint']);
    Expect<Boolean>(Pos('members/first/src/Child.pp', Text) > 0).ToBe(True);
    Expect<Boolean>(Pos('members/FIRST/src/Child.pp', Text) > 0).ToBe(True);
  end;
end;

procedure TLWPTLintE2E.TestSourceAccess;
const
  Commands: array[0..2] of string = ('lint', 'health', 'duplication');
var
  Run: TLwptResult;
  Command: string;
begin
  WriteTextFile(FRoot + '/src/vendor/A.pas', 'generated state');
  Configure(TeamPolicy + '[' + FTool + ']'#10'modules-dir = "~/src/vendor"'#10);
  Run := RunLwpt(['lint'], FRoot, ['HOME=' + FRoot]);
  if Run.ExitCode <> 0 then Fail(Run.Stderr + Run.Stdout);
  Expect<Boolean>(Pos('1 file, 1 finding', Run.Stdout) > 0).ToBe(True);
  Run := RunLwpt(['lint', 'src/vendor/A.pas'], FRoot, ['HOME=' + FRoot]);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  if DirectoryExists(FRoot + '/src/VENDOR') then
  begin
    Configure(TeamPolicy + '[' + FTool + ']'#10'modules-dir = "src/VENDOR"'#10);
    Expect<Boolean>(Pos('1 file, 1 finding', Query(['lint'])) > 0).ToBe(True);
    Query(['lint', 'src/vendor/A.pas'], 1);
  end;
  WriteTextFile(FManifest, '[package]'#10'name = "root"'#10'version = "1.0.0"'#10
    + 'units = [''src\early'', ''lib'']'#10'[' + FTool + ']'#10'modules-dir = ''lib\vendor'''#10
    + TeamPolicy);
  WriteTextFile(FRoot + '/src/early/Winner.pas', 'unit Winner; interface implementation end.');
  WriteTextFile(FRoot + '/lib/vendor/A.pas', 'generated state');
  for Command in Commands do
  begin
    Run := RunLwpt([Command, '--json'], FRoot, []);
    if Run.ExitCode <> 0 then Fail(Run.Stderr + Run.Stdout);
    Expect<Boolean>(Pos('src/early/Winner.pas', Run.Stdout) > 0).ToBe(True);
    Expect<Integer>(Pos('lib/vendor/A.pas', Run.Stdout)).ToBe(0);
  end;
  Query(['lint', 'src/early/Winner.pas']);
  Query(['lint', 'lib/vendor/A.pas'], 1);
  {$IFDEF UNIX}
  if FpGetEUid <> 0 then
  begin
    Expect<Integer>(FpChmod(FRoot + '/src', 0)).ToBe(0);
    try
      Run := RunLwpt(['lint'], FRoot, ['HOME=' + FRoot]);
      Expect<Integer>(Run.ExitCode).ToBe(1);
      Expect<Boolean>(Pos('cannot scan source directory', Run.Stderr) > 0).ToBe(True);
      Expect<Integer>(Pos('0 rules run', Run.Stdout)).ToBe(0);
    finally
      FpChmod(FRoot + '/src', &755);
    end;
  end;
  {$ENDIF}
end;

procedure TLWPTLintE2E.TestSelectorEncoding;
var
  Text: string;
  {$IFDEF MSWINDOWS}
  Bytes: RawByteString;
  Stdout: string;
  Handle: THandle;
  WideName: UnicodeString;
  Written: DWORD;

  { Runs `lint --json` with a selector that no single code page need hold. }
  function LintWide(const ASelector: UnicodeString; out AStdout: string): Integer;
  var
    Child: TProcess;
    Line: RawByteString;
    Errors: string;
  begin
    Child := TProcess.Create(nil);
    try
      Child.CurrentDirectory := FRoot;
      Child.Options := [poUsePipes];
      Line := UTF8Encode('"' + UnicodeString(LwptBinaryPath)
        + '" lint --json "' + ASelector + '"');
      {$PUSH}
      {$WARN SYMBOL_DEPRECATED OFF}
      Child.CommandLine := Line;
      {$POP}
      ConfigureLwptChildEnvironment(Child, []);
      ExecuteOwnedChild(Child);
      Result := FinishChild(Child, AStdout, Errors, 30000, 'wide selector');
    finally
      Child.Free;
    end;
  end;

  {$ELSE}
  Doc: TJSONData;
  Run: TLwptResult;
  {$ENDIF}
begin
  WriteTextFile(FRoot + '/src/a.pas', 'unit A; interface implementation end.');
  Text := Query(['lint', 'src/?.pas']);
  Expect<Boolean>(Pos('src/a.pas', Text) > 0).ToBe(True);
  {$IFDEF MSWINDOWS}
  { A replacement question mark must never select the existing a.pas. }
  Expect<Integer>(LintWide(UnicodeString('src/') + WideChar($4F60) + '.pas',
    Stdout)).ToBe(1);
  Expect<Integer>(Pos('src/a.pas', Stdout)).ToBe(0);
  WideName := UnicodeString(FRoot) + '\src\caf' + WideChar($00E9) + WideChar($732B) + '.pas';
  Handle := CreateFileW(PWideChar(WideName), GENERIC_WRITE, 0, nil,
    CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0);
  if Handle = INVALID_HANDLE_VALUE then Fail('cannot create Unicode filename');
  try
    try
      Bytes := 'program Wide; begin end.';
      if not Windows.WriteFile(Handle, Bytes[1], Length(Bytes), Written, nil)
        or (Written <> Length(Bytes)) then Fail('cannot write Unicode filename');
    finally
      CloseHandle(Handle);
    end;
    Text := Query(['health', '--json']);
    Expect<Boolean>(Pos('src/caf'#$C3#$A9#$E7#$8C#$AB'.pas', Text) > 0).ToBe(True);
    Text := Query(['duplication', '--json']);
    Expect<Boolean>(Pos('src/caf'#$C3#$A9#$E7#$8C#$AB'.pas', Text) > 0).ToBe(True);
    Text := Query(['lint', '--json', 'src/caf*.pas']);
    Expect<Boolean>(Pos('"path":"src/caf'#$C3#$A9#$E7#$8C#$AB'.pas"', Text) > 0).ToBe(True);
    Expect<Boolean>(Pos('"message":"caf'#$C3#$A9#$E7#$8C#$AB'.pas"', Text) > 0).ToBe(True);
    { Selected by its own name, which holds a character that most Windows
      code pages lack. }
    Expect<Integer>(LintWide(UnicodeString('src/caf') + WideChar($00E9)
      + WideChar($732B) + '.pas', Stdout)).ToBe(0);
    Expect<Boolean>(Pos('"path":"src/caf'#$C3#$A9#$E7#$8C#$AB'.pas"', Stdout) > 0).ToBe(True);
  finally
    DeleteFileW(PWideChar(WideName));
  end;
  {$ELSE}
  WriteTextFile(FRoot + '/src/a\b.pas', 'program Flat; begin end.');
  try
    WriteTextFile(FRoot + '/src/a/b.pas', 'program Nested; begin end.');
    WriteTextFile(FRoot + '/src\Other.pas', 'outside the unit directory');
    WriteTextFile(FRuleFile, Header + 'rule Paths info; begin for f in files do '
      + 'for n in f.nodes do if n.kind = ''program'' then report(n, n.name) end; end.');
    Text := Query(['lint']);
    Expect<Boolean>(Pos('src/a\b.pas:1:9: info [Team.Paths] Flat', Text) > 0).ToBe(True);
    Expect<Boolean>(Pos('src/a/b.pas:1:9: info [Team.Paths] Nested', Text) > 0).ToBe(True);
    Query(['lint', 'src\Other.pas'], 1);
    WriteTextFile(FRoot + '/src/a\b.pas', 'program Flat; {$I Here.inc} begin end.');
    WriteTextFile(FRoot + '/src/Here.inc', 'const Local = 1;');
    WriteTextFile(FRoot + '/src/a/Here.inc', 'not Pascal');
    Text := Query(['lint', 'src/a\b.pas']);
    Expect<Boolean>(Pos('Flat', Text) > 0).ToBe(True);
    Expect<Integer>(Pos('Nested', Text)).ToBe(0);
    WriteTextFile(FRoot + '/src/\xff.pas', 'program Literal; begin end.');
    {$IFDEF LINUX}
    { APFS rejects an invalid UTF-8 directory entry before lint can read it. }
    WriteTextFile(FRoot + '/src/'#$FF'.pas', 'program Raw; begin end.');
    Failure('UTF-8 path (escaped bytes)');
    {$ENDIF}
    Text := Query(['lint', '--json', 'src/\xff.pas']);
    Expect<Boolean>(Pos('Literal', Text) > 0).ToBe(True);
    Text := Query(['lint', '--json', 'src/'#$FF'.pas'], 1);
    Expect<Integer>(Pos(#$FF, Text)).ToBe(0);
    Doc := GetJSON(Text);
    try
      Expect<Boolean>(Pos('UTF-8 path (escaped bytes): src/\xff.pas',
        Doc.GetPath('diagnostics[0]').AsString) > 0).ToBe(True);
    finally
      Doc.Free;
    end;
    WriteTextFile(FRoot + '/src/Line'#10'Break.pas', 'program Lines; begin end.');
    Text := Query(['lint', 'src/Line'#10'Break.pas']);
    Expect<Boolean>(Pos('src/Line Break.pas:1:9:', Text) > 0).ToBe(True);
    Text := Query(['lint', '--json', 'src/Line'#10'Break.pas']);
    Expect<Boolean>(Pos('src/Line\nBreak.pas', Text) > 0).ToBe(True);
    Run := RunLwpt(['lint', 'bad'#10'selector'], FRoot, []);
    Expect<Integer>(Run.ExitCode).ToBe(1);
    Expect<Boolean>(Pos('bad selector', Run.Stderr) > 0).ToBe(True);
  finally
    { The generic FPC directory iterator loses prefixes before backslashes. }
    FpUnlink(PChar(FRoot + '/src/a\b.pas'));
    FpUnlink(PChar(FRoot + '/src\Other.pas'));
    FpUnlink(PChar(FRoot + '/src/\xff.pas'));
    FpUnlink(PChar(FRoot + '/src/'#$FF'.pas'));
    FpUnlink(PChar(FRoot + '/src/Line'#10'Break.pas'));
  end;
  WriteTextFile(FRuleFile, Header + 'rule Bytes info; begin for f in files do '
    + 'report(f, ''bad'#$FF''') end; end.');
  Text := Query(['lint', '--json', 'src/Demo.pas']);
  Expect<Integer>(Pos(#$FF, Text)).ToBe(0);
  Doc := GetJSON(Text);
  try
    Expect<string>(Doc.GetPath('payload.findings[0].message').AsString).ToBe('bad\xff');
  finally
    Doc.Free;
  end;
  {$ENDIF}
end;

procedure TLWPTLintE2E.TestEscapedNames;
var
  I: Integer;
  Text: string;
begin
  Text := 'program Demo; {$mode delphi} var &Operator, &begin: Integer; begin '#10;
  for I := 1 to 220 do Text := Text + '&begin := 1;'#10;
  WriteTextFile(FFile, Text + '&Operator := &begin; end.');
  WriteTextFile(FRuleFile, Header + 'rule Names info; begin for f in files do '
    + 'for n in f.nodes do if n.kind = ''variable'' then report(n, n.name) end; end.');
  Text := Query(['lint']);
  Expect<Boolean>(Pos('[Team.Names] Operator', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('[Team.Names] begin', Text) > 0).ToBe(True);
  WriteTextFile(FFile, 'program Demo; {$mode delphi}'#10
    + 'type &Operator = Integer; _perator = Boolean;'#10
    + 'var Value: &Operator; Other: _perator;'#10
    + 'Conditional: {$IFDEF FPC}&Operator{$ELSE}Integer{$ENDIF};'#10
    + 'Genuine: {$IFDEF FPC}_perator{$ELSE}&Operator{$ENDIF};'#10
    + 'function Transform(Arg: &Operator): &Operator; begin Result := Arg end;'#10
    + 'begin end.');
  WriteTextFile(FRuleFile, Header + 'rule Types info; begin for f in files do '
    + 'for n in f.nodes do if n.typeName <> '''' then report(n, n.name + ''='' + n.typeName) end; end.');
  Text := Query(['lint']);
  if (Pos('Value=Operator', Text) = 0) or (Pos('Other=_perator', Text) = 0)
    or (Pos('Conditional=Operator', Text) = 0) or (Pos('Genuine=_perator', Text) = 0)
    or (Pos('Transform=Operator', Text) = 0) or (Pos('Arg=Operator', Text) = 0) then Fail(Text);
  Text := 'program Demo; begin '#10;
  for I := 1 to 220 do Text := Text + '{$ifdef UNIX} begin {$else} begin {$endif} end;'#10;
  WriteTextFile(FFile, Text + 'end.');
  Query(['lint']);
end;

{ FPC compiles each of these words as such a name in Delphi mode. In ObjFPC
  mode it reads some of them as a modifier of the variable before, or
  reserves them; lint accepts the names in both. }
procedure TLWPTLintE2E.TestModifierNames;
const
  Words: array[0..19] of string = ('Absolute', 'ConstRef', 'CVar', 'Default',
    'Export', 'External', 'Far', 'Forward', 'Generic', 'Index', 'Inline', 'Message',
    'Name', 'Near', 'On', 'Operator', 'Read', 'Specialize', 'Virtual', 'WeakExternal');
  Modes: array[0..1] of string = ('delphi', 'objfpc');
  Declared = 'program Demo; {$mode MODE}'#10
    + 'type TBox = class First: Integer; @: Integer; end;'#10
    + 'TCall = class procedure @(const First, @: Integer); end;'#10
    + 'procedure TCall.@(const First, @: Integer);'#10
    + 'begin if @ > First then WriteLn(@, First) end;'#10
    + 'var Box: TBox; @: Integer; Last: Integer;'#10
    + 'begin Last := 1; @ := Last; Box.@ := @; @ := -@ end.';
  Typed = 'program Demo; {$mode MODE}'#10
    + 'type @ = Integer; var Item: @; Other: {$ifdef FPC}@{$else}Byte{$endif};'#10
    + 'function Next(Value: @): @; begin Result := @(Value) end;'#10
    + 'begin end.';
var
  Mode, Text, Word: string;

  function Source(const ATemplate: string): string;
  begin
    Result := StringReplace(StringReplace(ATemplate, 'MODE', Mode, []),
      '@', Word, [rfReplaceAll]);
  end;

  procedure ExpectFindings(const AExpected: string);
  var
    Finding: string;
  begin
    Text := Query(['lint']);
    for Finding in AExpected.Split([';']) do
      if Pos('[Team.Names] ' + Source(Finding) + ' (root)', Text) = 0 then
        Fail(Word + ': missing ' + Source(Finding) + #10 + Text);
  end;

begin
  for Mode in Modes do for Word in Words do
  begin
    WriteTextFile(FFile, Source(Declared));
    WriteTextFile(FRuleFile, Header + 'rule Names info; begin for f in files do '
      + 'for n in f.nodes do if n.category = ''declaration'' then '
      + 'report(n, n.kind + '' '' + n.name + '' at '' + intToStr(n.line)) end; end.');
    ExpectFindings('variable @ at 2;procedure @ at 3;parameter @ at 3;'
      + 'procedure TCall.@ at 4;parameter @ at 4;variable @ at 6');
    WriteTextFile(FFile, Source(Typed));
    WriteTextFile(FRuleFile, Header + 'rule Names info; begin for f in files do '
      + 'for n in f.nodes do if n.typeName <> '''' then '
      + 'report(n, n.name + ''='' + n.typeName) end; end.');
    ExpectFindings('Item=@;Other=@;Value=@;Next=@');
  end;
end;

{ The same words keep their meaning as syntax, beside names spelled alike. }
procedure TLWPTLintE2E.TestModifierSyntax;
const
  Findings: array[0..5] of string = ('Value=Integer', 'Constref=Integer',
    'Text=ShortString', 'Absolute=Integer', 'On=Integer', 'operator');
var
  Finding, Text: string;
begin
  WriteTextFile(FFile, 'program Demo; {$mode objfpc}'#10
    + 'type generic TBox<T> = class Value: T; end; TBytes = specialize TBox<Byte>;'#10
    + '  TPair = record Left, Right: Integer; end;'#10
    + '  TOwner = class private Absolute: Integer;'#10
    + '    public property Item: Integer read Absolute write Absolute; end;'#10
    + 'operator := (A: Integer) Pair: TPair; begin Pair.Left := A end;'#10
    + 'operator = (A, B: TPair) Same: Boolean; begin Same := A.Left = B.Left end;'#10
    + 'procedure Plain({$ifdef FPC}constref{$else}const{$endif} Value: Integer;'#10
    + '  constref Constref, Other: Integer); stdcall; inline;'#10
    + 'var Short: string[8]; Text: ShortString absolute Short;'#10
    + '  Bytes: array[0..3] of Byte; Absolute: Integer absolute Bytes; On: Integer;'#10
    + 'begin'#10
    + '  try On := Absolute except on On: TObject do WriteLn(Text); on TObject do ; end;'#10
    + 'end;'#10
    + 'begin end.');
  WriteTextFile(FRuleFile, Header + 'rule Syntax info; begin for f in files do '
    + 'for n in f.nodes do begin if n.typeName <> '''' then '
    + 'report(n, n.name + ''='' + n.typeName); '
    + 'if n.kind = ''operator'' then report(n, ''operator'') end end; end.');
  Text := Query(['lint']);
  for Finding in Findings do
    if Pos('[Team.Syntax] ' + Finding + ' (root)', Text) = 0 then
      Fail('missing ' + Finding + #10 + Text);
  { A real error keeps its position and the original spelling. }
  WriteTextFile(FFile, 'program Demo;'#10'procedure Show(Absolute Integer);'#10
    + 'begin end;'#10'begin end.');
  Failure('src/Demo.pas:2:25: cannot construct Pascal AST');
  WriteTextFile(FFile, 'program Demo;'#10'begin'#10'  WriteLn(1) Inline;'#10'end.');
  Failure('src/Demo.pas:3:14: cannot construct Pascal AST');
  Failure('Identifier Inline');
end;

{ Each program compiles with FPC and uses one form that tells syntax from a
  name, in Delphi mode unless it names another. "|" separates the program from the "name=type" of a declaration. }
procedure TLWPTLintE2E.TestModifierContexts;
const
  Programs: array[0..33] of string = (
    'var B: Byte; A: ''a''..''z'' absolute B; begin end.|A=',
    'var B: Byte; A: 0..9 absolute B; begin end.|A=',
    'type TA<T> = class end; TB<T> = class end; var B: Pointer;'
      + ' A: TA<TB<Byte>> absolute B; C: TA<Byte> absolute B; begin end.|B=Pointer',
    'var B: Byte; A: set of (One, Two) absolute B; begin end.|B=Byte',
    'var B: Byte; A: record C: Byte end absolute B; begin end.|C=Byte',
    'var B: string; A: string absolute B; F: file; G: file absolute F; begin end.|A=string',
    'var B: Byte; A: {$ifdef FPC}Byte{$else}#0..#9{$endif} absolute B; begin end.|A=Byte',
    'var B: Byte; A: {$ifndef FPC}#0..#9{$else}Byte{$endif} absolute B; begin end.|A=Byte',
    'var absolute: Byte; A: Byte absolute absolute; begin end.|A=Byte',
    'type absolute = Byte; var B: Byte; A: absolute absolute B; begin end.|A=absolute',
    'type T = class private index, stored, default: Integer; absolute: Integer;'
      + ' function on: Boolean; public property A: Integer read absolute write absolute'
      + ' stored on; end; function T.on: Boolean; begin Result := absolute > 0 end;'
      + ' begin end.|absolute=Integer',
    'type I = interface end; T = class(TInterfacedObject, I) private inline: I;'
      + ' property A: I read inline implements I; end; begin end.|A=I',
    'function A: Integer; inline; begin A := 1 end; begin end.|A=Integer',
    'procedure A; overload; inline; begin end; procedure A(B: Byte); overload; inline;'
      + ' begin end; begin end.|B=Byte',
    '{$mode objfpc} operator + (A, B: TObject) C: Boolean; inline;'
      + ' begin C := A <> B end; begin end.|A=TObject',
    'procedure inline; begin end; var A: Byte; begin inline; A := 1; inline end.|A=Byte',
    'type T = record A: Byte; class operator Implicit(B: Byte): T; end;'
      + ' class operator T.Implicit(B: Byte): T; begin Result.A := B end; begin end.|B=Byte',
    '{$mode objfpc} type T = record A: Byte; end; operator + (B, C: T) D: T; begin D.A := B.A + C.A end;'
      + ' operator := (E: Byte) F: T; begin F.A := E end; begin end.|E=Byte',
    'var operator: Byte; A: Byte; begin operator := (A); A := operator end.|operator=Byte',
    '{$mode objfpc} type generic TA<T> = class end; TB = specialize TA<Byte>;'
      + ' generic procedure P<T>(A: T); begin end; generic function F<T>(B: T): T;'
      + ' begin Result := B end; begin end.|B=T',
    '{$mode objfpc} var A: Byte; cvar; B: Byte; external; C: Byte; public; D: Byte;'
      + ' begin end.|D=Byte',
    'var cvar, external, far, A: Byte; public, export, weakexternal: Byte;'
      + ' begin end.|A=Byte',
    'procedure A; far; begin end; procedure B(constref constref: Byte); begin end;'
      + ' begin end.|constref=Byte',
    'type T = class &absolute: Byte; end; var &inline: T; A: Byte;'
      + ' begin A := &inline.&absolute end.|absolute=Byte',
    'procedure A; {$I inline.inc} begin end; var B: Byte; C: Byte {$I absolute.inc};'
      + ' begin end.|C=Byte',
    'procedure A({$I constref.inc} B: Byte); begin end; begin end.|B=Byte',
    'var {$I constref.inc}: Byte; begin {$I constref.inc} := 1 end.|ConstRef=Byte',
    '{$I names.inc} constref: Byte; begin constref := on end.|constref=Byte',
    'var on: Byte; begin try on := 1 except on E: TObject do ; else on := 2 end end.|on=Byte',
    '{$mode objfpc} type generic TA<T> = class class function F: Byte; end; var A: Byte;'
      + ' begin A := Demo.specialize TA<Byte>.F end.|A=Byte',
    '{$mode objfpc} type T = class Operator: Integer; end; begin end.|Operator=Integer',
    'type T = class private Operator: Integer; public property A: Integer read Operator'
      + ' write Operator; end; begin end.|A=Integer',
    'type T = class private F: record Generic, On, Operator, Specialize, ConstRef: Byte; end;'
      + ' public property A: Byte read F.Operator write F.Operator; property B: Byte read F.Generic'
      + ' write F.On; property C: Byte read F.Specialize write F.ConstRef; end;'
      + ' begin end.|C=Byte',
    'type TBox<T> = class function On: Byte; end; function TBox<T>.On: Byte;'
      + ' begin Result := 1 end; begin end.|TBox.On=Byte');
var
  Entry, Text: string;
  Parts: TStringArray;

  { Lint refuses a selected include file that no program reads. }
  procedure Fragment(const AName, ABytes: string);
  begin
    if Pos(AName, Parts[0]) <> 0 then WriteTextFile(FRoot + '/src/' + AName, ABytes)
    else SysUtils.DeleteFile(FRoot + '/src/' + AName);
  end;

begin
  WriteTextFile(FRuleFile, Header + 'rule Types info; begin for f in files do '
    + 'for n in f.nodes do if n.category = ''declaration'' then '
    + 'report(n, n.name + ''='' + n.typeName + ''.'') end; end.');
  for Entry in Programs do
  begin
    Parts := Entry.Split(['|']);
    if Pos('{$mode', Parts[0]) <> 1 then Parts[0] := '{$mode delphi} ' + Parts[0];
    WriteTextFile(FFile, 'program Demo; ' + Parts[0]);
    Fragment('inline.inc', 'inline;');
    Fragment('absolute.inc', 'absolute B');
    Fragment('constref.inc', 'ConstRef');
    Fragment('names.inc', 'var on: Byte;');
    Text := Query(['lint']);
    if Pos('[Team.Types] ' + Parts[1] + '. (root)', Text) = 0 then
      Fail('missing ' + Parts[1] + ' in ' + Parts[0] + #10 + Text);
  end;
  { Dotted names, and one fragment read after two spellings of a name. }
  WriteTextFile(FRoot + '/src/semicolon.inc', ';');
  WriteTextFile(FFile, 'program On.Demo; {$mode delphi} var On: Byte; A: Absolute.On;'
    + ' begin A := on {$I semicolon.inc} A := On {$I semicolon.inc} end.');
  { No node shows the name that the parser read in its place. }
  WriteTextFile(FRuleFile, Header + 'rule Types info; begin for f in files do '
    + 'for n in f.nodes do report(n, n.name + ''='' + n.typeName + ''.'') end; end.');
  Text := Query(['lint']);
  if (Pos('Team.Types', Text) = 0) or (Pos('_', Text) <> 0) then Fail(Text);
  WriteTextFile(FRuleFile, Header + 'rule Types info; begin for f in files do '
    + 'for n in f.nodes do if (n.category = ''module'') or (n.typeName <> '''') then '
    + 'report(n, n.name + ''='' + n.typeName + ''.'') end; end.');
  Text := Query(['lint']);
  if (Pos('[Team.Types] On.Demo=. (root)', Text) = 0)
    or (Pos('[Team.Types] A=Absolute.On. (root)', Text) = 0) then Fail(Text);
  SysUtils.DeleteFile(FRoot + '/src/semicolon.inc');
  { A repeated name is reported with its own spelling. }
  WriteTextFile(FFile, 'program Demo; uses On, On; begin end.');
  Failure('Duplicate identifier "On"');
end;

{ Forms that the syntax parser of an older FPC refuses. "|" separates the
  program from the position and name of a declaration after the form. }
procedure TLWPTLintE2E.TestParserGaps;
const
  Programs: array[0..23] of string = (
    'procedure A; noinline; begin end; var B: Byte; begin end.|1:53 B=Byte',
    'procedure A noinline; begin end; var B: Byte; begin end.|1:52 B=Byte',
    'procedure A; stdcall; noinline; begin end; var B: Byte; begin end.|1:62 B=Byte',
    'procedure A; cppdecl; interrupt; iocheck; begin end; var B: Byte; begin end.|1:72'
      + ' B=Byte',
    'procedure A; rtlproc; begin end; procedure C; softfloat; begin end; var B: Byte;'
      + ' begin end.|1:87 B=Byte',
    'procedure A; procedure C; local; begin end; var B: Byte; begin end; begin'
      + ' end.|1:63 B=Byte',
    'procedure A(out Local; constref Near; out Inline; C: Byte); begin end; var B:'
      + ' Byte; begin end.|1:90 B=Byte',
    'type T = class constructor Create; noinline; destructor Done; winapi; end;'
      + ' constructor T.Create; noinline; begin end; destructor T.Done; near;'
      + ' begin end; var B: Byte; begin end.|1:173 B=Byte',
    'procedure A(C: Byte) cdecl noinline; begin end; var B: Byte; begin end.|1:67 B=Byte',
    'function A: Byte; noinline; forward; function A: Byte; begin A := 1 end; var B: Byte;'
      + ' begin end.|1:92 B=Byte',
    'procedure A; assembler; {$ifdef FPC} nostackframe; {$endif} asm end; var B: Byte;'
      + ' begin end.|1:88 B=Byte',
    'procedure A; nostackframe; assembler; noinline; asm end; var B: Byte;'
      + ' begin end.|1:76 B=Byte',
    'procedure A; procedure C; noinline; begin end; var B: Byte; begin end;'
      + ' begin end.|1:66 B=Byte',
    'type T = class procedure A; virtual; noinline; public B: Byte; end;'
      + ' procedure T.A; begin end; begin end.|1:69 B=Byte',
    'procedure A; near; begin end; procedure C; winapi; begin end; var B: Byte;'
      + ' begin end.|1:81 B=Byte',
    'type noinline = Byte; var nostackframe: noinline; begin nostackframe := 1 end.'
      + '|1:41 nostackframe=noinline',
    'procedure noinline; begin end; procedure near; external; var B: Byte;'
      + ' begin noinline; near; noinline end.|1:76 B=Byte',
    'type T = class private near: Byte; procedure A; public property B: Byte read near;'
      + ' end; procedure T.A; begin near := 1 end; begin end.|1:79 B=Byte',
    'const near = 1; type T = class procedure A(var B: Byte); message near; end;'
      + ' procedure T.A(var B: Byte); begin end; begin end.|1:62 B=Byte',
    'var A: procedure = nil; B: Byte; begin end.|1:39 B=Byte',
    'var A:procedure=nil; B: Byte; begin end.|1:36 B=Byte',
    'const A: procedure { empty } = nil; var B: Byte; begin end.|1:55 B=Byte',
    'procedure C; const A: {$ifdef FPC} procedure {$endif} = nil; var B: Byte; begin end;'
      + ' begin end.|1:80 B=Byte',
    'var A: procedure; cdecl = nil; B: Byte; begin end.|1:46 B=Byte');
var
  Entry, Text: string;
  Parts: TStringArray;
begin
  WriteTextFile(FRuleFile, Header + 'rule Types info; begin for f in files do '
    + 'for n in f.nodes do if n.category = ''declaration'' then '
    + 'report(n, n.name + ''='' + n.typeName + ''.'') end; end.');
  for Entry in Programs do
  begin
    Parts := Entry.Split(['|']);
    WriteTextFile(FFile, 'program Demo; ' + Parts[0]);
    Text := Query(['lint']);
    if Pos('src/Demo.pas:' + Parts[1].Replace(' ', ': info [Team.Types] ') + '. (root)', Text) = 0 then
      Fail('missing ' + Parts[1] + ' in ' + Parts[0] + #10 + Text);
  end;
  { An initialization section can call a routine with such a name. }
  WriteTextFile(FFile, 'unit Demo; interface procedure Near; implementation'
    + ' procedure Near; external; initialization Near; end.');
  WriteTextFile(FRuleFile, Header + 'rule Calls info; begin for f in files do '
    + 'begin for n in f.nodes do if (n.category = ''expression'') '
    + 'and (n.name = ''Near'') then report(n, n.name); for t in f.tokens do '
    + 'if t.text = ''noinline'' then report(t, t.text) end end; end.');
  Text := Query(['lint']);
  Expect<Boolean>(Pos('src/Demo.pas:1:94: info [Team.Calls] Near', Text) > 0).ToBe(True);
  { So can a block behind a variable that has the name "Operator". }
  WriteTextFile(FFile, '{$mode delphi} program Demo; var Operator: Integer;'
    + ' procedure Near; begin end; begin Operator := 1; Near; end.');
  Text := Query(['lint']);
  Expect<Boolean>(Pos('src/Demo.pas:1:101: info [Team.Calls] Near', Text) > 0).ToBe(True);
  { Rules see the directive as it is written. }
  WriteTextFile(FFile, 'program Demo; procedure A; noinline; begin end; begin end.');
  Text := Query(['lint']);
  Expect<Boolean>(Pos('src/Demo.pas:1:28: info [Team.Calls] noinline', Text) > 0).ToBe(True);
end;

procedure TLWPTLintE2E.TestPolicy;
var
  Doc: TJSONData;
  Findings: TJSONData;
begin
  Workspace('added', '[lint]'#10'rulesets = ["local.rules"]'#10
    + '[lint.severity]'#10'"Team.Names" = "error"'#10);
  WriteTextFile(FRoot + '/members/added/local.rules',
    'ruleset Extra version 1 ast 1; rule Child info; begin for f in files do '
    + 'if f.workspace then report(f, f.localPath + '' of '' + intToStr(length(files))) end; end.');
  Workspace('inherited', '');
  Workspace('off', '[lint.severity]'#10'"Team.Names" = "off"'#10);
  Workspace('optout', '[lint]'#10'inherit = false'#10);
  Doc := GetJSON(Query(['lint', '--json'], 1));
  try
    Findings := Doc.GetPath('payload.findings');
    Expect<Integer>(Doc.GetPath('payload.rulesRun').AsInteger).ToBe(2);
    Expect<Integer>(Findings.Count).ToBe(4);
    Expect<string>(Findings.Items[0].GetPath('ruleset').AsString).ToBe('Extra');
    Expect<string>(Findings.Items[0].GetPath('severity').AsString).ToBe('info');
    Expect<string>(Findings.Items[0].GetPath('message').AsString).ToBe('src/Child.pp of 5');
    Expect<string>(Findings.Items[1].GetPath('severity').AsString).ToBe('error');
    Expect<string>(Findings.Items[1].GetPath('project').AsString).ToBe('added');
    Expect<string>(Findings.Items[2].GetPath('project').AsString).ToBe('inherited');
    Expect<string>(Findings.Items[3].GetPath('severity').AsString).ToBe('warning');
  finally
    Doc.Free;
  end;
  Expect<Boolean>(Pos('0 rules run', Query(['lint', 'members/off', 'members/optout'])) > 0).ToBe(True);
  Expect<Boolean>(Pos('Team.Names', Query(['lint', 'members/inherited'])) > 0).ToBe(True);
  Configure(TeamPolicy + '[lint.severity]'#10'"Team.Names" = "off"'#10);
  Expect<Boolean>(Pos('0 rules run', Query(['lint', 'src'])) > 0).ToBe(True);
  Expect<Boolean>(Pos('error [Team.Names]', Query(['lint', 'members/added'], 1)) > 0).ToBe(True);
end;

procedure TLWPTLintE2E.TestAST;
var
  Doc, Findings: TJSONData;
  Text: string;
begin
  WriteTextFile(FFile, 'program Demo;'#10
    + 'type TBox = class public Value: Integer; end;'#10
    + 'function Odd(A: Integer): Boolean;'#10
    + 'begin if A = 1 then Result := True else Result := False end;'#10
    + 'begin end.');
  WriteTextFile(FRuleFile, Header + 'rule Structure error;'#10
    + 'begin for f in files do for n in f.nodes do begin '
    + 'if (n.kind = ''variable'') and (n.parent.kind = ''class'') then '
    + 'report(n, n.parent.name + ''.'' + n.name + '': '' + n.typeName); '
    + 'if (n.kind = ''function'') and (n.typeName = ''Boolean'') then report(n, n.name); '
    + 'if n.kind = ''if'' then for c in n.children do '
    + 'if (c.category = ''expression'') and (c.kind = ''binary'') then '
    + 'report(c, c.parent.kind + '' '' + c.text) end end; end.');
  Text := Query(['lint', '--json'], 1);
  Expect<string>(Query(['lint', '--json'], 1)).ToBe(Text);
  Doc := GetJSON(Text);
  try
    Findings := Doc.GetPath('payload.findings');
    if Findings.Count <> 3 then Fail(Text);
    Expect<string>(Findings.Items[0].GetPath('message').AsString).ToBe('TBox.Value: Integer');
    Expect<string>(Findings.Items[1].GetPath('path').AsString).ToBe('src/Demo.pas');
    Expect<string>(Findings.Items[1].GetPath('message').AsString).ToBe('Odd');
    Expect<Integer>(Findings.Items[1].GetPath('line').AsInteger).ToBe(3);
    Expect<Integer>(Findings.Items[1].GetPath('column').AsInteger).ToBe(10);
    Expect<string>(Findings.Items[2].GetPath('message').AsString).ToBe('if =');
  finally
    Doc.Free;
  end;
  Expect<Boolean>(Pos('src/Demo.pas:3:10: error [Team.Structure] Odd (root)',
    Query(['lint'], 1)) > 0).ToBe(True);
end;

procedure TLWPTLintE2E.TestDirectives;
var
  Text: string;
begin
  WriteTextFile(FFile, 'program Demo;'#10'{$IFDEF NEVER}'#10'{$R assets.res}'#10'{$ENDIF}'#10
    + 'const'#10'{$I Values.inc}'#10'begin end.');
  WriteTextFile(FRoot + '/src/Values.inc', '  Answer = 42;');
  WriteTextFile(FRuleFile, Header + 'rule Sources info; begin for f in files do begin '
    + 'for d in f.directives do if (d.name = ''r'') and d.previous.exists then report(d, d.text); '
    + 'for t in f.tokens do if (t.text = ''Demo'') and (t.next.text = '';'') then report(t, t.kind); '
    + 'for n in f.nodes do if n.kind = ''constant'' then report(n, n.name) end end; end.');
  Text := Query(['lint']);
  Expect<Boolean>(Pos('src/Demo.pas:1:9: info [Team.Sources] identifier', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('src/Demo.pas:3:1: info [Team.Sources] {$R assets.res}', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('src/Values.inc:1:3: info [Team.Sources] Answer', Text) > 0).ToBe(True);
  { An include can also sit in a directory that only -Fi names. }
  ForceDirectories(FRoot + '/src/shared');
  Expect<Boolean>(RenameFile(FRoot + '/src/Values.inc', FRoot + '/src/shared/Values.inc')).ToBe(True);
  WriteTextFile(FRoot + '/' + FTool + '.cfg', '-Fisrc/shared'#10);
  Expect<Boolean>(Pos('src/shared/Values.inc:1:3: info [Team.Sources] Answer', Query(['lint'])) > 0)
    .ToBe(True);
  Expect<Boolean>(RenameFile(FRoot + '/src/shared/Values.inc', FRoot + '/src/Values.inc')).ToBe(True);
  Text := Query(['lint', 'src/Demo.pas']);
  Expect<Boolean>(Pos('src/Values.inc', Text) = 0).ToBe(True);
  Expect<Boolean>(Pos('1 rule run, 1 file, 2 findings', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('cannot parse an include fragment alone',
    Query(['lint', 'src/Values.inc', '--json'], 1)) > 0).ToBe(True);
  { The compiler options can also end comments without nesting. }
  WriteTextFile(FRoot + '/' + FTool + '.cfg', '-Mdelphi'#10);
  Expect<Boolean>(DeleteFile(FRoot + '/src/Values.inc')).ToBe(True);
  WriteTextFile(FFile, 'program Demo;'#10'{ one { two }'#10'begin end.');
  Expect<Boolean>(Pos('src/Demo.pas:1:9: info [Team.Sources] identifier', Query(['lint'])) > 0)
    .ToBe(True);
end;

{ Only some builds read these fragments. Their tokens belong to the run like
  the rest of an inactive branch. }
procedure TLWPTLintE2E.TestInactiveInclude;
const
  Fragment = 'cannot parse an include fragment alone';
var
  Text: string;
begin
  WriteTextFile(FFile, 'program Demo;'#10'{$IFDEF NEVER}'#10'{$I ''Table.inc''}'#10'{$ENDIF}'#10
    + 'begin end.');
  WriteTextFile(FRoot + '/src/Table.inc', 'const Table = 1;'#10'{$INCLUDE Rest.inc}'#10);
  WriteTextFile(FRoot + '/src/Rest.inc', 'Rest = 2;'#10);
  WriteTextFile(FRuleFile, Header + 'rule Sources info; begin for f in files do begin '
    + 'for t in f.tokens do if t.kind = ''number'' then report(t, t.text); '
    + 'for n in f.nodes do if n.kind = ''constant'' then report(n, n.name) end end; end.');
  Text := Query(['lint']);
  Expect<Boolean>(Pos('src/Table.inc:1:15: info [Team.Sources] 1 ', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('src/Rest.inc:1:8: info [Team.Sources] 2 ', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('3 files, 2 findings', Text) > 0).ToBe(True);
  { The fragment between them does not have to be selected. }
  Expect<Boolean>(Pos('src/Rest.inc:1:8: info [Team.Sources] 2 ',
    Query(['lint', 'src/Demo.pas', 'src/Rest.inc'])) > 0).ToBe(True);
  { Without the module there is no such branch. }
  Expect<Boolean>(Pos('src/Table.inc: ' + Fragment, Query(['lint', 'src/Table.inc', '--json'], 1)) > 0)
    .ToBe(True);
  { Fragments that only name each other have no module. }
  WriteTextFile(FFile, 'program Demo;'#10'begin end.');
  Failure('src/Rest.inc: ' + Fragment);
  WriteTextFile(FRoot + '/src/Rest.inc', '{$IFDEF NEVER}{$I Table.inc}{$ENDIF}Rest = 2;'#10);
  Failure('src/Rest.inc: ' + Fragment);
  { One without code needs no module, and is none for the other. }
  WriteTextFile(FRoot + '/src/Rest.inc', '{$I Table.inc}'#10);
  WriteTextFile(FRoot + '/src/Table.inc', 'const Table = 1;'#10);
  Failure('src/Table.inc: ' + Fragment);
end;

{ Every form that FPC compiles. An active one gives nodes, an inactive one
  gives its fragment a module. }
procedure TLWPTLintE2E.TestIncludeForms;
const
  Blanks: array[0..3] of string = (' ', '  ', #9' ', #10'    ');
  Forms: array[0..8] of string = ('{$I values.inc}', '{$I''values.inc''}', '{$I'#9'values.inc}',
    '{$INCLUDE'#10'values.inc}', '{$I "values.inc"}', '{$I values.inc note}', '{$I values}', '{$I Values.INC}',
    '(*$i ''values.inc'' note*)');
var
  Form, Blank, Text: string;
begin
  WriteTextFile(FRoot + '/src/values.inc', '  Answer = 42;');
  WriteTextFile(FRuleFile, Header + 'rule Sources info; begin for f in files do '
    + 'for n in f.nodes do if n.kind = ''constant'' then report(n, n.name) end; end.');
  for Form in Forms do
  begin
    WriteTextFile(FFile, 'program Demo; const Other = 1; ' + Form + ' begin end.');
    Expect<Boolean>(Pos('src/values.inc:1:3: info [Team.Sources] Answer', Query(['lint'])) > 0)
      .ToBe(True);
    WriteTextFile(FFile, 'program Demo; {$IFDEF'#9'NEVER}' + Form + '{$ENDIF} begin end.');
    Expect<Boolean>(Pos('2 files, 0 findings', Query(['lint'])) > 0).ToBe(True);
  end;
  { FPC skips all blanks in front of the symbol. }
  for Blank in Blanks do
  begin
    WriteTextFile(FFile, 'program Demo; const Other = 1; {$IFDEF' + Blank
      + 'FPC}{$I values.inc}{$ENDIF} {$IFNDEF' + Blank + 'FPC} Never = 2; {$ENDIF} begin end.');
    Text := Query(['lint']);
    Expect<Boolean>(Pos('src/values.inc:1:3: info [Team.Sources] Answer', Text) > 0).ToBe(True);
    Expect<Boolean>(Pos('Never', Text) > 0).ToBe(False);
  end;
  { FPC takes this for a comment. }
  WriteTextFile(FFile, 'program Demo; const Other = 1; {$ I values.inc} begin end.');
  Failure('cannot parse an include fragment alone');
end;

procedure TLWPTLintE2E.TestAggregate;
var
  Text: string;
begin
  Workspace('member', '');
  WriteTextFile(FRuleFile, Header + 'rule Count info; var total: integer; begin '
    + 'for f in files do for n in f.nodes do if n.category = ''module'' then total := total + 1; '
    + 'for f in files do if not f.workspace then report(f, intToStr(total) + '' modules'') end; end.');
  Text := Query(['lint']);
  Expect<Boolean>(Pos('2 modules', Text) > 0).ToBe(True);
  Expect<string>(Query(['lint'])).ToBe(Text);
  Expect<Boolean>(Pos('1 modules', Query(['lint', 'src'])) > 0).ToBe(True);
  WriteTextFile(FRuleFile, Names);
  Expect<Boolean>(Pos('[Team.Names] Demo.pas', Query(['lint'])) > 0).ToBe(True);
end;

procedure TLWPTLintE2E.TestRecommended;
var
  Doc: TJSONData;
begin
  Configure('[lint]'#10'rulesets = ["builtin:recommended"]'#10);
  WriteTextFile(FFile, 'program Demo;'#10'uses SysUtils;'#10'begin'#10
    + '  DeleteFile(''one'');'#10'  SysUtils.DeleteFile(''two'');'#10
    + '  WriteLn(''DeleteFile'');'#10'end.');
  Doc := GetJSON(Query(['lint', '--json']));
  try
    Expect<Integer>(Doc.GetPath('payload.findings').Count).ToBe(1);
    Expect<string>(Doc.GetPath('payload.findings[0].ruleset').AsString).ToBe('Recommended');
    Expect<string>(Doc.GetPath('payload.findings[0].rule').AsString).ToBe('QualifyDeleteFile');
    Expect<Integer>(Doc.GetPath('payload.findings[0].line').AsInteger).ToBe(4);
    Expect<Integer>(Doc.GetPath('payload.findings[0].column').AsInteger).ToBe(3);
  finally
    Doc.Free;
  end;
end;

procedure TLWPTLintE2E.TestSyntax;
begin
  WriteTextFile(FFile, 'program Demo; begin if then end.');
  Failure('cannot construct Pascal AST');
  WriteTextFile(FFile, 'program Demo; begin end. garbage');
  Failure('unexpected input after module');
  WriteTextFile(FFile, 'program Demo; {$I Missing.inc} begin end.');
  Failure('in-scope .inc');
  WriteTextFile(FFile, 'program Demo; begin if ' + StringOfChar('(', 400) + 'then end.');
  Failure('syntax depth');
  WriteTextFile(FFile, 'program Demo; {$I Cycle.inc} begin end.');
  WriteTextFile(FRoot + '/src/Cycle.inc', '{$I Cycle.inc}');
  Query(['lint'], 1);
end;

procedure TLWPTLintE2E.TestInvalidPolicy;
begin
  Configure('[lint]'#10'rulesets = [false]'#10);
  Query(['lint'], 1);
  Configure('[lint]'#10'inherit = "false"'#10);
  Query(['lint'], 1);
  Configure(TeamPolicy + '[lint.severity]'#10'"Team.Names" = "fatal"'#10);
  Query(['lint'], 1);
  Configure(TeamPolicy + '[lint.severity]'#10'"Team.Missing" = "off"'#10);
  Failure('unknown rule');
  Configure('[lint]'#10'rulesets = ["team.rules", "team.rules"]'#10);
  Failure('duplicate ruleset');
  Configure(TeamPolicy);
  WriteTextFile(FRuleFile, 'ruleset Team version 2 ast 1; end.');
  Failure('language version');
  WriteTextFile(FRuleFile, 'ruleset Team version 1 ast 2; end.');
  Failure('AST version');
  WriteTextFile(FRuleFile, Header + 'rule Test warning; begin if true end; end.');
  Failure('expected "then"');
end;

procedure TLWPTLintE2E.TestSandbox;
var
  Original: string;
begin
  Original := ReadBinaryFile(FFile);
  WriteTextFile(FRuleFile, Header + 'rule Write error; begin '
    + 'WriteLn(''owned'') end; end.');
  Failure('unknown statement');
  WriteTextFile(FRuleFile, Header + 'rule Run error; begin if false then '
    + 'ShellExecute(''compiler'') end; end.');
  Failure('unknown statement');
  Configure('[lint]'#10'rulesets = ["https://example.invalid/rules"]'#10);
  Failure('local ruleset');
  WriteTextFile(FRoot + '/../outside.rules', Names);
  Configure('[lint]'#10'rulesets = ["../outside.rules"]'#10);
  Failure('local ruleset');
  MakeHardLink(FRoot + '/../outside.rules', FRoot + '/alias.rules');
  Configure('[lint]'#10'rulesets = ["alias.rules"]'#10);
  Failure('regular unlinked file');
  Configure(TeamPolicy);
  WriteTextFile(FRuleFile, Names);
  Query(['lint']);
  Expect<string>(ReadBinaryFile(FFile)).ToBe(Original);
  Expect<Boolean>(DirectoryExists(FRoot + '/.' + FTool)).ToBe(False);
end;

procedure TLWPTLintE2E.TestBudget;
var
  S: string;
  I: Integer;
begin
  S := 'program Demo; begin ';
  for I := 1 to 12 do S := S + 'WriteLn(1);';
  WriteTextFile(FFile, S + 'end.');
  WriteTextFile(FRuleFile, Header + 'rule Flood info; begin for f in files do '
    + 'for a in f.tokens do for b in f.tokens do report(a, b.text) end; end.');
  Failure('diagnostic count budget');
  WriteTextFile(FRuleFile, Header + 'rule Runtime info; begin for f in files do begin '
    + 'report(f, ''partial''); for t in f.tokens do if not t.previous.exists then '
    + 'report(t.previous, ''absent'') end end; end.');
  Failure('missing location');
  WriteTextFile(FRuleFile, Header + 'rule Memory info; var s: string; begin s := '''
    + StringOfChar('A', 32768) + '''; for f in files do for a in f.tokens do '
    + 'for b in f.tokens do s := lowercase(s) end; end.');
  Failure('allocation budget');
end;

procedure TLWPTLintE2E.TestFCLForms;
var
  Text: string;
begin
  WriteTextFile(FFile, 'program Demo;'#10'{$mode delphi}{$modeswitch multilinestrings}'#10
    + 'type TMap<K, V> = class public type TKey = K; end;'#10
    + '  IWorker = interface procedure Run; end; TNode = object x: Integer; end;'#10
    + 'const Note = `one { '''''#10'``two(*`; Joined = `it''s`#10''`''; Broken = `'#10'`#10; Quoted = '''''''#10'  it''s {'#10'  '''''';'#10
    + 'var Item, Other: TMap<string, Integer>.TKey; Operator: string;'#10
    + 'function ReadValue: Integer; cdecl; external ''c'' name ''read_value'';'#10
    + 'procedure Empty; assembler; nostackframe; asm end;'#10
    + 'begin Operator := ''value''; WriteLn(Operator) end.');
  WriteTextFile(FRuleFile, Header + 'rule Source info; begin for f in files do begin '
    + 'for t in f.tokens do if (t.text = ''nostackframe'') or (t.text = ''Operator'') '
    + 'then report(t, t.text); for n in f.nodes do begin '
    + 'if n.kind = ''function'' then report(n, n.name); '
    + 'if n.kind = ''string'' then report(n, ''string''); '
    + 'if (n.name = ''Item'') or (n.name = ''Other'') then report(n, n.name + n.typeName); '
    + 'if (n.name = ''IWorker'') or (n.name = ''TNode'') then report(n, n.kind); '
    + 'end end end; end.');
  Text := Query(['lint']);
  Expect<Boolean>(Pos('[Team.Source] ReadValue', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('[Team.Source] nostackframe', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('[Team.Source] ItemTMap<string, Integer>.TKey', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('[Team.Source] OtherTMap<string, Integer>.TKey', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('[Team.Source] object', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('[Team.Source] interface', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('16 findings', Text) > 0).ToBe(True);
  { A string can span lines without moving what follows it. }
  Expect<Boolean>(Pos('src/Demo.pas:6:43: info [Team.Source] string', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('src/Demo.pas:11:10: info [Team.Source] ReadValue', Text) > 0).ToBe(True);
  Query(['health']);
  Query(['duplication']);
end;

procedure TLWPTLintE2E.SetupTests;
begin
  Test('no implicit rules and versioned empty results', TestNoRules);
  Test('strict selectors narrow the effective analysis inventory', TestSelection);
  Test('protect redirected storage across distinct member roots', TestWorkspaceInventory);
  Test('home and case aliases stay protected and incomplete scans fail', TestSourceAccess);
  Test('selectors and findings retain native path identities and valid JSON', TestSelectorEncoding);
  Test('escaped identifiers keep their spelling and do not increase nesting', TestEscapedNames);
  Test('modifier words are names where FPC accepts them', TestModifierNames);
  Test('modifier words keep their syntax beside equal names', TestModifierSyntax);
  Test('modifier words are read by their context, across conditionals and includes',
    TestModifierContexts);
  Test('forms that an older syntax parser refuses are read by every build', TestParserGaps);
  Test('root policy, local additions, severity overrides and opt-out', TestPolicy);
  Test('typed syntax, child relationships, positions and deterministic output', TestAST);
  Test('directives, tokens and includes retain source locations', TestDirectives);
  Test('an include in an inactive branch has tokens and no syntax tree', TestInactiveInclude);
  Test('include directives are read in every form that FPC compiles', TestIncludeForms);
  Test('cross-file aggregation and ruleset reload', TestAggregate);
  Test('explicit recommended policy distinguishes qualified calls', TestRecommended);
  Test('analysis fails on bad syntax or unavailable include context', TestSyntax);
  Test('configuration, schema versions and grammar are checked', TestInvalidPolicy);
  Test('rules have no I/O, process or compiler capabilities', TestSandbox);
  Test('runtime failure discards partial output and bounds resources', TestBudget);
  Test('real FPC declaration forms keep original tokens', TestFCLForms);
end;

begin
  if GetEnvironmentVariable('LINT_COMPILER_MARKER') <> '' then
  begin
    WriteTextFile(GetEnvironmentVariable('LINT_COMPILER_MARKER'), 'unexpected invocation');
    Halt(2);
  end;
  TestRunnerProgram.AddSuite(TLWPTLintE2E.Create('lint'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.
