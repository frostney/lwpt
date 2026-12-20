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
  LINT_LANGUAGE_VERSION = 1;
  LINT_AST_VERSION = 1;
  LINT_REPORT_VERSION = 1;
  LINT_MAX_FILES = 4096;
  LINT_MAX_SOURCE_BYTES = 32 * 1024 * 1024;
  LINT_MAX_FILE_BYTES = 2 * 1024 * 1024;
  LINT_MAX_RULE_BYTES = 128 * 1024;
  LINT_MAX_ITEMS = 3000000;
  LINT_MAX_RULES = 128;
  LINT_MAX_DEPTH = 64;
  LINT_MAX_STEPS = 50000000;
  LINT_MAX_STRING_BYTES = 65536;
  LINT_MAX_ALLOCATION = 64 * 1024 * 1024;
  LINT_MAX_FINDINGS = 1000;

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

  TLWPTLintFile = class(TLWPTLintItem)
  public
    Source: TLWPTAnalysisFile;
    Nodes, Tokens, Directives: TFPList;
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

function ReadLintInput(const ARoot, APath, ALabel: string;
  const AMaxBytes: Integer): string;

implementation

uses
  StrUtils,

  LWPT.SourceSelection;

function ReadLintInput(const ARoot, APath, ALabel: string;
  const AMaxBytes: Integer): string;
var
  Input: TLWPTProtectedFileStream;
  Size: Int64;
begin
  if not IsLocalSource(ARoot, APath) then
    raise ELWPTLintError.Create(ALabel + ': expected a regular unlinked file inside the project');
  try
    Input := OpenProtectedFileStream(APath, fmOpenRead or fmShareDenyNone);
    try
      Size := Input.Size;
      if (Size < 0) or (Size > AMaxBytes) then
        raise ELWPTLintError.Create(ALabel + ': input byte budget exceeded');
      SetLength(Result, Size);
      if Size <> 0 then Input.ReadBuffer(Result[1], Size);
    finally
      Input.Free;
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
  Name := ExtractFileName(Source.ProjectRelativePath);
  Category := 'file';
  Kind := 'file';
  Line := 1;
  Column := 1;
  Nodes := TFPList.Create;
  Tokens := TFPList.Create;
  Directives := TFPList.Create;
end;

destructor TLWPTLintFile.Destroy;

  procedure FreeItems(const AItems: TFPList);
  var
    I: Integer;
  begin
    if AItems = nil then Exit;
    for I := 0 to AItems.Count - 1 do TObject(AItems[I]).Free;
    AItems.Free;
  end;

begin
  Directives.Free;
  FreeItems(Tokens);
  FreeItems(Nodes);
  inherited Destroy;
end;

end.
