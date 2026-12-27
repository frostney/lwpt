{ LWPT.Manifest.Schema — immutable structural manifest registry. }
unit LWPT.Manifest.Schema;

{$I Shared.inc}
{$J-}

interface

uses
  TOML;

const
  MANIFEST_DEFAULT_NAME = 'unnamed';
  MANIFEST_DEFAULT_PACKAGE_VERSION = '0.0.0';
  MANIFEST_DEFAULT_COMPILER_VERSION = '*';
  MANIFEST_DEFAULT_VERSION_PREFIX = 'BAKED';
  PROGRAM_INDEPENDENT_KEY = 'program-independent';

  { Keys with an error of their own. In a dependency entry they are errors in
    every manifest, also where other unknown keys are ignored. The parser and
    generated reference both use these keys. }
  UNSUPPORTED_DEPENDENCY_FIELDS: array[0..5] of string =
    ('repo', 'ref', 'tag', 'asset', 'path', 'subdir');
  UNSUPPORTED_PROFILE_FIELDS: array[0..1] of string = ('executable', 'script');

type
  TLWPTManifestSchemaSection = (
    mssPackage,
    mssDependencies,
    mssDevDependencies,
    mssDependencyEntry,
    mssSources,
    mssSourceEntry,
    mssRegistries,
    mssRegistryEntry,
    mssWorkspaces,
    mssBuild,
    mssBuildEntry,
    mssBuildTarget,
    mssCompiler,
    mssCompilerProfile,
    mssVersion,
    mssToolkit,
    mssFormat,
    mssAnalysis,
    mssLint,
    mssHealth,
    mssHealthPath,
    mssDuplication,
    mssDuplicationPath,
    mssTest,
    mssLifecycleHooks,
    mssHookEntry,
    mssTestHookEntry,
    mssRunTask
  );

  TLWPTManifestSchemaField = (
    msfPackageName,
    msfPackageVersion,
    msfPackageUnits,
    msfDependencyEntry,
    msfDevelopmentEntry,
    msfDependencySource,
    msfDependencyVersion,
    msfDependencyInclude,
    msfDependencyExclude,
    msfDependencyPatch,
    msfSourceEntry,
    msfSourceArchive,
    msfSourceGit,
    msfRegistriesDefault,
    msfRegistriesEntry,
    msfRegistryIdentity,
    msfRegistryKeyId,
    msfRegistryPublicKey,
    msfRegistryOrigin,
    msfRegistryMirrors,
    msfWorkspaceInclude,
    msfWorkspaceExclude,
    msfBuildEntry,
    msfBuildSource,
    msfBuildOutput,
    msfBuildKind,
    msfBuildInterfaceVersion,
    msfBuildInstallName,
    msfBuildSoName,
    msfBuildDepends,
    msfBuildDefault,
    msfBuildFlags,
    msfBuildCompiler,
    msfBuildTarget,
    msfBuildPrebuild,
    msfBuildPostbuild,
    msfTargetOS,
    msfTargetArchitecture,
    msfTargetABI,
    msfTargetEnvironment,
    msfCompilerDefault,
    msfCompilerProfiles,
    msfCompilerDriver,
    msfCompilerCommand,
    msfCompilerArgs,
    msfCompilerVersion,
    msfCompilerInputs,
    msfCompilerProgramIndependent,
    msfVersionOutput,
    msfVersionPrefix,
    msfVersionConstantOnly,
    msfToolkitModulesDir,
    msfToolkitArchivesDir,
    msfToolkitTmpDir,
    msfToolkitSessionsDir,
    msfToolkitCfgFile,
    msfFormatInclude,
    msfFormatExclude,
    msfFormatSortUses,
    msfFormatGroupUses,
    msfAnalysisInclude,
    msfAnalysisExclude,
    msfLintRuleSets,
    msfLintInherit,
    msfLintSeverity,
    msfHealthPaths,
    msfHealthRoutineCyclomatic,
    msfHealthRoutineCognitive,
    msfHealthFileCyclomatic,
    msfHealthFileCognitive,
    msfHealthHotspotScore,
    msfHealthPathExclude,
    msfDuplicationPaths,
    msfDuplicationMaximumPercent,
    msfDuplicationMinimumTokens,
    msfDuplicationPathExclude,
    msfTestBail,
    msfTestFlags,
    msfTestTimeoutSeconds,
    msfTestFailOnLeftovers,
    msfTestPostBuild,
    msfLifecycleHookEntry,
    msfHookInputs,
    msfHookOutput,
    msfHookCommand,
    msfHookArgs,
    msfHookLinkFiles,
    msfHookPrograms
  );

  TLWPTManifestValueKind = (
    mvkString,
    mvkInteger,
    mvkBoolean,
    mvkStringArray,
    mvkTable,
    mvkStringOrTable
  );

  TLWPTManifestInvalidPolicy = (
    mipError,
    mipDomainError,
    mipIgnoreAsAbsent,
    mipSkipInvalidItems
  );

  { mukAnyName: the project chooses the keys, as in [dependencies]. }
  TLWPTManifestUnknownKeyPolicy = (
    mukAnyName,
    mukError
  );

  TLWPTManifestScope = (
    mscAllManifests,
    mscRootOnly
  );

  TLWPTManifestRequirement = (
    mrOptional,
    mrRequired,
    mrRequiredDomain,
    mrConditional
  );

  TLWPTManifestSectionSpec = record
    Path: string;
    TopLevelNames: string;
    Shape: string;
    Scope: TLWPTManifestScope;
    InvalidPolicy: TLWPTManifestInvalidPolicy;
    UnknownKeyPolicy: TLWPTManifestUnknownKeyPolicy;
    FirstField: TLWPTManifestSchemaField;
    LastField: TLWPTManifestSchemaField;
    Description: string;
  end;

  TLWPTManifestFieldSpec = record
    Name: string;
    ValueKind: TLWPTManifestValueKind;
    Requirement: TLWPTManifestRequirement;
    DefaultValue: string;
    Scope: TLWPTManifestScope;
    InvalidPolicy: TLWPTManifestInvalidPolicy;
    NonEmpty: Boolean;
    Description: string;
  end;

function ManifestSchemaSection(
  ASection: TLWPTManifestSchemaSection): TLWPTManifestSectionSpec;
function ManifestSchemaField(
  AField: TLWPTManifestSchemaField): TLWPTManifestFieldSpec;
function ManifestSectionField(const ASection: TLWPTManifestSchemaSection;
  const AField: TLWPTManifestSchemaField): TLWPTManifestFieldSpec;
function ManifestValueKindText(AKind: TLWPTManifestValueKind): string;
function ManifestInvalidPolicyText(
  APolicy: TLWPTManifestInvalidPolicy): string;
function ManifestUnknownKeyPolicyText(
  APolicy: TLWPTManifestUnknownKeyPolicy): string;
function ManifestScopeText(AScope: TLWPTManifestScope): string;
function ManifestRequirementText(
  ARequirement: TLWPTManifestRequirement): string;
function IsKnownManifestSection(const AName: string): Boolean;
function IsReservedManifestTaskName(const AName: string): Boolean;
procedure ValidateManifestStructure(ARoot: TTOMLNode; AIsRoot: Boolean);

implementation

uses
  SysUtils,

  LWPT.Core,
  OrderedStringMap;

const
  MANIFEST_SECTIONS: array[TLWPTManifestSchemaSection]
    of TLWPTManifestSectionSpec = (
    (Path: '[package]'; TopLevelNames: 'package'; Shape: 'table';
      Scope: mscAllManifests;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukError;
      FirstField: msfPackageName; LastField: msfPackageUnits;
      Description: 'Package identity and Pascal unit roots.'),
    (Path: '[dependencies]'; TopLevelNames: 'dependencies'; Shape: 'table';
      Scope: mscAllManifests;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukAnyName;
      FirstField: msfDependencyEntry; LastField: msfDependencyEntry;
      Description: 'Named dependency declarations.'),
    (Path: '[dev-dependencies]'; TopLevelNames: 'dev-dependencies'; Shape: 'table';
      Scope: mscAllManifests;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukAnyName;
      FirstField: msfDevelopmentEntry; LastField: msfDevelopmentEntry;
      Description: 'Like [dependencies], included for the current project and '
        + 'its discovered workspaces only. Tools contribute regular dependencies.'),
    (Path: '[dependencies].<name>'; TopLevelNames: '';
      Shape: 'string or inline table';
      Scope: mscAllManifests; InvalidPolicy: mipError;
      UnknownKeyPolicy: mukError; FirstField: msfDependencySource;
      LastField: msfDependencyPatch;
      Description: 'A source shorthand or expanded dependency declaration.'),
    (Path: '[sources]'; TopLevelNames: 'sources'; Shape: 'table';
      Scope: mscAllManifests;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukAnyName;
      FirstField: msfSourceEntry; LastField: msfSourceEntry;
      Description: 'Named custom Git-host URL templates.'),
    (Path: '[sources].<name>'; TopLevelNames: ''; Shape: 'inline table';
      Scope: mscAllManifests; InvalidPolicy: mipIgnoreAsAbsent;
      UnknownKeyPolicy: mukError; FirstField: msfSourceArchive;
      LastField: msfSourceGit;
      Description: 'One custom Git-host source.'),
    (Path: '[registries]'; TopLevelNames: 'registries'; Shape: 'table';
      Scope: mscRootOnly;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukAnyName;
      FirstField: msfRegistriesDefault; LastField: msfRegistriesEntry;
      Description: 'Registry origins that `registry:` dependencies resolve '
      + 'through (ADR-0051).'),
    (Path: '[registries].<alias>'; TopLevelNames: ''; Shape: 'table';
      Scope: mscRootOnly; InvalidPolicy: mipError;
      UnknownKeyPolicy: mukError; FirstField: msfRegistryIdentity;
      LastField: msfRegistryMirrors;
      Description: 'One registry origin: identity, pinned root key, and '
      + 'ordered contacts.'),
    (Path: '[workspaces]'; TopLevelNames: 'workspaces'; Shape: 'table';
      Scope: mscAllManifests;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukError;
      FirstField: msfWorkspaceInclude; LastField: msfWorkspaceExclude;
      Description: 'Workspace discovery globs.'),
    (Path: '[build]'; TopLevelNames: 'build'; Shape: 'table';
      Scope: mscAllManifests;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukAnyName;
      FirstField: msfBuildEntry; LastField: msfBuildEntry;
      Description: 'Single-entry shorthand or named build entries.'),
    (Path: '[build].<name>'; TopLevelNames: ''; Shape: 'string or table';
      Scope: mscAllManifests; InvalidPolicy: mipError;
      UnknownKeyPolicy: mukError; FirstField: msfBuildSource;
      LastField: msfBuildPostbuild;
      Description: 'One compiler-neutral build entry.'),
    (Path: '[build].<name>.target'; TopLevelNames: ''; Shape: 'table';
      Scope: mscRootOnly;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukError;
      FirstField: msfTargetOS; LastField: msfTargetEnvironment;
      Description: 'An explicit complete compiler target tuple.'),
    (Path: '[compiler]'; TopLevelNames: 'compiler'; Shape: 'table';
      Scope: mscRootOnly;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukError;
      FirstField: msfCompilerDefault; LastField: msfCompilerProfiles;
      Description: 'Root-owned compiler profile selection.'),
    (Path: '[compiler.profiles].<name>'; TopLevelNames: ''; Shape: 'table';
      Scope: mscRootOnly; InvalidPolicy: mipError;
      UnknownKeyPolicy: mukError; FirstField: msfCompilerDriver;
      LastField: msfCompilerProgramIndependent;
      Description: 'One built-in or external compiler profile.'),
    (Path: '[version]'; TopLevelNames: 'version'; Shape: 'table';
      Scope: mscAllManifests;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukError;
      FirstField: msfVersionOutput; LastField: msfVersionConstantOnly;
      Description: 'Generated version-include settings.'),
    (Path: '[' + PROGRAM_NAME + ']'; TopLevelNames: PROGRAM_NAME;
      Shape: 'table';
      Scope: mscAllManifests; InvalidPolicy: mipError;
      UnknownKeyPolicy: mukError; FirstField: msfToolkitModulesDir;
      LastField: msfToolkitCfgFile;
      Description: 'Toolkit-state path overrides.'),
    (Path: '[format]'; TopLevelNames: 'format'; Shape: 'table';
      Scope: mscAllManifests;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukError;
      FirstField: msfFormatInclude; LastField: msfFormatGroupUses;
      Description: 'Formatter scope and uses-clause policy.'),
    (Path: '[analysis]'; TopLevelNames: 'analysis'; Shape: 'table';
      Scope: mscAllManifests;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukError;
      FirstField: msfAnalysisInclude; LastField: msfAnalysisExclude;
      Description: 'Shared Pascal analysis source scope.'),
    (Path: '[lint]'; TopLevelNames: 'lint'; Shape: 'table';
      Scope: mscRootOnly;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukError;
      FirstField: msfLintRuleSets; LastField: msfLintSeverity;
      Description: 'Explicit interpreted lint rules and policy. Also read from a workspace member''s own manifest; ignored in a dependency.'),
    (Path: '[health]'; TopLevelNames: 'health'; Shape: 'table';
      Scope: mscAllManifests;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukError;
      FirstField: msfHealthPaths; LastField: msfHealthHotspotScore;
      Description: 'Optional complexity and hotspot limits.'),
    (Path: '[health.paths."<pattern>"]'; TopLevelNames: ''; Shape: 'table';
      Scope: mscAllManifests;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukError;
      FirstField: msfHealthRoutineCyclomatic; LastField: msfHealthPathExclude;
      Description: 'Per-file overrides for health. A literal file wins over a matching folder or glob.'),
    (Path: '[duplication]'; TopLevelNames: 'duplication'; Shape: 'table';
      Scope: mscAllManifests;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukError;
      FirstField: msfDuplicationPaths; LastField: msfDuplicationMinimumTokens;
      Description: 'Token-clone floor and optional percentage limit.'),
    (Path: '[duplication.paths."<pattern>"]'; TopLevelNames: ''; Shape: 'table';
      Scope: mscAllManifests;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukError;
      FirstField: msfDuplicationMinimumTokens; LastField: msfDuplicationPathExclude;
      Description: 'Per-file clone floor and exclusion. The percentage remains project-wide.'),
    (Path: '[test]'; TopLevelNames: 'test'; Shape: 'table';
      Scope: mscAllManifests;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukError;
      FirstField: msfTestBail; LastField: msfTestPostBuild;
      Description: 'Test compiler and scheduler policy.'),
    (Path: '[preinstall] / [postinstall] / [prebuild] / [postbuild] / '
      + '[pretest] / [posttest]'; TopLevelNames: 'preinstall|postinstall|'
      + 'prebuild|postbuild|pretest|posttest'; Shape: 'table';
      Scope: mscRootOnly;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukAnyName;
      FirstField: msfLifecycleHookEntry; LastField: msfLifecycleHookEntry;
      Description: 'Root lifecycle command maps.'),
    (Path: '<hook entry>'; TopLevelNames: '';
      Shape: 'string or inline table';
      Scope: mscRootOnly; InvalidPolicy: mipError;
      UnknownKeyPolicy: mukError; FirstField: msfHookInputs;
      LastField: msfHookLinkFiles;
      Description: 'A direct command with optional staleness gating.'),
    (Path: '<[test] postbuild hook entry>'; TopLevelNames: '';
      Shape: 'string or inline table';
      Scope: mscRootOnly; InvalidPolicy: mipError;
      UnknownKeyPolicy: mukError; FirstField: msfHookCommand;
      LastField: msfHookPrograms;
      Description: 'A direct command that runs on test programs.'),
    (Path: '[<task-name>]'; TopLevelNames: ''; Shape: 'table';
      Scope: mscRootOnly;
      InvalidPolicy: mipError; UnknownKeyPolicy: mukError;
      FirstField: msfHookInputs; LastField: msfHookArgs;
      Description: 'An otherwise-unknown top-level section carrying command.')
  );

  PathMatchDescription =
    'Patterns start at the declaring manifest. The last match per field wins among folders and globs.';
  PathExcludeDescription =
    'Omit matching files from this command only.';
  MANIFEST_FIELDS: array[TLWPTManifestSchemaField]
    of TLWPTManifestFieldSpec = (
    (Name: 'name'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: MANIFEST_DEFAULT_NAME; Scope: mscAllManifests;
      InvalidPolicy: mipIgnoreAsAbsent; NonEmpty: False;
      Description: 'Package name.'),
    (Name: 'version'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: MANIFEST_DEFAULT_PACKAGE_VERSION; Scope: mscAllManifests;
      InvalidPolicy: mipIgnoreAsAbsent; NonEmpty: False;
      Description: 'Package version.'),
    (Name: 'units'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscAllManifests;
      InvalidPolicy: mipSkipInvalidItems; NonEmpty: False;
      Description: 'Pascal unit-root paths.'),
    (Name: '<name>'; ValueKind: mvkStringOrTable; Requirement: mrOptional;
      DefaultValue: ''; Scope: mscAllManifests;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Bare `<source>@<version>` shorthand or an inline table.'),
    (Name: '<name>'; ValueKind: mvkStringOrTable; Requirement: mrOptional;
      DefaultValue: ''; Scope: mscAllManifests;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Development source or an inline dependency table.'),
    (Name: 'source'; ValueKind: mvkString; Requirement: mrRequiredDomain;
      DefaultValue: ''; Scope: mscAllManifests;
      InvalidPolicy: mipDomainError;
      NonEmpty: True; Description: '`owner/repo` (GitHub), '
      + '`<host>:owner/repo` (built-in or custom host), an HTTPS tarball, '
      + 'a local path, `workspace:<version>`, or '
      + '`registry:[<alias>/]<package>`.'),
    (Name: 'version'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'none'; Scope: mscAllManifests;
      InvalidPolicy: mipIgnoreAsAbsent; NonEmpty: False;
      Description: 'Version range, exact version, SHA, or tag.'),
    (Name: 'include'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'all files'; Scope: mscAllManifests;
      InvalidPolicy: mipSkipInvalidItems; NonEmpty: False;
      Description: 'Post-extraction include globs.'),
    (Name: 'exclude'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'none'; Scope: mscAllManifests;
      InvalidPolicy: mipSkipInvalidItems; NonEmpty: False;
      Description: 'Post-extraction exclude globs.'),
    (Name: 'patch'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'none'; Scope: mscRootOnly;
      InvalidPolicy: mipError; NonEmpty: True;
      Description: 'Project-relative unified diff applied after filtering, before hashing.'),
    (Name: '<name>'; ValueKind: mvkTable; Requirement: mrOptional;
      DefaultValue: ''; Scope: mscAllManifests;
      InvalidPolicy: mipIgnoreAsAbsent; NonEmpty: False;
      Description: 'One custom source declaration.'),
    (Name: 'archive'; ValueKind: mvkString; Requirement: mrRequiredDomain;
      DefaultValue: ''; Scope: mscAllManifests;
      InvalidPolicy: mipDomainError;
      NonEmpty: True; Description: 'HTTPS archive template containing '
      + '{user}, {repository}, and {ref}.'),
    (Name: 'git'; ValueKind: mvkString; Requirement: mrRequiredDomain;
      DefaultValue: ''; Scope: mscAllManifests;
      InvalidPolicy: mipDomainError;
      NonEmpty: True; Description: 'HTTPS smart-HTTP template containing '
      + '{user} and {repository}.'),
    (Name: 'default'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'the only declared registry'; Scope: mscRootOnly;
      InvalidPolicy: mipError; NonEmpty: True;
      Description: 'Alias used by `registry:<package>`; the alias '
      + '`default` is reserved.'),
    (Name: '<alias>'; ValueKind: mvkTable; Requirement: mrOptional;
      DefaultValue: ''; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: False; Description: 'One registry declaration.'),
    (Name: 'identity'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'advertised by the contacts, then locked';
      Scope: mscRootOnly; InvalidPolicy: mipError; NonEmpty: True;
      Description: 'Canonical HTTPS origin identity.'),
    (Name: 'key-id'; ValueKind: mvkString; Requirement: mrRequired;
      DefaultValue: ''; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: True; Description: 'Pinned Ed25519 root key ID '
      + '(`ed25519:<sha256 of the key>`).'),
    (Name: 'public-key'; ValueKind: mvkString; Requirement: mrRequired;
      DefaultValue: ''; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: True; Description: 'Pinned Ed25519 root public key '
      + '(`hex:<64 hex digits>`).'),
    (Name: 'origin'; ValueKind: mvkString; Requirement: mrConditional;
      DefaultValue: 'identity'; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: True; Description: 'Origin contact URL; required when '
      + 'identity is omitted.'),
    (Name: 'mirrors'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: True; Description: 'Mirror contact URLs, tried in order '
      + 'before the origin.'),
    (Name: 'include'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscAllManifests;
      InvalidPolicy: mipSkipInvalidItems; NonEmpty: False;
      Description: 'Workspace discovery globs.'),
    (Name: 'exclude'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscAllManifests;
      InvalidPolicy: mipSkipInvalidItems; NonEmpty: False;
      Description: 'Workspace exclusion globs.'),
    (Name: '<name>'; ValueKind: mvkStringOrTable; Requirement: mrOptional;
      DefaultValue: ''; Scope: mscAllManifests;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Named entry; build.source enables single-entry shorthand.'),
    (Name: 'source'; ValueKind: mvkString; Requirement: mrConditional;
      DefaultValue: ''; Scope: mscAllManifests;
      InvalidPolicy: mipIgnoreAsAbsent; NonEmpty: False;
      Description: 'Compiler entry-point path.'),
    (Name: 'output'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'source path without extension; shorthand: '
      + 'build/<package name>'; Scope: mscAllManifests;
      InvalidPolicy: mipIgnoreAsAbsent; NonEmpty: False;
      Description: 'Published path. Without an extension in its name, a '
      + 'library gets the target''s prefix and ending.'),
    (Name: 'kind'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'program'; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: True; Description: '`program` or `library`, which builds a '
      + 'shared library.'),
    (Name: 'interface-version'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'none'; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: True;
      Description: 'Version in a library''s derived file name.'),
    (Name: 'install-name'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: '`@rpath/` and the file name'; Scope: mscRootOnly;
      InvalidPolicy: mipError; NonEmpty: True;
      Description: 'Name a library records for itself on macOS.'),
    (Name: 'soname'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'the file name'; Scope: mscRootOnly;
      InvalidPolicy: mipError; NonEmpty: True;
      Description: 'Name a library records for itself on Linux and BSD.'),
    (Name: 'depends'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscAllManifests;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Prerequisite build-entry names.'),
    (Name: 'default'; ValueKind: mvkBoolean; Requirement: mrOptional;
      DefaultValue: 'true'; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: False; Description: 'false leaves the entry out of a build '
      + 'that names no entries.'),
    (Name: 'flags'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: True; Description: 'Ordered compiler-driver arguments.'),
    (Name: 'compiler'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: '[compiler].default'; Scope: mscRootOnly;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Named compiler-profile override.'),
    (Name: 'target'; ValueKind: mvkTable; Requirement: mrOptional;
      DefaultValue: 'compiler native target'; Scope: mscRootOnly;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Explicit target tuple.'),
    (Name: 'prebuild'; ValueKind: mvkTable; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscRootOnly;
      InvalidPolicy: mipIgnoreAsAbsent; NonEmpty: False;
      Description: 'Per-entry prebuild command map.'),
    (Name: 'postbuild'; ValueKind: mvkTable; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscRootOnly;
      InvalidPolicy: mipIgnoreAsAbsent; NonEmpty: False;
      Description: 'Per-entry postbuild command map.'),
    (Name: 'os'; ValueKind: mvkString; Requirement: mrRequired;
      DefaultValue: ''; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: True; Description: 'Target operating system.'),
    (Name: 'architecture'; ValueKind: mvkString; Requirement: mrRequired;
      DefaultValue: ''; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: True; Description: 'Target architecture.'),
    (Name: 'abi'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: False; Description: 'Optional target ABI.'),
    (Name: 'environment'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: False; Description: 'Optional target execution environment.'),
    (Name: 'default'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'host default'; Scope: mscRootOnly;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Default profile name.'),
    (Name: 'profiles'; ValueKind: mvkTable; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: False; Description: 'Named compiler-profile map.'),
    (Name: 'driver'; ValueKind: mvkString; Requirement: mrRequired;
      DefaultValue: ''; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: True; Description: 'Built-in or external driver identity.'),
    (Name: 'command'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'driver default'; Scope: mscRootOnly;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Direct compiler command.'),
    (Name: 'args'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: False; Description: 'Ordered command arguments.'),
    (Name: 'version'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: MANIFEST_DEFAULT_COMPILER_VERSION; Scope: mscRootOnly;
      InvalidPolicy: mipError; NonEmpty: True;
      Description: 'Compiler version constraint.'),
    (Name: 'inputs'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: True;
      Description: 'Files and directories the command reads that the '
        + 'reusable-result fingerprint must cover.'),
    (Name: PROGRAM_INDEPENDENT_KEY; ValueKind: mvkBoolean; Requirement: mrOptional;
      DefaultValue: 'false'; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: False;
      Description: 'The command compiles every program with the same options, '
        + 'so test programs can share compiled units.'),
    (Name: 'output'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscAllManifests;
      InvalidPolicy: mipIgnoreAsAbsent; NonEmpty: False;
      Description: 'Generated include path.'),
    (Name: 'prefix'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: MANIFEST_DEFAULT_VERSION_PREFIX; Scope: mscAllManifests;
      InvalidPolicy: mipIgnoreAsAbsent; NonEmpty: False;
      Description: 'Generated constant prefix.'),
    (Name: 'constant-only'; ValueKind: mvkBoolean; Requirement: mrOptional;
      DefaultValue: 'false'; Scope: mscAllManifests;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Write only the version declaration inside an existing const section, without a build date.'),
    (Name: 'modules-dir'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'toolkit default'; Scope: mscAllManifests;
      InvalidPolicy: mipIgnoreAsAbsent; NonEmpty: False;
      Description: 'Installed-module directory override.'),
    (Name: 'archives-dir'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'toolkit default'; Scope: mscAllManifests;
      InvalidPolicy: mipIgnoreAsAbsent; NonEmpty: False;
      Description: 'Archive-cache directory override.'),
    (Name: 'tmp-dir'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'toolkit default'; Scope: mscAllManifests;
      InvalidPolicy: mipIgnoreAsAbsent; NonEmpty: False;
      Description: 'Private temporary directory override.'),
    (Name: 'sessions-dir'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'toolkit default'; Scope: mscAllManifests;
      InvalidPolicy: mipIgnoreAsAbsent; NonEmpty: False;
      Description: 'Private compiler-session directory override.'),
    (Name: 'cfg-file'; ValueKind: mvkString; Requirement: mrOptional;
      DefaultValue: 'toolkit default'; Scope: mscAllManifests;
      InvalidPolicy: mipIgnoreAsAbsent; NonEmpty: False;
      Description: 'Compiler response-file override.'),
    (Name: 'include'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscAllManifests;
      InvalidPolicy: mipSkipInvalidItems; NonEmpty: False;
      Description: 'Formatter-scope additions.'),
    (Name: 'exclude'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscAllManifests;
      InvalidPolicy: mipSkipInvalidItems; NonEmpty: False;
      Description: 'Formatter-scope subtraction.'),
    (Name: 'sort-uses'; ValueKind: mvkBoolean; Requirement: mrOptional;
      DefaultValue: 'same as group-uses, otherwise false'; Scope: mscAllManifests;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Alphabetise eligible uses clauses within each group. Changing unit order can change program behavior.'),
    (Name: 'group-uses'; ValueKind: mvkBoolean; Requirement: mrOptional;
      DefaultValue: 'same as sort-uses, otherwise false'; Scope: mscAllManifests;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Group platform, compiler library, package and project units. Comments or directives preserve order.'),
    (Name: 'include'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscAllManifests;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Analysis-scope additions.'),
    (Name: 'exclude'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscAllManifests;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Analysis-scope subtraction.'),
    (Name: 'rulesets'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscRootOnly;
      InvalidPolicy: mipError; NonEmpty: True;
      Description: 'Local ruleset paths or builtin:recommended. No implicit rules.'),
    (Name: 'inherit'; ValueKind: mvkBoolean; Requirement: mrOptional;
      DefaultValue: 'true'; Scope: mscRootOnly;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Apply root lint policy to this workspace.'),
    (Name: 'severity'; ValueKind: mvkTable; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscRootOnly;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Map quoted ruleset.rule identifiers to info, warning, error or off.'),
    (Name: 'paths'; ValueKind: mvkTable; Requirement: mrOptional;
      DefaultValue: 'unset'; Scope: mscAllManifests;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: PathMatchDescription),
    (Name: 'max-routine-cyclomatic'; ValueKind: mvkInteger;
      Requirement: mrOptional; DefaultValue: 'unset';
      Scope: mscAllManifests; InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Non-negative routine cyclomatic limit.'),
    (Name: 'max-routine-cognitive'; ValueKind: mvkInteger;
      Requirement: mrOptional; DefaultValue: 'unset';
      Scope: mscAllManifests; InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Non-negative routine cognitive limit.'),
    (Name: 'max-file-cyclomatic'; ValueKind: mvkInteger;
      Requirement: mrOptional; DefaultValue: 'unset';
      Scope: mscAllManifests; InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Non-negative file cyclomatic limit.'),
    (Name: 'max-file-cognitive'; ValueKind: mvkInteger;
      Requirement: mrOptional; DefaultValue: 'unset';
      Scope: mscAllManifests; InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Non-negative file cognitive limit.'),
    (Name: 'max-hotspot-score'; ValueKind: mvkInteger;
      Requirement: mrOptional; DefaultValue: 'unset';
      Scope: mscAllManifests; InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Integer hotspot limit from 0 to 100.'),
    (Name: 'exclude'; ValueKind: mvkBoolean; Requirement: mrOptional;
      DefaultValue: 'inherit'; Scope: mscAllManifests;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: PathExcludeDescription),
    (Name: 'paths'; ValueKind: mvkTable; Requirement: mrOptional;
      DefaultValue: 'unset'; Scope: mscAllManifests;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: PathMatchDescription),
    (Name: 'maximum-percent'; ValueKind: mvkInteger;
      Requirement: mrOptional; DefaultValue: 'unset';
      Scope: mscAllManifests; InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Integer duplication limit from 0 to 100.'),
    (Name: 'minimum-tokens'; ValueKind: mvkInteger;
      Requirement: mrOptional; DefaultValue: '100';
      Scope: mscAllManifests; InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Clone floor; minimum accepted value is 25.'),
    (Name: 'exclude'; ValueKind: mvkBoolean; Requirement: mrOptional;
      DefaultValue: 'inherit'; Scope: mscAllManifests;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: PathExcludeDescription),
    (Name: 'bail'; ValueKind: mvkInteger; Requirement: mrOptional;
      DefaultValue: '0'; Scope: mscAllManifests;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Non-negative failure count; zero runs the full queue.'),
    (Name: 'flags'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: True; Description: 'Ordered test compiler arguments.'),
    (Name: 'timeout-seconds'; ValueKind: mvkInteger; Requirement: mrOptional;
      DefaultValue: '0'; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: False;
      Description: 'Longest run of one test program, and of each postbuild command; '
        + 'zero sets no limit.'),
    (Name: 'fail-on-leftovers'; ValueKind: mvkBoolean;
      Requirement: mrOptional; DefaultValue: 'false'; Scope: mscRootOnly;
      InvalidPolicy: mipError; NonEmpty: False;
      Description: 'Fail a test program that leaves anything in its '
      + 'temporary directory.'),
    (Name: 'postbuild'; ValueKind: mvkTable; Requirement: mrOptional;
      DefaultValue: 'none'; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: False; Description: 'Commands to run on each test program '
      + 'after linking and before its run.'),
    (Name: '<name>'; ValueKind: mvkStringOrTable; Requirement: mrOptional;
      DefaultValue: ''; Scope: mscRootOnly; InvalidPolicy: mipError;
      NonEmpty: False; Description: 'One lifecycle hook.'),
    (Name: 'inputs'; ValueKind: mvkStringArray; Requirement: mrConditional;
      DefaultValue: 'empty'; Scope: mscAllManifests; InvalidPolicy: mipError;
      NonEmpty: True; Description: 'Non-empty staleness input globs.'),
    (Name: 'output'; ValueKind: mvkString; Requirement: mrConditional;
      DefaultValue: 'empty'; Scope: mscAllManifests; InvalidPolicy: mipError;
      NonEmpty: False; Description: 'Staleness output, paired with inputs.'),
    (Name: 'command'; ValueKind: mvkString; Requirement: mrRequiredDomain;
      DefaultValue: ''; Scope: mscAllManifests;
      InvalidPolicy: mipDomainError;
      NonEmpty: True; Description: 'Direct child-process command.'),
    (Name: 'args'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'empty'; Scope: mscAllManifests; InvalidPolicy: mipError;
      NonEmpty: False; Description: 'Ordered command arguments.'),
    (Name: 'link-files'; ValueKind: mvkBoolean; Requirement: mrOptional;
      DefaultValue: 'false'; Scope: mscAllManifests; InvalidPolicy: mipError;
      NonEmpty: False;
      Description: 'Only on postbuild hooks of a build entry or [test]: '
      + 'keep the linker map and object files for the command (ADR-0077).'),
    (Name: 'programs'; ValueKind: mvkStringArray; Requirement: mrOptional;
      DefaultValue: 'every test program'; Scope: mscRootOnly;
      InvalidPolicy: mipError; NonEmpty: True;
      Description: 'Globs for the test programs to run the command on.')
  );

  RESERVED_TASK_NAMES: array[0..29] of string = (
    'install', 'add', 'patch', 'remove', 'outdated', 'update', 'build', 'deps', 'affected', 'format',
    'test', 'repair', 'registry', 'init', 'run', 'agents', 'health', 'duplication', 'lint',
    'package', 'dependencies', 'dev-dependencies', 'sources', 'workspaces', 'version',
    PROGRAM_NAME, 'analysis', 'compiler', 'generated', 'registries');

function ManifestSchemaSection(
  ASection: TLWPTManifestSchemaSection): TLWPTManifestSectionSpec;
begin
  Result := MANIFEST_SECTIONS[ASection];
  case ASection of
    mssDependencyEntry:
      Result.Description := Result.Description + ' ' + PROJECT_NAME + ' rejects the fields '
        + string.Join(', ', UNSUPPORTED_DEPENDENCY_FIELDS) + '.';
    mssCompilerProfile:
      Result.Description := Result.Description + ' ' + PROJECT_NAME + ' rejects the fields '
        + string.Join(', ', UNSUPPORTED_PROFILE_FIELDS) + '.';
  end;
end;

function ManifestSchemaField(
  AField: TLWPTManifestSchemaField): TLWPTManifestFieldSpec;
begin
  Result := MANIFEST_FIELDS[AField];
end;

function ManifestSectionField(const ASection: TLWPTManifestSchemaSection;
  const AField: TLWPTManifestSchemaField): TLWPTManifestFieldSpec;
begin
  Result := ManifestSchemaField(AField);
  if (ASection in [mssHealthPath, mssDuplicationPath])
    and not (AField in [msfHealthPathExclude, msfDuplicationPathExclude]) then
    Result.DefaultValue := 'inherit';
end;

function ManifestValueKindText(AKind: TLWPTManifestValueKind): string;
begin
  case AKind of
    mvkString: Result := 'string';
    mvkInteger: Result := 'integer';
    mvkBoolean: Result := 'boolean';
    mvkStringArray: Result := 'array of strings';
    mvkTable: Result := 'table';
    mvkStringOrTable: Result := 'string or table';
  end;
end;

function ManifestInvalidPolicyText(
  APolicy: TLWPTManifestInvalidPolicy): string;
begin
  case APolicy of
    mipError: Result := 'invalid values are errors';
    mipDomainError: Result := 'invalid values are errors';
    mipIgnoreAsAbsent: Result := 'invalid values are ignored as absent';
    mipSkipInvalidItems: Result := 'invalid values and items are skipped';
  end;
end;

function ManifestUnknownKeyPolicyText(
  APolicy: TLWPTManifestUnknownKeyPolicy): string;
begin
  case APolicy of
    mukAnyName: Result := 'keys are names of your choice';
    mukError: Result := 'unknown keys are errors in the root manifest';
  end;
end;

function ManifestScopeText(AScope: TLWPTManifestScope): string;
begin
  case AScope of
    mscAllManifests: Result := 'all manifests';
    mscRootOnly: Result := 'root manifest only';
  end;
end;

function ManifestRequirementText(
  ARequirement: TLWPTManifestRequirement): string;
begin
  case ARequirement of
    mrOptional: Result := 'optional';
    mrRequired: Result := 'required';
    mrRequiredDomain: Result := 'required';
    mrConditional: Result := 'conditional';
  end;
end;

function IsKnownManifestSection(const AName: string): Boolean;
var
  Section: TLWPTManifestSchemaSection;
  Names: string;
  Delimiter: SizeInt;
begin
  for Section := Low(TLWPTManifestSchemaSection)
    to High(TLWPTManifestSchemaSection) do
  begin
    Names := MANIFEST_SECTIONS[Section].TopLevelNames;
    while Names <> '' do
    begin
      Delimiter := Pos('|', Names);
      if Delimiter = 0 then
      begin
        if AName = Names then Exit(True);
        Names := '';
      end
      else
      begin
        if AName = Copy(Names, 1, Delimiter - 1) then Exit(True);
        Delete(Names, 1, Delimiter);
      end;
    end;
  end;
  Result := False;
end;

function IsReservedManifestTaskName(const AName: string): Boolean;
var
  NameIndex: Integer;
begin
  for NameIndex := Low(RESERVED_TASK_NAMES) to High(RESERVED_TASK_NAMES) do
    if SameText(AName, RESERVED_TASK_NAMES[NameIndex]) then Exit(True);
  Result := False;
end;

function NodeMatchesKind(ANode: TTOMLNode;
  AKind: TLWPTManifestValueKind): Boolean;
begin
  case AKind of
    mvkString: Result := TomlIsString(ANode);
    mvkInteger: Result := TomlIsInt(ANode);
    mvkBoolean: Result := (ANode.Kind = tnkScalar) and (ANode.ScalarKind = tskBool);
    mvkStringArray: Result := TomlIsArray(ANode);
    mvkTable: Result := TomlIsTable(ANode);
    mvkStringOrTable: Result := TomlIsString(ANode) or TomlIsTable(ANode);
  end;
end;

function ExpectedValueText(AKind: TLWPTManifestValueKind): string;
begin
  case AKind of
    mvkInteger,
    mvkStringArray: Result := 'an ' + ManifestValueKindText(AKind);
  else
    Result := 'a ' + ManifestValueKindText(AKind);
  end;
end;

procedure ValidateFieldValue(ANode: TTOMLNode;
  AField: TLWPTManifestSchemaField; const APath: string;
  AIsRoot: Boolean);
var
  FieldSpec: TLWPTManifestFieldSpec;
  ItemIndex: Integer;
begin
  FieldSpec := MANIFEST_FIELDS[AField];
  if (FieldSpec.Scope = mscRootOnly) and not AIsRoot then Exit;
  if ANode = nil then
  begin
    if FieldSpec.Requirement = mrRequired then
      raise EManifestError.CreateFmt('%s is required', [APath]);
    Exit;
  end;
  if not NodeMatchesKind(ANode, FieldSpec.ValueKind) then
  begin
    if FieldSpec.InvalidPolicy = mipError then
      raise EManifestError.CreateFmt('%s must be %s',
        [APath, ExpectedValueText(FieldSpec.ValueKind)]);
    Exit;
  end;
  if (FieldSpec.ValueKind = mvkString) and FieldSpec.NonEmpty
    and (FieldSpec.Requirement <> mrRequiredDomain)
    and (ANode.ScalarText = '') then
    raise EManifestError.CreateFmt('%s must not be empty', [APath]);
  if FieldSpec.ValueKind <> mvkStringArray then Exit;
  if FieldSpec.InvalidPolicy <> mipError then Exit;
  for ItemIndex := 0 to ANode.Items.Count - 1 do
  begin
    if not TomlIsString(ANode.Items[ItemIndex]) then
      raise EManifestError.CreateFmt('%s[%d] must be a string',
        [APath, ItemIndex]);
    if FieldSpec.NonEmpty and (ANode.Items[ItemIndex].ScalarText = '') then
      raise EManifestError.CreateFmt('%s[%d] must not be empty',
        [APath, ItemIndex]);
  end;
end;

function FieldIsDeclared(AField: TLWPTManifestSchemaField;
  const AName: string): Boolean;
begin
  Result := (MANIFEST_FIELDS[AField].Name = AName)
    and (AName <> '<name>');
end;

{ Manifest parsing explains these keys better than a list of the known. }
function HasItsOwnError(const ASection: TLWPTManifestSchemaSection;
  const AName: string): Boolean;

  function IsOneOf(const ANames: array of string): Boolean;
  var
    Name: string;
  begin
    for Name in ANames do
      if Name = AName then Exit(True);
    Result := False;
  end;

begin
  case ASection of
    mssDependencyEntry: Result := IsOneOf(UNSUPPORTED_DEPENDENCY_FIELDS);
    mssCompilerProfile: Result := IsOneOf(UNSUPPORTED_PROFILE_FIELDS);
  else
    Result := False;
  end;
end;

function FieldNames(const ASection: TLWPTManifestSchemaSection): string;
var
  Field: TLWPTManifestSchemaField;
begin
  Result := '';
  for Field := MANIFEST_SECTIONS[ASection].FirstField
    to MANIFEST_SECTIONS[ASection].LastField do
  begin
    if Result <> '' then Result := Result + ', ';
    Result := Result + MANIFEST_FIELDS[Field].Name;
  end;
end;

procedure ValidateTableFields(ANode: TTOMLNode;
  ASection: TLWPTManifestSchemaSection; const APath: string;
  AIsRoot: Boolean);
var
  SectionSpec: TLWPTManifestSectionSpec;
  Field: TLWPTManifestSchemaField;
  Pair: TTOMLNodeMap.TKeyValuePair;
  Known: Boolean;
begin
  if not TomlIsTable(ANode) then Exit;
  SectionSpec := MANIFEST_SECTIONS[ASection];
  for Field := SectionSpec.FirstField to SectionSpec.LastField do
    if MANIFEST_FIELDS[Field].Name <> '<name>' then
      ValidateFieldValue(TomlGet(ANode, MANIFEST_FIELDS[Field].Name), Field,
        APath + '.' + MANIFEST_FIELDS[Field].Name, AIsRoot);
  { A dependency can be written for a newer version that knows more keys. }
  if not AIsRoot or (SectionSpec.UnknownKeyPolicy <> mukError) then Exit;
  for Pair in ANode.Children do
  begin
    Known := False;
    for Field := SectionSpec.FirstField to SectionSpec.LastField do
      if FieldIsDeclared(Field, Pair.Key) then
      begin
        Known := True;
        Break;
      end;
    if not Known and not HasItsOwnError(ASection, Pair.Key) then
      raise EManifestError.CreateFmt(
        '%s has unknown field "%s". Known fields: %s',
        [APath, Pair.Key, FieldNames(ASection)]);
  end;
end;

function ValidateSectionNode(ARoot: TTOMLNode; const AName: string;
  ASection: TLWPTManifestSchemaSection; AIsRoot: Boolean): TTOMLNode;
var
  SectionSpec: TLWPTManifestSectionSpec;
begin
  Result := TomlGet(ARoot, AName);
  if Result = nil then Exit;
  SectionSpec := MANIFEST_SECTIONS[ASection];
  if (SectionSpec.Scope = mscRootOnly) and not AIsRoot then Exit(nil);
  if TomlIsTable(Result) then Exit;
  if SectionSpec.InvalidPolicy = mipError then
    raise EManifestError.CreateFmt('[%s] must be a table', [AName]);
  Result := nil;
end;

procedure ValidateDependencySection(const ARoot: TTOMLNode;
  const ASection: TLWPTManifestSchemaSection; const AIsRoot: Boolean);
var
  Section: string;
  Node: TTOMLNode;
  Pair: TTOMLNodeMap.TKeyValuePair;
begin
  Section := MANIFEST_SECTIONS[ASection].TopLevelNames;
  Node := ValidateSectionNode(ARoot, Section, ASection, AIsRoot);
  if not TomlIsTable(Node) then Exit;
  for Pair in Node.Children do
    if TomlIsTable(Pair.Value) then
      ValidateTableFields(Pair.Value, mssDependencyEntry,
        Section + '.' + Pair.Key, AIsRoot)
    else
      ValidateFieldValue(Pair.Value, MANIFEST_SECTIONS[ASection].FirstField,
        Section + '.' + Pair.Key, AIsRoot);
end;

procedure ValidatePathPolicies(const ANode: TTOMLNode;
  const ASection: TLWPTManifestSchemaSection; const APath: string;
  const AIsRoot: Boolean);
var
  Paths: TTOMLNode;
  Pair: TTOMLNodeMap.TKeyValuePair;
  Pattern, LabelPath: string;
begin
  Paths := TomlGet(ANode, 'paths');
  if not TomlIsTable(Paths) then Exit;
  for Pair in Paths.Children do
  begin
    Pattern := StringReplace(Pair.Key, '\', '/', [rfReplaceAll]);
    LabelPath := APath + '.paths."' + Pair.Key + '"';
    if (Trim(Pattern) = '') or (Pattern[1] = '/')
       or ((Length(Pattern) >= 2) and (Pattern[2] = ':'))
       or (Pos('/../', '/' + Pattern + '/') > 0)
       or (Pos('/./', '/' + Pattern + '/') > 0)
       or (Pos('//', Pattern) > 0) then
      raise EManifestError.CreateFmt(
        '%s must be relative to the declaring manifest', [LabelPath]);
    if not TomlIsTable(Pair.Value) then
      raise EManifestError.CreateFmt('%s must be a table', [LabelPath]);
    ValidateTableFields(Pair.Value, ASection, LabelPath, AIsRoot);
  end;
end;

procedure ValidateHookMap(ANode: TTOMLNode; const APath: string;
  AIsRoot: Boolean;
  const AEntry: TLWPTManifestSchemaSection = mssHookEntry);
var
  Pair: TTOMLNodeMap.TKeyValuePair;
begin
  { A locked dependency can still carry scripts from an older CLI.
    Only the project being built owns these commands. }
  if not AIsRoot then Exit;
  if not TomlIsTable(ANode) then Exit;
  for Pair in ANode.Children do
  begin
    if not NodeMatchesKind(Pair.Value, mvkStringOrTable) then
      raise EManifestError.CreateFmt('%s.%s must be string or table',
        [APath, Pair.Key]);
    if TomlIsTable(Pair.Value) then
      ValidateTableFields(Pair.Value, AEntry,
        APath + '.' + Pair.Key, AIsRoot);
  end;
end;

procedure ValidateManifestStructure(ARoot: TTOMLNode; AIsRoot: Boolean);
const
  HOOK_SECTION_NAMES: array[0..5] of string = (
    'preinstall', 'postinstall', 'prebuild', 'postbuild', 'pretest',
    'posttest');
var
  Node, Entries, EntryNode: TTOMLNode;
  Pair: TTOMLNodeMap.TKeyValuePair;
  HookIndex: Integer;
begin
  Node := ValidateSectionNode(ARoot, 'package', mssPackage, AIsRoot);
  ValidateTableFields(Node, mssPackage, 'package', AIsRoot);

  Node := ValidateSectionNode(ARoot, 'sources', mssSources, AIsRoot);
  if TomlIsTable(Node) then
    for Pair in Node.Children do
      if TomlIsTable(Pair.Value) then
        ValidateTableFields(Pair.Value, mssSourceEntry,
          'sources.' + Pair.Key, AIsRoot);

  Node := ValidateSectionNode(ARoot, 'registries', mssRegistries, AIsRoot);
  ValidateTableFields(Node, mssRegistries, 'registries', AIsRoot);
  if TomlIsTable(Node) then
    for Pair in Node.Children do
      if TomlIsTable(Pair.Value) then
        ValidateTableFields(Pair.Value, mssRegistryEntry,
          'registries.' + Pair.Key, AIsRoot);

  ValidateDependencySection(ARoot, mssDependencies, AIsRoot);
  ValidateDependencySection(ARoot, mssDevDependencies, AIsRoot);

  Node := ValidateSectionNode(ARoot, 'workspaces', mssWorkspaces, AIsRoot);
  ValidateTableFields(Node, mssWorkspaces, 'workspaces', AIsRoot);

  Node := ValidateSectionNode(ARoot, 'analysis', mssAnalysis, AIsRoot);
  ValidateTableFields(Node, mssAnalysis, 'analysis', AIsRoot);
  Node := ValidateSectionNode(ARoot, 'lint', mssLint, AIsRoot);
  if TomlIsTable(Node) and (TomlGet(Node, 'command') <> nil) then
    raise EManifestError.Create(
      'section [lint] shadows the built-in subcommand. Rename the section to [check-style] '
      + 'and use [lint] for lint rules.');
  ValidateTableFields(Node, mssLint, 'lint', AIsRoot);
  Node := ValidateSectionNode(ARoot, 'health', mssHealth, AIsRoot);
  ValidateTableFields(Node, mssHealth, 'health', AIsRoot);
  ValidatePathPolicies(Node, mssHealthPath, 'health', AIsRoot);
  Node := ValidateSectionNode(ARoot, 'duplication', mssDuplication, AIsRoot);
  ValidateTableFields(Node, mssDuplication, 'duplication', AIsRoot);
  ValidatePathPolicies(Node, mssDuplicationPath, 'duplication', AIsRoot);
  Node := ValidateSectionNode(ARoot, 'test', mssTest, AIsRoot);
  ValidateTableFields(Node, mssTest, 'test', AIsRoot);
  if TomlIsTable(Node) then
    ValidateHookMap(TomlGet(Node, 'postbuild'), 'test.postbuild', AIsRoot,
      mssTestHookEntry);

  Node := ValidateSectionNode(ARoot, 'compiler', mssCompiler, AIsRoot);
  ValidateTableFields(Node, mssCompiler, 'compiler', AIsRoot);
  if TomlIsTable(Node) then
  begin
    Entries := TomlGet(Node, 'profiles');
    if TomlIsTable(Entries) then
      for Pair in Entries.Children do
      begin
        if not TomlIsTable(Pair.Value) then
          raise EManifestError.CreateFmt(
            '[compiler.profiles.%s] must be a table', [Pair.Key]);
        ValidateTableFields(Pair.Value, mssCompilerProfile,
          'compiler.profiles.' + Pair.Key, AIsRoot);
      end;
  end;

  Node := ValidateSectionNode(ARoot, 'build', mssBuild, AIsRoot);
  if TomlIsTable(Node) then
  begin
    if TomlIsString(TomlGet(Node, 'source')) then
    begin
      ValidateTableFields(Node, mssBuildEntry, 'build', AIsRoot);
      EntryNode := TomlGet(Node, 'target');
      if AIsRoot and (EntryNode <> nil) then
      begin
        if not TomlIsTable(EntryNode) then
          raise EManifestError.Create('build.target must be a table');
        ValidateTableFields(EntryNode, mssBuildTarget, 'build.target',
          AIsRoot);
      end;
      ValidateHookMap(TomlGet(Node, 'prebuild'), 'build.prebuild', AIsRoot);
      ValidateHookMap(TomlGet(Node, 'postbuild'), 'build.postbuild', AIsRoot);
    end
    else
      for Pair in Node.Children do
        if not TomlIsTable(Pair.Value) then
          ValidateFieldValue(Pair.Value, msfBuildEntry, 'build.' + Pair.Key, AIsRoot)
        else
        begin
          ValidateTableFields(Pair.Value, mssBuildEntry,
            'build.' + Pair.Key, AIsRoot);
          EntryNode := TomlGet(Pair.Value, 'target');
          if AIsRoot and (EntryNode <> nil) then
          begin
            if not TomlIsTable(EntryNode) then
              raise EManifestError.CreateFmt('build.%s.target must be a table',
                [Pair.Key]);
            ValidateTableFields(EntryNode, mssBuildTarget,
              'build.' + Pair.Key + '.target', AIsRoot);
          end;
          ValidateHookMap(TomlGet(Pair.Value, 'prebuild'),
            'build.' + Pair.Key + '.prebuild', AIsRoot);
          ValidateHookMap(TomlGet(Pair.Value, 'postbuild'),
            'build.' + Pair.Key + '.postbuild', AIsRoot);
        end;
  end;

  ValidateTableFields(ValidateSectionNode(ARoot, 'version', mssVersion,
    AIsRoot), mssVersion, 'version', AIsRoot);
  ValidateTableFields(ValidateSectionNode(ARoot, PROGRAM_NAME, mssToolkit,
    AIsRoot), mssToolkit, PROGRAM_NAME, AIsRoot);
  ValidateTableFields(ValidateSectionNode(ARoot, 'format', mssFormat,
    AIsRoot), mssFormat, 'format', AIsRoot);

  if AIsRoot then
  begin
    for HookIndex := Low(HOOK_SECTION_NAMES) to High(HOOK_SECTION_NAMES) do
    begin
      Node := ValidateSectionNode(ARoot, HOOK_SECTION_NAMES[HookIndex],
        mssLifecycleHooks, True);
      ValidateHookMap(Node, HOOK_SECTION_NAMES[HookIndex], True);
    end;
    for Pair in ARoot.Children do
      if not IsKnownManifestSection(Pair.Key)
        and TomlIsTable(Pair.Value)
        and ((TomlGet(Pair.Value, 'command') <> nil)
          or (TomlGet(Pair.Value, 'script') <> nil)) then
        ValidateTableFields(Pair.Value, mssRunTask, Pair.Key, True);
  end;
end;

end.
