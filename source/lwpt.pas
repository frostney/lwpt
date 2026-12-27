{ LWPT — lightweight Pascal toolkit.

  One executable with commands sharing a common core (manifest,
  TOML, resolver, cfg emitter):
    init      start a new project or adopt a manifest or Pascal program
    install   resolve + fetch dependencies, write lwpt.lock + lwpt.cfg
    add       add a dependency to lwpt.toml + install it (ADR-0019)
    patch     edit a private copy and capture a dependency patch (ADR-0064)
    remove    remove dependencies from lwpt.toml + prune their modules
    outdated  compare locked git-host deps to advertised tags (ADR-0039)
    update    bump constraints + reinstall newer git-host deps (ADR-0039)
    build     compile manifest [build] entries
    deps      inspect Pascal units and includes (ADR-0060)
    format    format identifiers and whitespace (--check to verify only)
    lint      apply explicitly configured Pascal lint rules
    duplication report manifest-scoped Type-2 Pascal token clones
    test      discover + compile + run *.Test.pas files
    repair    recover project and shared-cache residue
    run       invoke a user-declared run task (or alias a subcommand)
    health    report Pascal complexity and optional Git hotspots
    agents    write/verify the AGENTS.md pointers to this help, or
              print the manifest schema (ADR-0075)
    registry  initialize, serve, or accept publication on a self-hosted
              origin, or publish to one (ADR-0043, ADR-0049)

  earlier (ADR-0015) there was an eighth subcommand, `export`, which
  extruded the embedded TestingPascalLibrary blob into the consumer's
  modules dir. The testing framework now lives in the `testing`
  workspace package and is consumed via `lwpt install` like any other
  dep; the export subcommand + its embedded-blob plumbing are gone.

  CLI: the CLI namespace (CLI.Parser, CLI.Options, CLI.Help,
  CLI.Subcommands, CLI.Prompts) lives in the `cli` workspace package
  under packages/cli/source/. Per ADR-0017, LWPT is canonical for that
  package; the dispatch + prompts units are LWPT-original additions
  to the namespace. }
program lwpt;

{$I Shared.inc}

uses
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  Classes,
  SysUtils,

  CLI.Options,
  CLI.Parser,
  CLI.Subcommands,
  LWPT.BuildRequest,
  LWPT.Command.Add,
  LWPT.Command.Agents,
  LWPT.Command.Build,
  LWPT.ProgramProcess,
  LWPT.Command.Affected,
  LWPT.Command.Deps,
  LWPT.Command.Duplication,
  LWPT.Command.Format,
  LWPT.Command.Health,
  LWPT.Command.Init,
  LWPT.Command.Install,
  LWPT.Command.Lint,
  LWPT.Command.Outdated,
  LWPT.Command.Patch,
  LWPT.Command.Remove,
  LWPT.Command.Registry,
  LWPT.Command.Update,
  LWPT.Command.Repair,
  LWPT.Command.Run,
  LWPT.Command.Selection,
  LWPT.Command.Testing,
  LWPT.Command.Watch,
  LWPT.Core,
  LWPT.OutputRenderer,
  LWPT.ProcessTree,
  LWPT.Registry.Publish,
  LWPT.Registry.Store;

const
  MILLISECONDS_PER_CENTISECOND = 10;
  CENTISECONDS_PER_SECOND = 100;

var
  OutputRenderer : TLWPTOutputRenderer;
  WatchDispatched: Boolean;

function FormatElapsedMilliseconds(const AMilliseconds: QWord): string;
var
  TotalCentiseconds, Seconds, Centiseconds : QWord;
  CentisecondsText : string;
begin
  TotalCentiseconds := (AMilliseconds
    + (MILLISECONDS_PER_CENTISECOND div 2))
    div MILLISECONDS_PER_CENTISECOND;
  Seconds := TotalCentiseconds div CENTISECONDS_PER_SECOND;
  Centiseconds := TotalCentiseconds mod CENTISECONDS_PER_SECOND;
  CentisecondsText := IntToStr(Centiseconds);
  if Length(CentisecondsText) = 1 then
    CentisecondsText := '0' + CentisecondsText;
  Result := IntToStr(Seconds) + '.' + CentisecondsText + 's';
end;

procedure ReportCommandCompletion(
  const ACompletion: TSubcommandCompletion);
var
  StatusText : string;
  WasSilent : Boolean;
begin
  if WatchDispatched then Exit;
  WasSilent := Assigned(OutputRenderer) and OutputRenderer.Capturing;
  if WasSilent then
    OutputRenderer.FinishSilent(ACompletion.ExitCode,
      ACompletion.ElapsedMilliseconds);
  Flush(Output);
  if ACompletion.ExitCode = 0 then
    StatusText := 'completed in '
  else
    StatusText := 'failed after ';
  if (ACompletion.ExitCode = 0) and WasSilent then
  begin
    { A command whose result is one outcome line (registry publish,
      issue-token) prints only that line when silent. }
    if not OutputRenderer.OutcomeWritten then
      WriteLn(Output, PROGRAM_NAME, ' ', ACompletion.CommandName, ': ',
        StatusText, FormatElapsedMilliseconds(ACompletion.ElapsedMilliseconds));
  end
  else
    WriteLn(ErrOutput, PROGRAM_NAME, ' ', ACompletion.CommandName, ': ',
      StatusText, FormatElapsedMilliseconds(ACompletion.ElapsedMilliseconds));
end;

function ErrPrefix(const ASubcommand: string): string; inline;
begin
  Result := PROGRAM_NAME + ' ' + ASubcommand + ': ';
end;

{ A failed command's message goes to standard error, which is unbuffered,
  while standard output written to a pipe or file stays buffered. Flushing
  first keeps the message whole and after the progress lines it follows,
  so a log that merges both streams reads in order. }
procedure ReportCommandError(const ASubcommand, AMessage: string);
begin
  Flush(Output);
  WriteLn(ErrOutput, ErrPrefix(ASubcommand), AMessage);
end;

function RejectUnexpectedPositionals(const ASubcommand: string;
  const APositionals: TStrings): Boolean;
begin
  Result := APositionals.Count > 0;
  if Result then
    WriteLn(ErrOutput, ErrPrefix(ASubcommand), 'unexpected argument "',
      APositionals[0], '" (', ASubcommand,
      ' takes no positional arguments)');
end;

{ Declared ahead of the handlers because HandleRun lists the aliases
  from the live registry. }
var
  Registry : TSubcommandRegistry;

function PrepareCommandOutput(const ACommandName: string;
  const AOptions: TOptionArray): string;
var
  HasAdoption, HasList, HasPreview, HasSchema, HasSilent, HasVerbose,
    HasYes: Boolean;
  OptionIndex: Integer;
begin
  Result := '';
  HasSilent := False;
  HasVerbose := False;
  HasYes := False;
  HasAdoption := False;
  HasList := False;
  HasPreview := False;
  HasSchema := False;
  for OptionIndex := 0 to High(AOptions) do
    if AOptions[OptionIndex].Present then
      if SameText(AOptions[OptionIndex].LongName, 'silent') then
        HasSilent := True
      else if SameText(AOptions[OptionIndex].LongName, 'verbose') then
        HasVerbose := True
      else if SameText(AOptions[OptionIndex].LongName, 'yes') then
        HasYes := True
      else if SameText(AOptions[OptionIndex].LongName, 'list') then
        HasList := True
      else if SameText(AOptions[OptionIndex].LongName, 'preview') then
        HasPreview := True
      else if SameText(AOptions[OptionIndex].LongName, 'schema') then
        HasSchema := True
      else if SameText(AOptions[OptionIndex].LongName, 'adopt')
           or SameText(AOptions[OptionIndex].LongName, 'from') then
        HasAdoption := True;
  if HasSilent and HasPreview then
    Exit('--silent cannot be combined with --preview');
  if HasSilent and HasList then
    Exit('--silent cannot be combined with --list');
  if HasSilent and HasSchema then
    Exit('--silent cannot be combined with --schema');
  if HasSilent and HasVerbose then
    Exit('--silent cannot be combined with --verbose');
  if not HasSilent then Exit;
  if SameText(ACommandName, 'init') and not (HasYes or HasAdoption) then
    Exit('--silent requires --yes, --adopt or --from for non-interactive init');
  try
    OutputRenderer.BeginSilent(ACommandName);
  except
    on E: Exception do
      Result := 'cannot start silent mode: ' + E.Message;
  end;
end;

{ --- install ------------------------------------------------------------- }
function HandleInstall(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
var
  Frozen, Offline, AcceptMovedTags, Preview, JSON: Boolean;
  Name: string;
  i : Integer;
begin
  if RejectUnexpectedPositionals('install', APositionals) then Exit(1);
  Name := '';
  Preview := False;
  JSON := False;
  Frozen := False;
  Offline := False;
  AcceptMovedTags := False;
  for i := 0 to High(AOptions) do
    if SameText(AOptions[i].LongName, 'frozen')
       and AOptions[i].Present then
      Frozen := True
    else if SameText(AOptions[i].LongName, 'offline')
       and AOptions[i].Present then
      Offline := True
    else if SameText(AOptions[i].LongName, 'accept-moved-tags')
       and AOptions[i].Present then
      AcceptMovedTags := True
    else if AOptions[i].Present and SameText(AOptions[i].LongName, 'json') then
      JSON := True
    else if AOptions[i].Present and SameText(AOptions[i].LongName, 'preview') then
    begin
      Preview := True;
      Name := TStringOption(AOptions[i]).ValueOr('');
    end;
  if JSON and not Preview then
  begin
    WriteLn(ErrOutput, ErrPrefix('install'), '--json requires --preview');
    Exit(1);
  end;
  if Preview and ((Trim(Name) = '') or Frozen or Offline or AcceptMovedTags) then
  begin
    WriteLn(ErrOutput, ErrPrefix('install'),
      '--preview requires a dependency name and accepts only --json');
    Exit(1);
  end;
  if Frozen and Offline then
  begin
    WriteLn(ErrOutput, ErrPrefix('install'),
      '--offline cannot be combined with --frozen');
    Exit(1);
  end;
  { Frozen and offline never list refs, so there is no moved tag to accept;
    refusing the combination keeps the acceptance an explicit online act. }
  if AcceptMovedTags and (Frozen or Offline) then
  begin
    WriteLn(ErrOutput, ErrPrefix('install'),
      '--accept-moved-tags cannot be combined with --frozen or --offline');
    Exit(1);
  end;
  try
    if Preview then CmdInstallPreview(MANIFEST_FILE, Name, JSON)
    else CmdInstall(MANIFEST_FILE, Frozen, Offline, AcceptMovedTags);
    Result := 0;
  except
    on E: Exception do
    begin
      ReportCommandError('install', E.Message);
      Result := 1;
    end;
  end;
end;

{ --- add (ADR-0019) ------------------------------------------------------ }
function HandleAdd(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
var
  NameOverride : string;
  Development: Boolean;
  i : Integer;
begin
  if APositionals.Count <> 1 then
  begin
    WriteLn(ErrOutput, ErrPrefix('add'),
      'expected exactly one <source[@version]> argument');
    Exit(1);
  end;
  NameOverride := '';
  Development := False;
  for i := 0 to High(AOptions) do
    if SameText(AOptions[i].LongName, 'name')
       and (AOptions[i] is TStringOption) then
      NameOverride := TStringOption(AOptions[i]).ValueOr('')
    else if SameText(AOptions[i].LongName, 'dev') and AOptions[i].Present then
      Development := True;
  try
    CmdAdd(MANIFEST_FILE, APositionals[0], NameOverride, Development);
    Result := 0;
  except
    on E: Exception do
    begin
      ReportCommandError('add', E.Message);
      Result := 1;
    end;
  end;
end;

function HandlePatch(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
var
  Commit: Boolean;
  I: Integer;
begin
  if APositionals.Count <> 1 then
  begin
    WriteLn(ErrOutput, ErrPrefix('patch'), 'expected exactly one dependency name');
    Exit(1);
  end;
  Commit := False;
  for I := 0 to High(AOptions) do
    if SameText(AOptions[I].LongName, 'commit') then Commit := AOptions[I].Present;
  try
    CmdPatch(MANIFEST_FILE, APositionals[0], Commit);
    Result := 0;
  except
    on E: Exception do
    begin
      ReportCommandError('patch', E.Message);
      Result := 1;
    end;
  end;
end;

{ --- remove (ADR-0019) --------------------------------------------------- }
function HandleRemove(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
var
  Names : array of string;
  i : Integer;
begin
  if APositionals.Count = 0 then
  begin
    WriteLn(ErrOutput, ErrPrefix('remove'),
      'expected at least one dependency name');
    Exit(1);
  end;
  SetLength(Names, APositionals.Count);
  for i := 0 to APositionals.Count - 1 do
    Names[i] := APositionals[i];
  try
    CmdRemove(MANIFEST_FILE, Names);
    Result := 0;
  except
    on E: Exception do
    begin
      ReportCommandError('remove', E.Message);
      Result := 1;
    end;
  end;
end;

{ Listing never accepts execution flags, including explicitly supplied
  defaults. Validate before constructing any compiler or build session. }
procedure SelectionOptions(const AOptions: TOptionArray;
  out AList, AJSON: Boolean);
var
  i: Integer;
  Other: string;
begin
  AList := False;
  AJSON := False;
  Other := '';
  for i := 0 to High(AOptions) do
    if AOptions[i].Present then
    begin
      if SameText(AOptions[i].LongName, 'list') then AList := True
      else if SameText(AOptions[i].LongName, 'json') then AJSON := True
      else if Other = '' then Other := AOptions[i].LongName;
    end;
  if AJSON and not AList then
    raise ELWPTError.Create('--json requires --list');
  if AList and (Other <> '') then
    raise ELWPTError.Create('--list cannot be combined with --' + Other);
end;

{ False when the value is neither mode, which is then reported. }
function ReadMode(const AOption: TOptionBase; const ACommand: string;
  out ARelease: Boolean): Boolean;
var
  Mode: string;
begin
  Mode := LowerCase(TStringOption(AOption).ValueOr(BUILD_MODE_DEV));
  ARelease := Mode = BUILD_MODE_RELEASE;
  Result := ARelease or (Mode = BUILD_MODE_DEV);
  if not Result then
    WriteLn(ErrOutput, ErrPrefix(ACommand),
      '--mode must be "dev" or "release", got "', Mode, '"');
end;

{ --- build -------------------------------------------------------------- }
function HandleBuild(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
var
  List, JSON, Run, Watch: Boolean;
  Options: TLWPTWatchOptions;
  Requested: TStringList;
  Release, Clean, JobsPresent, UseCache, Verbose : Boolean;
  Jobs : Integer;
  EntryNames, Arguments: LWPT.Core.TStringArray;
  EntryCount: Integer;
  i : Integer;
begin
  Release := False;          { dev is the default }
  Clean   := False;
  Jobs    := 0;              { auto: bounded by graph + machine budget }
  JobsPresent := False;
  UseCache := True;
  Run := False;
  Watch := False;
  Verbose := False;
  for i := 0 to High(AOptions) do
  begin
    if SameText(AOptions[i].LongName, 'watch') and AOptions[i].Present then
      Watch := True;
    if SameText(AOptions[i].LongName, 'run') and AOptions[i].Present then
      Run := True;
    if SameText(AOptions[i].LongName, 'clean') and AOptions[i].Present then
      Clean := True;
    if SameText(AOptions[i].LongName, 'verbose')
       and AOptions[i].Present then
      Verbose := True;
    if SameText(AOptions[i].LongName, 'no-cache')
       and AOptions[i].Present then
      UseCache := False;
    if SameText(AOptions[i].LongName, 'mode')
       and not ReadMode(AOptions[i], 'build', Release) then
      Exit(1);
    if SameText(AOptions[i].LongName, 'jobs')
       and (AOptions[i] is TIntegerOption) then
    begin
      Jobs := TIntegerOption(AOptions[i]).ValueOr(0);
      JobsPresent := AOptions[i].Present;
    end;
  end;
  if JobsPresent and (Jobs < 1) then
  begin
    WriteLn(ErrOutput, ErrPrefix('build'),
      '--jobs must be a positive integer, got ', Jobs);
    Exit(1);
  end;
  EntryCount := APositionals.Count;
  if Run then Dec(EntryCount, ArgumentsAfterMarker(APositionals));
  SetLength(EntryNames, EntryCount);
  for i := 0 to High(EntryNames) do EntryNames[i] := APositionals[i];
  SetLength(Arguments, APositionals.Count - EntryCount);
  for i := 0 to High(Arguments) do Arguments[i] := APositionals[EntryCount + i];
  try
    SelectionOptions(AOptions, List, JSON);
    if List then Exit(ListBuild(MANIFEST_FILE, EntryNames, JSON));
    InstallProcessTreeSignalForwarding;
    if Watch then
    begin
      Requested := TStringList.Create;
      try
        for i := 0 to High(EntryNames) do Requested.Add(EntryNames[i]);
        Options := Default(TLWPTWatchOptions);
        Options.Kind := 'build';
        Options.Selectors := Requested;
        Options.Entries := EntryNames;
        Options.Arguments := Arguments;
        Options.ForwardedTail := ForwardedProgramTail(Length(Arguments));
        Options.Release := Release;
        Options.Clean := Clean;
        Options.Jobs := Jobs;
        Options.Verbose := Verbose;
        Options.UseCache := UseCache;
        Options.Run := Run;
        WatchDispatched := True;
        Result := CmdWatch(Options, OutputRenderer);
        Exit;
      finally
        Requested.Free;
      end;
    end;
    Result := CmdBuild(MANIFEST_FILE, EntryNames, Release, Clean, Jobs,
      Verbose, UseCache, nil, Run, Arguments, ForwardedProgramTail(Length(Arguments)));
  except
    on E: Exception do
    begin
      ReportCommandError('build', E.Message);
      Result := 1;
    end;
  end;
end;

function HandleAffected(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
var
  Options: TLWPTAffectedOptions;
begin
  try
    Options.Modified := TRepeatableOption(AOptions[0]).Values;
    Options.Added := TRepeatableOption(AOptions[1]).Values;
    Options.Deleted := TRepeatableOption(AOptions[2]).Values;
    Options.Renamed := TRepeatableOption(AOptions[3]).Values;
    Options.ExtraInputs := TRepeatableOption(AOptions[4]).Values;
    Options.FromStdin := AOptions[5].Present;
    Options.HasBase := AOptions[6].Present;
    Options.Base := TStringOption(AOptions[6]).ValueOr('');
    Options.HasHead := AOptions[7].Present;
    Options.Head := TStringOption(AOptions[7]).ValueOr('');
    Options.JSON := AOptions[8].Present;
    Result := CmdAffected(APositionals, Options);
  except
    on E: Exception do
    begin
      ReportCommandError('affected', E.Message);
      Result := 1;
    end;
  end;
end;

function HandleDeps(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
begin
  try
    Result := CmdDeps(APositionals, TRepeatableOption(AOptions[0]).Values,
      AOptions[1].Present);
  except
    on E: Exception do
    begin
      ReportCommandError('deps', E.Message);
      Result := 1;
    end;
  end;
end;

{ --- format ------------------------------------------------------------- }
function HandleFormat(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
var
  CheckOnly : Boolean;
  i : Integer;
begin
  CheckOnly := False;
  for i := 0 to High(AOptions) do
    if SameText(AOptions[i].LongName, 'check')
       and AOptions[i].Present then
      CheckOnly := True;
  try
    Result := CmdFormat(MANIFEST_FILE, CheckOnly, APositionals);
  except
    on E: Exception do
    begin
      ReportCommandError('format', E.Message);
      Result := 1;
    end;
  end;
end;

function HandleLint(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
var
  JSON: Boolean;
  Option: TOptionBase;
begin
  JSON := False;
  for Option in AOptions do
    if SameText(Option.LongName, 'json') and Option.Present then JSON := True;
  try
    Result := CmdLint(MANIFEST_FILE, APositionals, JSON);
  except
    on E: Exception do
    begin
      ReportCommandError('lint', BoundedSingleLine(E.Message, Length(E.Message)));
      Result := 1;
    end;
  end;
end;

{ --- duplication -------------------------------------------------------- }
function HandleDuplication(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
var
  Encoding: TLWPTQueryEncoding;
  JSON: Boolean;
  i: Integer;
begin
  if APositionals.Count <> 0 then
  begin
    WriteLn(ErrOutput, ErrPrefix('duplication'),
      'unexpected argument "', APositionals[0],
      '" (duplication takes no positionals, only --json)');
    Exit(1);
  end;
  JSON := False;
  for i := 0 to High(AOptions) do
    if SameText(AOptions[i].LongName, 'json') and AOptions[i].Present then
      JSON := True;
  try
    Encoding := TLWPTQueryEncoding.Create;
    try
      Encoding.Enter;
      Result := CmdDuplication(MANIFEST_FILE, JSON);
    finally
      Encoding.Free;
    end;
  except
    on E: Exception do
    begin
      ReportCommandError('duplication', E.Message);
      Result := 1;
    end;
  end;
end;

{ --- test --------------------------------------------------------------- }
function HandleTest(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
var
  List, JSON, HaveReport, Watch: Boolean;
  Options: TLWPTWatchOptions;
  Priorities: TStrings;
  ReportPath: string;
  Inventory, Release, UseCache, Verbose : Boolean;
  Jobs, Bail, i : Integer;
begin
  Priorities := nil;
  Watch := False;
  HaveReport := False;
  ReportPath := '';
  Inventory := False;
  Release := False;
  UseCache := True;
  Verbose := False;
  Jobs := 0;
  Bail := -1;
  for i := 0 to High(AOptions) do
    if SameText(AOptions[i].LongName, 'verbose')
       and AOptions[i].Present then
      Verbose := True
    else if SameText(AOptions[i].LongName, 'watch') and AOptions[i].Present then
      Watch := True
    else if SameText(AOptions[i].LongName, 'priority') and AOptions[i].Present then
      Priorities := TRepeatableOption(AOptions[i]).Values
    else if SameText(AOptions[i].LongName, 'report') and AOptions[i].Present then
    begin
      HaveReport := True;
      ReportPath := TStringOption(AOptions[i]).Value;
    end
    else if SameText(AOptions[i].LongName, 'inventory')
       and AOptions[i].Present then
      Inventory := True
    else if SameText(AOptions[i].LongName, 'no-cache')
       and AOptions[i].Present then
      UseCache := False
    else if SameText(AOptions[i].LongName, 'mode') then
    begin
      if not ReadMode(AOptions[i], 'test', Release) then Exit(1);
    end
    else if SameText(AOptions[i].LongName, 'jobs')
       and (AOptions[i] is TIntegerOption) and AOptions[i].Present then
    begin
      Jobs := TIntegerOption(AOptions[i]).Value;
      if Jobs < 1 then
      begin
        WriteLn(ErrOutput, ErrPrefix('test'),
          '--jobs must be a positive integer');
        Exit(1);
      end;
    end
    else if SameText(AOptions[i].LongName, 'bail')
       and (AOptions[i] is TIntegerOption) and AOptions[i].Present then
    begin
      Bail := TIntegerOption(AOptions[i]).Value;
      if Bail < 0 then
      begin
        WriteLn(ErrOutput, ErrPrefix('test'),
          '--bail must be a non-negative integer');
        Exit(1);
      end;
    end;
  try
    SelectionOptions(AOptions, List, JSON);
    if List then Exit(ListTests(MANIFEST_FILE, APositionals, JSON));
    if Watch and Inventory then
      raise ELWPTError.Create('--watch cannot be combined with --inventory');
    if HaveReport and Inventory then
      raise ELWPTError.Create('--report cannot be combined with --inventory');
    if HaveReport and (Trim(ReportPath) = '') then
      raise ELWPTError.Create('--report requires a file path');
    InstallProcessTreeSignalForwarding;
    if Watch then
    begin
      Options := Default(TLWPTWatchOptions);
      Options.Kind := 'test';
      Options.Selectors := APositionals;
      Options.Jobs := Jobs;
      Options.Bail := Bail;
      Options.Verbose := Verbose;
      Options.Release := Release;
      Options.UseCache := UseCache;
      Options.ReportPath := ReportPath;
      Options.Priorities := Priorities;
      WatchDispatched := True;
      Result := CmdWatch(Options, OutputRenderer);
      Exit;
    end;
    Result := CmdTest(MANIFEST_FILE, Jobs, Bail, Verbose, Inventory,
      APositionals, nil, UseCache, ReportPath, Priorities, Release);
  except
    on E: Exception do
    begin
      ReportCommandError('test', E.Message);
      Result := 1;
    end;
  end;
end;

{ --- repair ------------------------------------------------------------- }
function HandleRepair(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
begin
  if RejectUnexpectedPositionals('repair', APositionals) then Exit(1);
  try
    CmdRepair(MANIFEST_FILE);
    Result := 0;
  except
    on E: Exception do
    begin
      ReportCommandError('repair', E.Message);
      Result := 1;
    end;
  end;
end;

{ --- registry ---------------------------------------------------------- }
function HandleRegistry(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
const
  OPERATIONS = 'init, sync, verify, rotate-key, publish, issue-token, revoke-token or serve';
var
  Init: TLWPTRegistryInitOptions;
  FromKey, Packages, Actions, ExpiresDays, TokenLabel, TokenID, Operation,
    OptionName, Origin, TokenEnvironment: string;
  Index: Integer;
  ServeConfigurationPresent, FromKeyPresent, Full: Boolean;

  function TokenOption(const AName: string): Boolean;
  begin
    Result := SameText(AName, 'packages') or SameText(AName, 'actions')
      or SameText(AName, 'expires-days') or SameText(AName, 'label')
      or SameText(AName, 'token-id');
  end;

  function PublishOption(const AName: string): Boolean;
  begin
    Result := SameText(AName, 'origin') or SameText(AName, 'token-env');
  end;

  function OwnOption(const AName: string): Boolean;
  begin
    if SameText(Operation, 'publish') then
      Exit(PublishOption(AName) or SameText(AName, 'key-id')
        or SameText(AName, 'public-key') or SameText(AName, 'silent'));
    if SameText(AName, 'data-dir') or SameText(AName, 'silent') then Exit(True);
    if SameText(Operation, 'issue-token') then
      Exit(SameText(AName, 'packages') or SameText(AName, 'actions')
        or SameText(AName, 'expires-days') or SameText(AName, 'label'));
    if SameText(Operation, 'revoke-token') then
      Exit(SameText(AName, 'token-id'));
    Result := False;
  end;
begin
  if APositionals.Count > 0 then Operation := APositionals[0]
  else Operation := '';
  if SameText(Operation, 'publish') and (APositionals.Count <> 2) then
  begin
    WriteLn(ErrOutput, ErrPrefix('registry'),
      'invalid_configuration: publish expects exactly one archive path');
    Exit(1);
  end;
  if not SameText(Operation, 'publish') and (APositionals.Count <> 1) then
  begin
    WriteLn(ErrOutput, ErrPrefix('registry'),
      'expected exactly one operation: ', OPERATIONS);
    Exit(1);
  end;
  Origin := '';
  TokenEnvironment := '';
  Init := RegistryInitDefaults;
  FromKey := '';
  Packages := '';
  Actions := '';
  ExpiresDays := '';
  TokenLabel := '';
  TokenID := '';
  FromKeyPresent := False;
  ServeConfigurationPresent := False;
  Full := False;
  try
    for Index := 0 to High(AOptions) do
    begin
      OptionName := AOptions[Index].LongName;
      if AOptions[Index].Present then
      begin
        if (SameText(Operation, 'issue-token')
          or SameText(Operation, 'revoke-token')
          or SameText(Operation, 'publish'))
          and not OwnOption(OptionName) then
          raise ELWPTRegistryError.CreateStable('invalid_configuration',
            Operation + ' does not accept --' + OptionName);
        if SameText(OptionName, 'full') then
        begin
          if not SameText(Operation, 'verify') then
            raise ELWPTRegistryError.CreateStable('invalid_configuration',
              '--full is accepted only by verify');
          Full := True;
          Continue;
        end;
        if PublishOption(OptionName) and not SameText(Operation, 'publish') then
          raise ELWPTRegistryError.CreateStable('invalid_configuration',
            '--' + OptionName + ' is accepted only by publish');
        if TokenOption(OptionName) and not SameText(Operation, 'issue-token')
          and not SameText(Operation, 'revoke-token') then
          raise ELWPTRegistryError.CreateStable('invalid_configuration',
            '--' + OptionName + ' is accepted only by issue-token or revoke-token');
        if not SameText(OptionName, 'data-dir')
          and not SameText(OptionName, 'silent')
          and not (SameText(Operation, 'rotate-key')
            and SameText(OptionName, 'from-key')) then
          ServeConfigurationPresent := True;
      end;
      if AOptions[Index] is TStringOption then
      begin
        if SameText(OptionName, 'data-dir') then
          Init.DataDirectory := TStringOption(AOptions[Index]).ValueOr(Init.DataDirectory)
        else if SameText(OptionName, 'identity') then
          Init.Identity := TStringOption(AOptions[Index]).ValueOr(Init.Identity)
        else if SameText(OptionName, 'base-url') then
          Init.BaseURL := TStringOption(AOptions[Index]).ValueOr(Init.BaseURL)
        else if SameText(OptionName, 'listen') then
          Init.ListenAddress := TStringOption(AOptions[Index]).ValueOr(Init.ListenAddress)
        else if SameText(OptionName, 'tls-pkcs12') then
          Init.TLSPKCS12Path := TStringOption(AOptions[Index]).ValueOr(Init.TLSPKCS12Path)
        else if SameText(OptionName, 'tls-password-env') then
          Init.TLSPasswordEnvironment := TStringOption(AOptions[Index]).ValueOr(
            Init.TLSPasswordEnvironment)
        else if SameText(OptionName, 'role') then
          Init.Role := TStringOption(AOptions[Index]).ValueOr(Init.Role)
        else if SameText(OptionName, 'upstream') then
          Init.Upstream := TStringOption(AOptions[Index]).ValueOr(Init.Upstream)
        else if SameText(OptionName, 'key-id') then
          Init.KeyID := TStringOption(AOptions[Index]).ValueOr(Init.KeyID)
        else if SameText(OptionName, 'public-key') then
          Init.PublicKey := TStringOption(AOptions[Index]).ValueOr(Init.PublicKey)
        else if SameText(OptionName, 'max-store-bytes') then
          Init.MaximumStoreBytes := TStringOption(AOptions[Index]).ValueOr(Init.MaximumStoreBytes)
        else if SameText(OptionName, 'max-sync-bytes') then
          Init.MaximumSyncBytes := TStringOption(AOptions[Index]).ValueOr(Init.MaximumSyncBytes)
        else if SameText(OptionName, 'packages') then
          Packages := TStringOption(AOptions[Index]).ValueOr(Packages)
        else if SameText(OptionName, 'actions') then
          Actions := TStringOption(AOptions[Index]).ValueOr(Actions)
        else if SameText(OptionName, 'expires-days') then
          ExpiresDays := TStringOption(AOptions[Index]).ValueOr(ExpiresDays)
        else if SameText(OptionName, 'label') then
          TokenLabel := TStringOption(AOptions[Index]).ValueOr(TokenLabel)
        else if SameText(OptionName, 'token-id') then
          TokenID := TStringOption(AOptions[Index]).ValueOr(TokenID)
        else if SameText(OptionName, 'origin') then
          Origin := TStringOption(AOptions[Index]).ValueOr(Origin)
        else if SameText(OptionName, 'token-env') then
          TokenEnvironment := TStringOption(AOptions[Index]).ValueOr(TokenEnvironment)
        else if SameText(OptionName, 'from-key') then
        begin
          FromKey := TStringOption(AOptions[Index]).ValueOr(FromKey);
          FromKeyPresent := AOptions[Index].Present;
        end;
      end
      else if SameText(OptionName, 'port') then
        Init.Port := TIntegerOption(AOptions[Index]).ValueOr(Init.Port);
    end;
    if SameText(Operation, 'init') and FromKeyPresent then
      raise ELWPTRegistryError.CreateStable('invalid_configuration', '--from-key is rotate-key only')
    else if SameText(Operation, 'init') then
      Result := CmdRegistryInit(Init)
    else if SameText(Operation, 'publish') then
      Result := CmdRegistryPublish(APositionals[1], Origin, Init.KeyID,
        Init.PublicKey, TokenEnvironment)
    else if SameText(Operation, 'issue-token') then
      Result := CmdRegistryIssueToken(Init.DataDirectory, Packages, Actions,
        ExpiresDays, TokenLabel)
    else if SameText(Operation, 'revoke-token') then
      Result := CmdRegistryRevokeToken(Init.DataDirectory, TokenID)
    else if SameText(Operation, 'serve') or SameText(Operation, 'sync')
      or SameText(Operation, 'verify') or SameText(Operation, 'rotate-key') then
    begin
      if ServeConfigurationPresent then
      begin
        if SameText(Operation, 'rotate-key') then
          WriteLn(ErrOutput, ErrPrefix('registry'), 'rotate-key accepts only --data-dir and --from-key')
        else if SameText(Operation, 'verify') then
          WriteLn(ErrOutput, ErrPrefix('registry'), 'verify accepts only --data-dir and --full')
        else WriteLn(ErrOutput, ErrPrefix('registry'),
          Operation, ' accepts only --data-dir; change persisted configuration with init');
        Exit(1);
      end;
      if SameText(Operation, 'sync') then Result := CmdRegistrySync(Init.DataDirectory)
      else if SameText(Operation, 'verify') then Result := CmdRegistryVerify(Init.DataDirectory, Full)
      else if SameText(Operation, 'rotate-key') then Result := CmdRegistryRotateKey(Init.DataDirectory, FromKey)
      else Result := CmdRegistryServe(Init.DataDirectory);
    end
    else
    begin
      WriteLn(ErrOutput, ErrPrefix('registry'), 'unknown operation "',
        Operation, '"; expected ', OPERATIONS);
      Result := 1;
    end;
  except
    on E: Exception do
    begin
      ReportCommandError('registry', E.Message);
      Result := 1;
    end;
  end;
end;

{ --- init --------------------------------------------------------------- }
function HandleInit(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
var
  Yes, Force, Adopt, FromProgram: Boolean;
  Source: string;
  i : Integer;
begin
  if RejectUnexpectedPositionals('init', APositionals) then Exit(1);
  Yes := False;
  Force := False;
  Adopt := False;
  Source := '';
  FromProgram := False;
  for i := 0 to High(AOptions) do
  begin
    if (SameText(AOptions[i].LongName, 'yes')
        or SameText(AOptions[i].ShortName, 'y'))
       and AOptions[i].Present then Yes := True;
    if SameText(AOptions[i].LongName, 'force')
       and AOptions[i].Present then Force := True;
    if SameText(AOptions[i].LongName, 'adopt')
       and AOptions[i].Present then Adopt := True;
    if SameText(AOptions[i].LongName, 'from') and AOptions[i].Present then
    begin
      FromProgram := True;
      Source := TStringOption(AOptions[i]).ValueOr('');
    end;
  end;
  try
    if FromProgram then
    begin
      if Force or Adopt then
        raise EManifestError.Create('--from cannot be combined with --force or --adopt');
      CmdInitFrom(Source);
    end
    else CmdInit(Yes, Force, Adopt);
    Result := 0;
  except
    on E: Exception do
    begin
      ReportCommandError('init', E.Message);
      Result := 1;
    end;
  end;
end;

{ --- run (ADR-0013) ------------------------------------------------------ }

function HandleRun(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
var
  Name : string;
  Aliases : array of string;
  i, N : Integer;
begin
  { Subcommand-aliasing (`lwpt run install`) is intercepted in
    CLI.Subcommands.Run BEFORE this handler is called, because the run
    command opts in to it at registration. So when we arrive here, the
    name (if any) is a user-declared run task name. Only the argument
    directly after `run` is looked up as a subcommand, so a subcommand
    name anywhere else (`lwpt run --silent install`,
    `lwpt run -- install`) stays a task name and fails as an unknown
    task. Empty positionals = list mode. }
  if APositionals.Count = 0 then
    Name := ''
  else
    Name := APositionals[0];
  if APositionals.Count > 1 then
  begin
    WriteLn(ErrOutput, ErrPrefix('run'),
      'run tasks do not accept invocation-time arguments; declare args in ',
      MANIFEST_FILE);
    Exit(1);
  end;
  { Every registered subcommand except run itself is a valid alias
    (`lwpt run run` would be dispatch recursion, not an alias). }
  SetLength(Aliases, Registry.Count);
  N := 0;
  for i := 0 to Registry.Count - 1 do
    if not SameText(Registry.Item(i).Name, 'run') then
    begin
      Aliases[N] := Registry.Item(i).Name;
      Inc(N);
    end;
  SetLength(Aliases, N);
  try
    Result := CmdRun(MANIFEST_FILE, Name, Aliases);
  except
    on E: Exception do
    begin
      ReportCommandError('run', E.Message);
      Result := 1;
    end;
  end;
end;

{ --- health (ADR-0006) -------------------------------------------------- }

function HandleHealth(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
var
  Encoding: TLWPTQueryEncoding;
  IncludeHotspots, JSON: Boolean;
  OptionIndex: Integer;
begin
  if APositionals.Count <> 0 then
  begin
    WriteLn(ErrOutput, ErrPrefix('health'),
      'health takes no positional arguments');
    Exit(1);
  end;
  IncludeHotspots := False;
  JSON := False;
  for OptionIndex := 0 to High(AOptions) do
    if AOptions[OptionIndex].Present then
    begin
      if SameText(AOptions[OptionIndex].LongName, 'json') then JSON := True
      else if SameText(AOptions[OptionIndex].LongName, 'hotspots') then
        IncludeHotspots := True;
    end;
  try
    Encoding := TLWPTQueryEncoding.Create;
    try
      Encoding.Enter;
      Result := CmdHealth(MANIFEST_FILE, JSON, IncludeHotspots);
    finally
      Encoding.Free;
    end;
  except
    on E: Exception do
    begin
      ReportCommandError('health', E.Message);
      Result := 1;
    end;
  end;
end;

{ --- agents (ADR-0027, ADR-0075) ----------------------------------------- }
function HandleAgents(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
var
  Check, Schema : Boolean;
  Encoding : TLWPTQueryEncoding;
  i : Integer;
begin
  if RejectUnexpectedPositionals('agents', APositionals) then Exit(1);
  Check := False;
  Schema := False;
  for i := 0 to High(AOptions) do
    if AOptions[i].Present then
      if SameText(AOptions[i].LongName, 'check') then Check := True
      else if SameText(AOptions[i].LongName, 'schema') then Schema := True;
  try
    if Check and Schema then
      raise ELWPTError.Create('--schema cannot be combined with --check');
    if not Schema then Exit(CmdAgents(MANIFEST_FILE, Check));
    Encoding := TLWPTQueryEncoding.Create;
    try
      Encoding.Enter;
      PrintManifestSchema;
      Result := 0;
    finally
      Encoding.Free;
    end;
  except
    on E: Exception do
    begin
      ReportCommandError('agents', E.Message);
      Result := 1;
    end;
  end;
end;


{ --- outdated (ADR-0039) ------------------------------------------------- }
function HandleOutdated(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
var
  JSON: Boolean;
  i: Integer;
begin
  if RejectUnexpectedPositionals('outdated', APositionals) then Exit(1);
  JSON := False;
  for i := 0 to High(AOptions) do
    if SameText(AOptions[i].LongName, 'json') and AOptions[i].Present then
      JSON := True;
  try
    Result := CmdOutdated(MANIFEST_FILE, JSON);
  except
    on E: Exception do
    begin
      ReportCommandError('outdated', E.Message);
      Result := 1;
    end;
  end;
end;

{ --- update (ADR-0039) --------------------------------------------------- }
function HandleUpdate(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
var
  Names: array of string;
  i: Integer;
begin
  SetLength(Names, APositionals.Count);
  for i := 0 to APositionals.Count - 1 do
    Names[i] := APositionals[i];
  try
    CmdUpdate(MANIFEST_FILE, Names);
    Result := 0;
  except
    on E: Exception do
    begin
      ReportCommandError('update', E.Message);
      Result := 1;
    end;
  end;
end;

{ --- top-level flags ----------------------------------------------------- }
function HandleVersion: Integer;
begin
  WriteLn(PROGRAM_NAME, ' ', PROGRAM_VERSION);
  Result := 0;
end;

procedure AddAlternativeUsage(const AName, APrefix, AAlternative: string;
  const AExecutionTail: string = '');
var Command: TSubcommand;
begin
  { Registration appends shared execution flags, including --silent.
    Wrap that complete form so none apply to listing or preview. }
  Command := Registry.Find(AName);
  Command.UsageArg := APrefix + '[' + AAlternative + ' [--json] | '
    + Command.UsageArg + AExecutionTail + ']';
end;

{ --- registration -------------------------------------------------------- }
const
  PROGRAM_DESCRIPTION = 'lightweight Pascal toolkit';
var
  InstallOpts, AddOpts, PatchOpts, RemoveOpts, OutdatedOpts, UpdateOpts, TestOpts,
    BuildOpts, DepsOpts, AffectedOpts, InitOpts, RunOpts, FormatOpts, HealthOpts, LintOpts, DuplicationOpts,
    RepairOpts, RegistryOpts, AgentsOpts : TOptionArray;
  VersionFlag : TTopLevelFlag;
  RunCommand : TSubcommand;
begin
  { Build and test install forwarding as they dispatch. Every other command
    installs it as it starts its first managed tree (a hook or run task under
    --silent, a health Git query), so an interrupted command ends that tree
    instead of leaving it running (ADR-0025). }
  InstallProcessTreeSignalForwardingOnFirstTree;
  Registry := TSubcommandRegistry.Create;
  OutputRenderer := TLWPTOutputRenderer.Create;
  SetActiveOutputRenderer(OutputRenderer);
  try
    Registry.Description := PROGRAM_DESCRIPTION;
    { `--version`, `-v` and the bare word `version`. Without help text the
      flag stays out of the top-level help. }
    VersionFlag := TTopLevelFlag.Create('version', '', @HandleVersion);
    VersionFlag.ShortName := 'v';
    VersionFlag.BareWord := True;
    Registry.AddTopLevelFlag(VersionFlag);
    Registry.AddSharedFlag('silent',
      'Suppress progress and print the result of each command or watch cycle');
    Registry.OnCommandPrepared := @PrepareCommandOutput;
    Registry.OnCommandCompleted := @ReportCommandCompletion;

    SetLength(InstallOpts, 5);
    InstallOpts[0] := TFlagOption.Create('frozen',
      'Verify the lockfile, installed packages and generated compiler paths offline '
      + 'without updating them');
    InstallOpts[1] := TFlagOption.Create('offline',
      'Restore locked dependency state without network access');
    InstallOpts[2] := TFlagOption.Create('accept-moved-tags',
      'Re-pin locked tags that now point at a different commit (after review)');
    InstallOpts[3] := TStringOption.Create('preview',
      'Show files selected from a direct dependency or workspace without installing');
    InstallOpts[4] := TFlagOption.Create('json',
      'Emit the file preview as a machine-readable document');
    Registry.Add(TSubcommand.Create('install',
      'Resolve and fetch dependencies',
      '[--frozen | --offline | --accept-moved-tags]',
      @HandleInstall, InstallOpts));
    AddAlternativeUsage('install', '', '--preview <name>');

    SetLength(AddOpts, 2);
    AddOpts[0] := TStringOption.Create('name',
      'Dependency name in the manifest (default: the source''s last path segment)');
    AddOpts[1] := TFlagOption.Create('dev',
      'Install a development dependency for this project and keep it out of consumers');
    Registry.Add(TSubcommand.Create('add',
      'Add a dependency to the manifest and install it',
      '<source[@version]> [--name <name>] [--dev]',
      @HandleAdd, AddOpts));

    SetLength(PatchOpts, 1);
    PatchOpts[0] := TFlagOption.Create('commit',
      'Capture the editable copy as a unified diff and install the patched dependency');
    Registry.Add(TSubcommand.Create('patch',
      'Edit a private copy of an installed direct dependency',
      '<name> [--commit]', @HandlePatch, PatchOpts));

    SetLength(RemoveOpts, 0);
    Registry.Add(TSubcommand.Create('remove',
      'Remove dependencies from the manifest and prune their modules',
      '<name> [<name>...]',
      @HandleRemove, RemoveOpts));


    SetLength(OutdatedOpts, 1);
    OutdatedOpts[0] := TFlagOption.Create('json',
      'Emit a machine-readable report of each compared dependency');
    Registry.Add(TSubcommand.Create('outdated',
      'Compare locked git-host dependencies to advertised tags',
      '[--json]',
      @HandleOutdated, OutdatedOpts));

    SetLength(UpdateOpts, 0);
    Registry.Add(TSubcommand.Create('update',
      'Bump constraints and reinstall newer git-host dependencies',
      '[name ...]',
      @HandleUpdate, UpdateOpts));

    SetLength(BuildOpts, 9);
    BuildOpts[0] := TStringOption.Create('mode',
      'Build mode: dev (default) or release');
    BuildOpts[1] := TFlagOption.Create('clean',
      'Force a full rebuild in fresh private staging');
    BuildOpts[2] := TIntegerOption.Create('jobs',
      'Maximum concurrent build entries (default: machine budget)');
    BuildOpts[3] := TFlagOption.Create('verbose',
      'Replay successful build-entry logs');
    BuildOpts[4] := TFlagOption.Create('no-cache',
      'Compile without reading or writing reusable build results');
    BuildOpts[5] := TFlagOption.Create('list',
      'List entries and prerequisites without setup. Accepts entry names and --json only');
    BuildOpts[6] := TFlagOption.Create('json',
      'With --list, print one versioned JSON object');
    BuildOpts[7] := TFlagOption.Create('run',
      'Run one host executable after publication. Pass program arguments after --');
    BuildOpts[8] := TFlagOption.Create('watch',
      'Build immediately and rebuild affected entries after saves');
    Registry.Add(TSubcommand.Create('build',
      'Compile manifest build entries',
      '[--mode dev|release] [--clean] [--jobs N] [--verbose] '
        + '[--no-cache] [--watch]',
      @HandleBuild, BuildOpts));
    AddAlternativeUsage('build', '[entry...] ', '--list', ' [--run [-- args...]]');

    SetLength(DepsOpts, 2);
    DepsOpts[0] := TRepeatableOption.Create('define',
      'Assume this symbol for simple conditional guards. Repeat for more symbols');
    DepsOpts[1] := TFlagOption.Create('json', 'Print one versioned JSON object');
    Registry.Add(TSubcommand.Create('deps',
      'Explain Pascal unit and include dependencies without compiling',
      '<entry|test|file>... [--define NAME] [--json]', @HandleDeps, DepsOpts));

    SetLength(AffectedOpts, 9);
    AffectedOpts[0] := TRepeatableOption.Create('changed', 'A modified file. Repeat for more files');
    AffectedOpts[1] := TRepeatableOption.Create('added', 'A new file');
    AffectedOpts[2] := TRepeatableOption.Create('deleted', 'A removed file');
    AffectedOpts[3] := TRepeatableOption.Create('renamed', 'A rename written as OLD=NEW');
    AffectedOpts[4] := TRepeatableOption.Create('extra-inputs',
      'Select the full scope when a path matches this glob');
    AffectedOpts[5] := TFlagOption.Create('stdin', 'Read paths or tab-separated M/A/D/R records');
    AffectedOpts[6] := TStringOption.Create('base', 'Compare a local Git revision to the checkout');
    AffectedOpts[7] := TStringOption.Create('head', 'Require a clean checkout at this revision');
    AffectedOpts[8] := TFlagOption.Create('json', 'Print one versioned JSON object');
    Registry.Add(TSubcommand.Create('affected',
      'Explain compiler readers and suggest targets for changed paths',
      '[entry|test|file...] (--changed PATH | --added PATH | --deleted PATH'
      + ' | --renamed OLD=NEW | --stdin | --base REF [--head REF])'
      + ' [--extra-inputs GLOB] [--json]', @HandleAffected, AffectedOpts));

    SetLength(FormatOpts, 1);
    FormatOpts[0] := TFlagOption.Create('check',
      'Report files needing formatting without rewriting; exit 1 if any');
    Registry.Add(TSubcommand.Create('format',
      'Format code (opt into unit ordering with format.group-uses or format.sort-uses)', '[selector...] [--check]',
      @HandleFormat, FormatOpts));

    SetLength(LintOpts, 1);
    LintOpts[0] := TFlagOption.Create('json',
      'Emit the deterministic machine-readable analysis envelope');
    Registry.Add(TSubcommand.Create('lint',
      'Run configured Pascal lint rules over the analysis scope', '[selector...] [--json]',
      @HandleLint, LintOpts));

    SetLength(DuplicationOpts, 1);
    DuplicationOpts[0] := TFlagOption.Create('json',
      'Emit the deterministic machine-readable analysis envelope');
    Registry.Add(TSubcommand.Create('duplication',
      'Report manifest-scoped Pascal token clones', '[--json]',
      @HandleDuplication, DuplicationOpts));

    SetLength(TestOpts, 11);
    TestOpts[0] := TIntegerOption.Create('jobs',
      'Maximum concurrent test programs (default: shared machine budget)');
    TestOpts[1] := TIntegerOption.Create('bail',
      'Stop after N compile or runtime failures; 0 runs the full queue');
    TestOpts[2] := TFlagOption.Create('verbose',
      'Replay successful test logs');
    TestOpts[3] := TFlagOption.Create('inventory',
      'Emit registered suites and cases as deterministic JSON without running tests');
    TestOpts[4] := TFlagOption.Create('no-cache',
      'Compile without reading or writing reusable test executables');
    TestOpts[5] := TFlagOption.Create('list',
      'List matching files without setup. Accepts selectors and --json only');
    TestOpts[6] := TFlagOption.Create('json',
      'With --list, print one versioned JSON object');
    TestOpts[7] := TStringOption.Create('report',
      'Write test results and failed paths as JSON after hooks and cleanup');
    TestOpts[8] := TRepeatableOption.Create('priority',
      'Claim this selected path early on parallel runs with bail disabled. Repeat for more paths');
    TestOpts[9] := TFlagOption.Create('watch',
      'Run immediately and rerun the selection after saves');
    TestOpts[10] := TStringOption.Create('mode',
      'Compile mode for the test programs: dev (default) or release');
    Registry.Add(TSubcommand.Create('test',
      'Discover and run *.Test.pas files',
      '[--mode dev|release] [--jobs N] [--bail N] [--verbose] '
        + '[--inventory | [--report <file>] [--watch]] [--no-cache] [--priority PATH]',
      @HandleTest, TestOpts));
    AddAlternativeUsage('test', '[selector...] ', '--list');

    SetLength(RepairOpts, 0);
    Registry.Add(TSubcommand.Create('repair',
      'Recover interrupted installs and clean up project and shared caches', '',
      @HandleRepair, RepairOpts));

    SetLength(RegistryOpts, 22);
    RegistryOpts[0] := TStringOption.Create('data-dir',
      'Registry data directory (default: ' + REGISTRY_DEFAULT_DATA_DIR + ')');
    RegistryOpts[1] := TStringOption.Create('identity',
      'Stable canonical HTTPS origin identity (init only)');
    RegistryOpts[2] := TStringOption.Create('base-url',
      'Canonical public base URL (init only; default: http://localhost:8080)');
    RegistryOpts[3] := TStringOption.Create('listen',
      'Listen address (init only; default: localhost)');
    RegistryOpts[4] := TIntegerOption.Create('port',
      'Listen port (init only; default: 8080)');
    RegistryOpts[5] := TStringOption.Create('tls-pkcs12',
      'PKCS#12 identity path required by HTTPS (init only)');
    RegistryOpts[6] := TStringOption.Create('tls-password-env',
      'Environment variable containing the PKCS#12 password (init only)');
    RegistryOpts[7] := TStringOption.Create('role',
      'Registry role: origin (default) or mirror (init only)');
    RegistryOpts[8] := TStringOption.Create('upstream',
      'Canonical upstream base URL (required for mirror init)');
    RegistryOpts[9] := TStringOption.Create('key-id',
      'Pinned origin root Ed25519 key ID (required for mirror init and publish)');
    RegistryOpts[10] := TStringOption.Create('public-key',
      'Pinned origin root public key in hex: encoding (required for mirror init and publish)');
    RegistryOpts[11] := TStringOption.Create('from-key',
      'Expected current signing key ID (required for rotate-key; guards retries)');
    RegistryOpts[12] := TStringOption.Create('max-store-bytes',
      'Mirror data-directory byte budget (mirror init only; default: 34359738368)');
    RegistryOpts[13] := TStringOption.Create('max-sync-bytes',
      'Bytes one mirror synchronization may add (mirror init only; default: 8589934592)');
    RegistryOpts[14] := TStringOption.Create('packages',
      'Comma-separated package names, `name*` prefixes, or `*` the token may use (issue-token only)');
    RegistryOpts[15] := TStringOption.Create('actions',
      'Token actions: publish, yank, or publish,yank (issue-token only; default: publish)');
    RegistryOpts[16] := TStringOption.Create('expires-days',
      'Token lifetime in days, 1 to 365 (issue-token only; default: 90)');
    RegistryOpts[17] := TStringOption.Create('label',
      'Printable token label shown by verify (issue-token only)');
    RegistryOpts[18] := TStringOption.Create('token-id',
      'ID of the token to revoke (revoke-token only)');
    RegistryOpts[19] := TStringOption.Create('origin',
      'Origin contact base URL to publish to (publish only; the archive path follows publish)');
    RegistryOpts[20] := TStringOption.Create('token-env',
      'Environment variable holding the publication token (publish only; default: '
      + REGISTRY_DEFAULT_TOKEN_ENVIRONMENT + ')');
    RegistryOpts[21] := TFlagOption.Create('full',
      'Verify the client proof and read every referenced archive (verify only)');
    Registry.Add(TSubcommand.Create('registry',
      'Initialize, synchronize, verify, rotate keys, publish, manage publication tokens or serve a self-hosted registry',
      '<init|sync|verify|rotate-key|publish|issue-token|revoke-token|serve> [<archive>] [--data-dir <path>] [configuration options]',
      @HandleRegistry, RegistryOpts));

    SetLength(InitOpts, 4);
    InitOpts[0] := TFlagOption.Create('yes',
      'Skip prompts and use defaults derived from the directory name');
    InitOpts[1] := TFlagOption.Create('force',
      'Overwrite the manifest and starter program without asking');
    InitOpts[2] := TFlagOption.Create('adopt',
      'Fill in missing scaffold around an existing manifest without modifying it');
    InitOpts[3] := TStringOption.Create('from',
      'Create a manifest for an existing project-relative Pascal program');
    Registry.Add(TSubcommand.Create('init',
      'Start a ' + PROJECT_NAME + ' project or adopt a manifest or Pascal program',
      '[--yes] [--force | --adopt | --from <program>]',
      @HandleInit, InitOpts));

    SetLength(RunOpts, 0);
    RunCommand := TSubcommand.Create('run',
      'List tasks and aliases with no arguments, or run one by name',
      '[<task-name> | <subcommand> [subcommand-args...]]',
      @HandleRun, RunOpts);
    RunCommand.AliasesSubcommands := True;
    Registry.Add(RunCommand);

    SetLength(HealthOpts, 2);
    HealthOpts[0] := TFlagOption.Create('json',
      'Write the deterministic machine-readable report');
    HealthOpts[1] := TFlagOption.Create('hotspots',
      'Enrich complexity with the latest 100 commits of local Git churn');
    Registry.Add(TSubcommand.Create('health',
      'Report Pascal complexity and optional Git hotspots',
      '[--json] [--hotspots]', @HandleHealth, HealthOpts));

    SetLength(AgentsOpts, 2);
    AgentsOpts[0] := TFlagOption.Create('check',
      'Verify the AGENTS.md block without writing; exit 1 when stale');
    AgentsOpts[1] := TFlagOption.Create('schema',
      'Print the sections and fields of ' + MANIFEST_FILE);
    Registry.Add(TSubcommand.Create('agents',
      'Point agents at this help from AGENTS.md, or print the manifest schema',
      '[--check | --schema]',
      @HandleAgents, AgentsOpts));

    ExitCode := Registry.Run(PROGRAM_NAME);
  finally
    SetActiveOutputRenderer(nil);
    OutputRenderer.Free;
    Registry.Free;
  end;
end.
