program LWPT.Manifest.Schema.Test;

{$I Shared.inc}

uses
  Classes,
  SysUtils,

  LWPT.BuildRequest,
  LWPT.Core,
  LWPT.Manifest,
  LWPT.Manifest.Schema,
  Platform,
  TestingPascalLibrary,
  TOML;

type
  TManifestSchemaTests = class(TTestSuite)
  private
    FScratch: string;
    function WriteManifest(const AName, AContent: string): string;
    procedure ExpectLoadError(const AContent, AMessage: string);
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestRegistryEntriesAreComplete;
    procedure TestDefaultsComeFromRegistry;
    procedure TestDependencyDeclarations;
    procedure TestKnownAndReservedNamesPreserveCaseRules;
    procedure TestStrictRegistryFieldRejectsThroughLoader;
    procedure TestRootOnlyStrictFieldIsIgnoredForDependencies;
    procedure TestPermissivePoliciesRemainPermissive;
    procedure TestStrictUnknownKeyPoliciesReject;
    procedure TestUnknownKeysInEveryTable;
    procedure TestBuildEntryDefault;
    procedure TestTargetPlaceholders;
  end;

function TManifestSchemaTests.WriteManifest(const AName,
  AContent: string): string;
var
  Contents: TStringList;
begin
  Result := FScratch + '/' + AName + '.toml';
  Contents := TStringList.Create;
  try
    Contents.Text := AContent;
    Contents.SaveToFile(Result);
  finally
    Contents.Free;
  end;
end;

procedure TManifestSchemaTests.ExpectLoadError(const AContent,
  AMessage: string);
var
  Raised: Boolean;
begin
  Raised := False;
  try
    LoadManifest(WriteManifest('invalid', AContent));
  except
    on E: EManifestError do
    begin
      Raised := True;
      if Pos(AMessage, E.Message) = 0 then
        Fail(Format('expected "%s" in "%s"', [AMessage, E.Message]));
    end;
  end;
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TManifestSchemaTests.BeforeAll;
begin
  FScratch := ExpandFileName('build/tests/tmp/manifest-schema-'
    + IntToStr(GetProcessID));
  WipeDir(FScratch);
  ForceDirectories(FScratch);
end;

procedure TManifestSchemaTests.AfterAll;
begin
  WipeDir(FScratch);
end;

procedure TManifestSchemaTests.TestRegistryEntriesAreComplete;
var
  Section: TLWPTManifestSchemaSection;
  Field: TLWPTManifestSchemaField;
  SectionSpec: TLWPTManifestSectionSpec;
  Covered: Boolean;
begin
  for Section := Low(TLWPTManifestSchemaSection)
    to High(TLWPTManifestSchemaSection) do
  begin
    SectionSpec := ManifestSchemaSection(Section);
    Expect<Boolean>(SectionSpec.Path <> '').ToBe(True);
    Expect<Boolean>(SectionSpec.Shape <> '').ToBe(True);
    Expect<Boolean>(Ord(SectionSpec.FirstField)
      <= Ord(SectionSpec.LastField)).ToBe(True);
  end;
  for Field := Low(TLWPTManifestSchemaField)
    to High(TLWPTManifestSchemaField) do
  begin
    Expect<Boolean>(ManifestSchemaField(Field).Name <> '').ToBe(True);
    Expect<Boolean>(ManifestSchemaField(Field).Description <> '').ToBe(True);
    Covered := False;
    for Section := Low(TLWPTManifestSchemaSection)
      to High(TLWPTManifestSchemaSection) do
    begin
      SectionSpec := ManifestSchemaSection(Section);
      if (Ord(Field) >= Ord(SectionSpec.FirstField))
        and (Ord(Field) <= Ord(SectionSpec.LastField)) then
        Covered := True;
    end;
    Expect<Boolean>(Covered).ToBe(True);
  end;
end;

procedure TManifestSchemaTests.TestDefaultsComeFromRegistry;
var
  Manifest: TManifest;
begin
  Manifest := LoadManifest(WriteManifest('defaults', 'name = "other"'#10'[package]'#10));
  Expect<string>(Manifest.Name).ToBe(MANIFEST_DEFAULT_NAME);
  Expect<string>(ManifestSchemaField(msfPackageVersion).DefaultValue)
    .ToBe(MANIFEST_DEFAULT_PACKAGE_VERSION);
  Expect<string>(ManifestSchemaField(msfCompilerVersion).DefaultValue)
    .ToBe(MANIFEST_DEFAULT_COMPILER_VERSION);
  Expect<string>(ManifestSchemaField(msfVersionPrefix).DefaultValue)
    .ToBe(MANIFEST_DEFAULT_VERSION_PREFIX);
end;

procedure TManifestSchemaTests.TestDependencyDeclarations;
var
  Manifest: TManifest;

  procedure CheckDeclaration(const AName: string;
    const ASection: TLWPTDependencySection);
  var
    i, Count: Integer;
  begin
    Count := 0;
    for i := 0 to High(Manifest.Deps) do
      if Manifest.Deps[i].Name = AName then
      begin
        Inc(Count);
        Expect<Integer>(Ord(Manifest.Deps[i].DeclaredIn)).ToBe(Ord(ASection));
      end;
    Expect<Integer>(Count).ToBe(1);
  end;

begin
  Expect<string>(ManifestInvalidPolicyText(ManifestSchemaField(
    ManifestSchemaSection(mssDevDependencies).FirstField).InvalidPolicy))
    .ToBe('invalid values are errors');
  ExpectLoadError('[package]'#10'name = "project"'#10
    + '[dev-dependencies]'#10'bad = 42'#10, 'string or table');
  ForceDirectories(FScratch + '/packages/member');
  WriteManifest('packages/member/' + PROGRAM_NAME,
    '[package]'#10'name = "member"'#10'version = "1.0.0"'#10);
  ForceDirectories(FScratch + '/packages/explicit');
  WriteManifest('packages/explicit/' + PROGRAM_NAME,
    '[package]'#10'name = "explicit"'#10'version = "1.0.0"'#10);
  Manifest := LoadManifest(WriteManifest('declarations',
    '[package]'#10'name = "project"'#10
    + '[dependencies]'#10
    + 'simple = "./vendor/simple"'#10
    + 'filtered = { source = "./vendor/filtered", include = ["src/**"] }'#10
    + 'explicit = "./packages/explicit"'#10
    + '[workspaces]'#10'include = ["packages/*"]'#10));
  Expect<Integer>(Length(Manifest.Deps)).ToBe(4);
  CheckDeclaration('member', dsUnspecified);
  CheckDeclaration('simple', dsDependencies);
  CheckDeclaration('filtered', dsDependencies);
  CheckDeclaration('explicit', dsDependencies);
  Manifest := LoadManifest(WriteManifest('workspace-declarations',
    '[package]'#10'name = "project"'#10
    + '[dependencies]'#10'explicit = "workspace:*"'#10
    + '[workspaces]'#10'include = ["packages/*"]'#10));
  CheckDeclaration('member', dsUnspecified);
  CheckDeclaration('explicit', dsDependencies);
  ForceDirectories(FScratch + '/packages/second');
  WriteManifest('packages/second/' + PROGRAM_NAME,
    '[package]'#10'name = "Member"'#10'version = "1.0.0"'#10);
  ExpectLoadError('[package]'#10'name = "project"'#10
    + '[workspaces]'#10'include = ["packages/*"]'#10, 'duplicate name');
end;

procedure TManifestSchemaTests.TestKnownAndReservedNamesPreserveCaseRules;
var
  Manifest: TManifest;
begin
  Expect<Boolean>(IsKnownManifestSection('package')).ToBe(True);
  Expect<Boolean>(IsKnownManifestSection('preinstall')).ToBe(True);
  Expect<Boolean>(IsKnownManifestSection('Package')).ToBe(False);
  Expect<Boolean>(IsReservedManifestTaskName('agents')).ToBe(True);
  Expect<Boolean>(IsReservedManifestTaskName('Agents')).ToBe(True);
  Expect<Boolean>(IsReservedManifestTaskName('generated')).ToBe(True);
  Expect<Boolean>(IsReservedManifestTaskName('Preinstall')).ToBe(False);
  Expect<Boolean>(IsReservedManifestTaskName('deploy')).ToBe(False);
  Manifest := LoadManifest(WriteManifest('case-rules',
    '[package]'#10 +
    'name = "case-rules"'#10 +
    '[Preinstall]'#10 +
    'command = "tools/preinstall"'#10));
  Expect<Integer>(Length(Manifest.RunTasks)).ToBe(1);
  Expect<string>(Manifest.RunTasks[0].Name).ToBe('Preinstall');
  ExpectLoadError('[registry]'#10'command = "tools/check"', 'registry-task');
  ExpectLoadError('[Registry]'#10'command = "tools/check"', 'Registry-task');
  ExpectLoadError('[lint]'#10'command = "tools/lint"', 'Rename the section');
  ExpectLoadError('[Lint]'#10'command = "tools/lint"', 'Rename the section');
  Manifest := LoadManifest(WriteManifest('dependency-lint',
    '[package]'#10'name = "library"'#10'[lint]'#10'command = "tools/lint"'#10
    + '[Lint]'#10'command = "tools/other"'#10
    + '[registry]'#10'command = "tools/check"'#10), False);
  Expect<Integer>(Length(Manifest.RunTasks)).ToBe(0);
  Expect<Integer>(Length(Manifest.Lint.RuleSets)).ToBe(0);
end;

procedure TManifestSchemaTests.TestStrictRegistryFieldRejectsThroughLoader;
const
  INPUT =
    '[package]'#10 +
    'name = "strict-schema"'#10 +
    '[test]'#10 +
    'flags = "-dWRONG"'#10;
var
  Spec: TLWPTManifestFieldSpec;
begin
  Spec := ManifestSchemaField(msfTestFlags);
  Expect<Integer>(Ord(Spec.ValueKind)).ToBe(Ord(mvkStringArray));
  Expect<Integer>(Ord(Spec.InvalidPolicy)).ToBe(Ord(mipError));
  Expect<Integer>(Ord(ManifestSchemaField(msfDependencySource).Requirement))
    .ToBe(Ord(mrRequiredDomain));
  Expect<Integer>(Ord(ManifestSchemaField(msfDependencySource).InvalidPolicy))
    .ToBe(Ord(mipDomainError));
  ExpectLoadError(INPUT, 'test.flags must be an array of strings');
  ExpectLoadError('[[workspaces]]'#10, '[workspaces] must be a table');
  ExpectLoadError('[[sources]]'#10, '[sources] must be a table');
  ExpectLoadError('[[version]]'#10, '[version] must be a table');
  ExpectLoadError('[[lwpt]]'#10, '[lwpt] must be a table');
  ExpectLoadError('[[format]]'#10, '[format] must be a table');
  ExpectLoadError('[[test]]'#10, '[test] must be a table');
  ExpectLoadError('[[preinstall]]'#10, '[preinstall] must be a table');
  ExpectLoadError('[[package]]'#10'name = "app"'#10, '[package] must be a table');
  ExpectLoadError('[[build]]'#10'source = "main.pas"'#10, '[build] must be a table');
  ExpectLoadError('[[dependencies]]'#10'tool = "./tool"'#10,
    '[dependencies] must be a table');
  ExpectLoadError('[compiler.profiles.custom]'#10'driver = "fpc"'#10'script = "runner"'#10,
    'unsupported field "script"');
  ExpectLoadError('[compiler.profiles.custom]'#10'driver = "fpc"'#10
    + PROGRAM_INDEPENDENT_KEY + ' = "true"'#10,
    'compiler.profiles.custom.' + PROGRAM_INDEPENDENT_KEY + ' must be a boolean');
  ExpectLoadError('[postbuild]'#10
    + 'map = { command = "map", link-files = true }'#10,
    '"link-files" needs one linked program');
  ExpectLoadError('[build.app]'#10'source = "app.pas"'#10
    + 'prebuild = { map = { command = "map", link-files = true } }'#10,
    '"link-files" needs one linked program');
  ExpectLoadError('[build.app]'#10'source = "app.pas"'#10
    + 'postbuild = { map = { command = "map", link-files = "yes" } }'#10,
    'link-files must be a boolean');
  ExpectLoadError('[test.postbuild]'#10
    + 'map = { command = "map", programs = [] }'#10,
    '"programs" must name at least one test program');
  ExpectLoadError('[test.postbuild]'#10
    + 'map = { command = "map", inputs = ["a"], output = "b" }'#10,
    'unknown field "inputs"');
  ExpectLoadError('[pretest]'#10
    + 'map = { command = "map", programs = ["a"] }'#10,
    'unknown field "programs"');
  ExpectLoadError('[link]'#10'command = "map"'#10'link-files = true'#10,
    'link-files');
  ExpectLoadError('[dependencies]'#10'alpha = false'#10,
    'dependencies.alpha must be a string or table');
  ExpectLoadError('[build]'#10'app = 1'#10,
    'build.app must be a string or table');
  ExpectLoadError('[dependencies]'#10'alpha = { source = "./alpha", subdir = "src" }'#10,
    'unsupported field "subdir"');
  ExpectLoadError('[package]'#10 + 'name = "wrong-option"'#10 +
    '[version]'#10 + 'constant-only = "true"'#10,
    'version.constant-only must be a boolean');
end;

procedure TManifestSchemaTests
  .TestRootOnlyStrictFieldIsIgnoredForDependencies;
const
  INPUT =
    '[package]'#10 +
    'name = "child"'#10 +
    '[test]'#10 +
    'flags = "ignored-child-policy"'#10;
  PACKAGE_HEADER = '[package]'#10'name = "child"'#10;
  SINGLE_ENTRY = PACKAGE_HEADER + '[build]'#10 + 'source = "app.pas"'#10
    + 'prebuild = { gen = { script = "gen.pas" } }'#10
    + 'postbuild = { check = "check" }'#10;
  NAMED_ENTRY = PACKAGE_HEADER + '[build.app]'#10 + 'source = "app.pas"'#10
    + 'prebuild = { gen = "gen" }'#10
    + 'postbuild = { check = { unknown = "check" } }'#10;
var
  Manifest: TManifest;
begin
  Manifest := LoadManifest(WriteManifest('child', INPUT), False);
  Expect<Integer>(Length(Manifest.TestFlags)).ToBe(0);

  { Both entry forms retain source metadata while ignoring commands.
    Loading the same project as a root must still validate its hooks. }
  Manifest := LoadManifest(WriteManifest('single', SINGLE_ENTRY), False);
  Expect<string>(Manifest.BuildEntries[0].Source).ToBe('app.pas');
  Expect<Integer>(Length(Manifest.BuildEntries[0].PreBuild)).ToBe(0);
  Expect<Integer>(Length(Manifest.BuildEntries[0].PostBuild)).ToBe(0);
  ExpectLoadError(SINGLE_ENTRY, 'unknown field "script"');

  Manifest := LoadManifest(WriteManifest('named', NAMED_ENTRY), False);
  Expect<string>(Manifest.BuildEntries[0].Source).ToBe('app.pas');
  Expect<Integer>(Length(Manifest.BuildEntries[0].PreBuild)).ToBe(0);
  Expect<Integer>(Length(Manifest.BuildEntries[0].PostBuild)).ToBe(0);
  ExpectLoadError(NAMED_ENTRY, 'has unknown field "unknown"');
end;

procedure TManifestSchemaTests.TestPermissivePoliciesRemainPermissive;
const
  INPUT =
    '[package]'#10 +
    'name = "permissive"'#10 +
    'units = ["source", 7]'#10 +
    '[format]'#10 +
    'include = "ignored"'#10 +
    '[workspaces]'#10 +
    'exclude = ["build/**", false]'#10;
var
  Manifest: TManifest;
begin
  Manifest := LoadManifest(WriteManifest('permissive', INPUT));
  Expect<Integer>(Length(Manifest.Units)).ToBe(1);
  Expect<string>(Manifest.Units[0]).ToBe('source');
  Expect<Integer>(Length(Manifest.FormatIncludes)).ToBe(0);
  Expect<Integer>(Length(Manifest.WorkspaceExcludes)).ToBe(1);
end;

procedure TManifestSchemaTests.TestStrictUnknownKeyPoliciesReject;
const
  ProjectInput = '[package]'#10'name = "path-policy"'#10;
begin
  ExpectLoadError(ProjectInput + '[duplication.paths."src"]'#10'maximum-percent = 5',
    'has unknown field "maximum-percent"');
  ExpectLoadError(ProjectInput + '[health.paths."src"]'#10'exclude = "true"',
    'boolean');
  ExpectLoadError(ProjectInput + '[duplication.paths."src"]'#10'minimum-tokens = 1',
    'at least 25');
  ExpectLoadError(ProjectInput + '[health.paths."../other"]'#10'max-hotspot-score = 1',
    'relative to the declaring manifest');
  ExpectLoadError(ProjectInput + '[health.paths."src"]'#10'max-hotspot-score = 101',
    'integer from 0 to 100');
  ExpectLoadError(ProjectInput + '[health.paths."src"]'#10'paths = {}',
    'has unknown field "paths"');
end;

procedure TManifestSchemaTests.TestUnknownKeysInEveryTable;
const
  Header = '[package]'#10'name = "app"'#10;

  { The root manifest is refused, and a dependency with the same key loads. }
  procedure Check(const ATable, APath: string);
  begin
    ExpectLoadError(Header + ATable, APath + ' has unknown field "mystery"');
    Expect<string>(LoadManifest(WriteManifest('child', Header + ATable), False).Name)
      .ToBe('app');
  end;

begin
  Check('mystery = 1'#10, 'package');
  Check('[dependencies]'#10'alpha = { source = "./alpha", mystery = 1 }'#10,
    'dependencies.alpha');
  Check('[dev-dependencies]'#10'alpha = { source = "./alpha", mystery = 1 }'#10,
    'dev-dependencies.alpha');
  Check('[sources]'#10'forge = { archive = "https://example.test/{user}/{repository}/{ref}", '
    + 'git = "https://example.test/{user}/{repository}", mystery = 1 }'#10, 'sources.forge');
  Check('[workspaces]'#10'mystery = 1'#10, 'workspaces');
  Check('[build]'#10'source = "app.pas"'#10'mystery = 1'#10, 'build');
  Check('[build]'#10'app = { source = "app.pas", mystery = 1 }'#10, 'build.app');
  Check('[build.app]'#10'source = "app.pas"'#10
    + 'target = { os = "linux", architecture = "x86_64", mystery = "x" }'#10,
    'build.app.target');
  Check('[build.app]'#10'source = "app.pas"'#10
    + 'prebuild = { make = { command = "true", mystery = 1 } }'#10,
    'build.app.prebuild.make');
  Check('[compiler]'#10'mystery = 1'#10, 'compiler');
  Check('[compiler.profiles.own]'#10'driver = "fpc"'#10'mystery = 1'#10,
    'compiler.profiles.own');
  Check('[version]'#10'mystery = 1'#10, 'version');
  Check('[lwpt]'#10'mystery = 1'#10, 'lwpt');
  Check('[format]'#10'mystery = 1'#10, 'format');
  Check('[analysis]'#10'mystery = 1'#10, 'analysis');
  Check('[lint]'#10'mystery = 1'#10, 'lint');
  Check('[health]'#10'mystery = 1'#10, 'health');
  Check('[health.paths."src/*"]'#10'mystery = 1'#10, 'health.paths."src/*"');
  Check('[duplication]'#10'mystery = 1'#10, 'duplication');
  Check('[duplication.paths."src"]'#10'mystery = 1'#10, 'duplication.paths."src"');
  Check('[registries.corp]'#10'key-id = "k"'#10'public-key = "p"'#10
    + 'origin = "https://example.test"'#10'mystery = 1'#10, 'registries.corp');
  Check('[prebuild]'#10'make = { command = "true", mystery = 1 }'#10, 'prebuild.make');
  Check('[test]'#10'postbuild = { sign = { command = "true", mystery = 1 } }'#10,
    'test.postbuild.sign');
  Check('[greet]'#10'command = "true"'#10'mystery = 1'#10, 'greet');
  Check('[test]'#10'mystery = 1'#10, 'test');
  ExpectLoadError(Header + '[test]'#10'include = ["tests/**"]'#10,
    'test has unknown field "include". Known fields: bail, flags, '
    + 'timeout-seconds, fail-on-leftovers, postbuild');
end;

procedure TManifestSchemaTests.TestBuildEntryDefault;
const
  Named = '[package]'#10'name = "app"'#10'[build]'#10
    + 'plain = "plain.pas"'#10
    + 'chosen = { source = "chosen.pas", default = true }'#10
    + 'extra = { source = "extra.pas", default = false }'#10
    { An entry may carry the key's name. }
    + 'default = { source = "default.pas" }'#10;
  Single = '[package]'#10'name = "app"'#10'[build]'#10
    + 'source = "app.pas"'#10'default = false'#10;
var
  Manifest: TManifest;
begin
  Manifest := LoadManifest(WriteManifest('entry-default', Named));
  Expect<Boolean>(Manifest.BuildEntries[0].OnRequest).ToBe(False);
  Expect<Boolean>(Manifest.BuildEntries[1].OnRequest).ToBe(False);
  Expect<Boolean>(Manifest.BuildEntries[2].OnRequest).ToBe(True);
  Expect<string>(Manifest.BuildEntries[3].Name).ToBe('default');
  Expect<Boolean>(Manifest.BuildEntries[3].OnRequest).ToBe(False);
  Expect<Boolean>(LoadManifest(WriteManifest('single-default', Single))
    .BuildEntries[0].OnRequest).ToBe(True);
  Manifest := LoadManifest(WriteManifest('child-default', Named), False);
  Expect<Boolean>(Manifest.BuildEntries[2].OnRequest).ToBe(False);
  ExpectLoadError('[build.app]'#10'source = "app.pas"'#10'default = "false"'#10,
    'build.app.default must be a boolean');
end;

procedure TManifestSchemaTests.TestTargetPlaceholders;
const
  Entry = '[package]'#10'name = "app"'#10'version = "1.2.3"'#10'[build.tool]'#10
    + 'source = "tool.pas"'#10;
var
  Target: TLWPTTarget;
begin
  Target := LoadManifest(WriteManifest('target-placeholders', Entry
    + 'target = { os = "{platform.os}", architecture = "{platform.arch}", '
    + 'abi = "{item.name}", environment = "{package.version}" }'#10))
    .BuildEntries[0].Target;
  Expect<string>(Target.OS).ToBe(GetBuildOS);
  Expect<string>(Target.Architecture).ToBe(GetBuildArch);
  Expect<string>(Target.ABI).ToBe('tool');
  Expect<string>(Target.Environment).ToBe('1.2.3');
  ExpectLoadError(Entry + 'target = { os = "{platform.system}", '
    + 'architecture = "x86_64" }'#10, 'build.tool.target.os');
end;

procedure TManifestSchemaTests.SetupTests;
begin
  Test('a build target takes the placeholders of source and output',
    TestTargetPlaceholders);
  Test('a build entry leaves plain builds with default = false',
    TestBuildEntryDefault);
  Test('registry entries have complete renderable metadata',
    TestRegistryEntriesAreComplete);
  Test('parser defaults are declared by the registry',
    TestDefaultsComeFromRegistry);
  Test('authored dependency declarations stay distinct from implicit workspaces',
    TestDependencyDeclarations);
  Test('known and reserved section names preserve parser case rules',
    TestKnownAndReservedNamesPreserveCaseRules);
  Test('strict registry field rejects through LoadManifest',
    TestStrictRegistryFieldRejectsThroughLoader);
  Test('root-only strict field remains ignored in dependency manifests',
    TestRootOnlyStrictFieldIsIgnoredForDependencies);
  Test('optional fields follow their invalid-value policies',
    TestPermissivePoliciesRemainPermissive);
  Test('strict unknown-key policies reject through LoadManifest',
    TestStrictUnknownKeyPoliciesReject);
  Test('an unknown key is an error in the root manifest only',
    TestUnknownKeysInEveryTable);
end;

begin
  TestRunnerProgram.AddSuite(TManifestSchemaTests.Create(
    PROJECT_NAME + '.Manifest.Schema: structural registry'));
  TestRunnerProgram.Run;
end.
