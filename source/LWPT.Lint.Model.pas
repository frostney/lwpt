{ Immutable inputs to the lint interpreter. A ruleset sees these values
  through a fixed set of properties, never a live compiler or a file handle. }
unit LWPT.Lint.Model;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,
  SysUtils,

  LWPT.Analysis.Scope,
  LWPT.Core;

const
  LintLanguageVersion = 1;
  LintASTVersion = 1;
  LintReportVersion = 1;
  LintMaxFiles = 4096;
  LintMaxSourceBytes = 32 * 1024 * 1024;
  LintMaxFileBytes = 2 * 1024 * 1024;
  LintMaxRuleBytes = 128 * 1024;
  { Entries in memory at once. Unused ones make room for the next module. }
  LintMaxItems = 3000000;
  { One run can build this many times LintMaxItems, counting what it builds
    again. }
  LintMaxRebuilds = 20;
  { Reading this many bytes of source counts like building one entry. }
  LintBytesPerItem = 64;
  LintMaxRules = 128;
  LintMaxDepth = 64;
  { Work units and generated string bytes of one rule. }
  LintMaxSteps = 50000000;
  LintMaxStringBytes = 65536;
  { Also the string bytes that the variables of all rules can hold. }
  LintMaxAllocation = 64 * 1024 * 1024;
  { All rules of a run together can use this many times as much. }
  LintMaxRuleShares = 16;
  LintMaxFindings = 1000;

type
  ELWPTLintError = class(ELWPTError);
  TLWPTLintFile = class;

  TLWPTLintItem = class
  public
    Owner: TLWPTLintFile;
    Parent, Previous, Following: TLWPTLintItem;
    Children: TFPList;
    Line, Column: Integer;
    Kind, Category, Name, Text, TypeName: string;
    destructor Destroy; override;
    procedure Attach(const AParent: TLWPTLintItem);
  end;

  { Entries that belong together, such as the tree of one module. They exist
    at least from Open to Close. After that they can be released, and the next
    Open builds the same ones again. An item is valid only while its part is
    open. Its links never leave the part. }
  TLWPTLintPart = class
  public
    procedure Open; virtual; abstract;
    procedure Close; virtual; abstract;
    { The nodes that this part holds for the file. }
    function Nodes(const AFile: TLWPTLintFile): TFPList; virtual; abstract;
  end;

  TLWPTLintFile = class(TLWPTLintItem)
  public
    Source: TLWPTAnalysisFile;
    { The parts that hold this file's tokens, and its nodes: one for each
      module that reads it. The counts are known without them. }
    TokenPart: TLWPTLintPart;
    NodeParts: TFPList;
    TokenCount, DirectiveCount, NodeCount: Integer;
    { Only while TokenPart is open. }
    Tokens, Directives: TFPList;
    constructor Create(const ASource: TLWPTAnalysisFile);
    destructor Destroy; override;
  end;

  TLWPTLintFinding = record
    RuleSet, Rule, Severity, ProjectName, Path, Message: string;
    Line, Column: Integer;
  end;
  TLWPTLintFindings = array of TLWPTLintFinding;

  TLWPTLintReport = record
    RulesRun: Integer;
    Findings: TLWPTLintFindings;
    Failed: Boolean;
  end;

procedure FreeLintItems(var AItems: TFPList);
function ReadLintInput(const ARoot, APath, ALabel: string;
  const AMaxBytes: Integer): string;

implementation

uses
  StrUtils,

  LWPT.SourceSelection;

function ReadLintInput(const ARoot, APath, ALabel: string;
  const AMaxBytes: Integer): string;
begin
  try
    case ReadLocalSource(ARoot, APath, AMaxBytes, Result) of
      lsrNotLocal:
        raise ELWPTLintError.Create(ALabel + ': expected a regular unlinked file inside the project');
      lsrTooLarge:
        raise ELWPTLintError.Create(ALabel + ': input byte budget exceeded');
    end;
  except
    on E: ELWPTLintError do raise;
    on E: Exception do
      raise ELWPTLintError.Create(ALabel + ': cannot read lint input');
  end;
  if Pos(#0, Result) <> 0 then
    raise ELWPTLintError.Create(ALabel + ': a text file is required');
  if StartsStr(#$EF#$BB#$BF, Result) then Delete(Result, 1, 3);
end;

procedure TLWPTLintItem.Attach(const AParent: TLWPTLintItem);
begin
  Parent := AParent;
  if Parent = nil then Exit;
  if Parent.Children = nil then Parent.Children := TFPList.Create;
  Parent.Children.Add(Self);
end;

destructor TLWPTLintItem.Destroy;
begin
  Children.Free;
  inherited Destroy;
end;

constructor TLWPTLintFile.Create(const ASource: TLWPTAnalysisFile);
begin
  inherited Create;
  Source := ASource;
  Owner := Self;
  Name := Copy(Source.ProjectRelativePath,
    LastDelimiter('/', Source.ProjectRelativePath) + 1, MaxInt);
  Category := 'file';
  Kind := 'file';
  Line := 1;
  Column := 1;
  NodeParts := TFPList.Create;
end;

destructor TLWPTLintFile.Destroy;
begin
  NodeParts.Free;
  inherited Destroy;
end;

procedure FreeLintItems(var AItems: TFPList);
var
  I: Integer;
begin
  if AItems = nil then Exit;
  for I := 0 to AItems.Count - 1 do TObject(AItems[I]).Free;
  FreeAndNil(AItems);
end;

end.
