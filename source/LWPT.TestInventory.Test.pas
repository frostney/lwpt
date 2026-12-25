program LWPT.TestInventory.Test;

{$I Shared.inc}

uses
  Classes,
  SysUtils,

  LWPT.TestInventory,
  Platform,
  TestingPascalLibrary;

type
  TTestInventoryTests = class(TTestSuite)
  private
    function TemporaryPath(const AName: string): string;
  public
    procedure SetupTests; override;
    procedure TestCanonicalDocumentationIsCurrent;
    procedure TestPlatformRulesResolveBySpecificity;
    procedure TestAmbiguousRulesFailClosed;
    procedure TestTaxonomyColumnIsRejected;
    procedure TestStaleDocumentationFailsWithUpdateCommand;
    procedure TestRunningPlatformIsDeclared;
    procedure TestMissingDocumentationRowFails;
  end;

function TTestInventoryTests.TemporaryPath(const AName: string): string;
begin
  Result := IncludeTrailingPathDelimiter(GetTempDir(False))
    + 'lwpt-test-inventory-' + IntToHex(GetTickCount64, 16) + '-' + AName;
end;

procedure TTestInventoryTests.TestRunningPlatformIsDeclared;
var
  Inventory: TLWPTTestInventory;
begin
  Inventory := TLWPTTestInventory.Create(TEST_INVENTORY_PATH);
  try
    Inventory.ValidatePlatform(Platform.GetBuildOS, Platform.GetBuildArch);
    Expect<Boolean>(True).ToBe(True);
  finally
    Inventory.Free;
  end;
end;

procedure TTestInventoryTests.TestMissingDocumentationRowFails;
var
  Failed: Boolean;
  Inventory: TLWPTTestInventory;
  Lines: TStringList;
  Path: string;
begin
  Path := TemporaryPath('missing-row.md');
  Lines := TStringList.Create;
  try
    Lines.Add('no table');
    Lines.SaveToFile(Path);
  finally
    Lines.Free;
  end;
  Inventory := TLWPTTestInventory.Create(TEST_INVENTORY_PATH);
  try
    Failed := False;
    try
      Inventory.WriteDocumentation(Path);
    except
      on E: ELWPTTestInventoryError do
        Failed := Pos('documentation is missing', E.Message) > 0;
    end;
    Expect<Boolean>(Failed).ToBe(True);
  finally
    Inventory.Free;
    DeleteFile(Path);
  end;
end;

procedure TTestInventoryTests.TestCanonicalDocumentationIsCurrent;
var
  Inventory: TLWPTTestInventory;
begin
  Inventory := TLWPTTestInventory.Create(TEST_INVENTORY_PATH);
  try
    Inventory.ValidateDocumentation('docs/contributor/testing.md');
    Expect<Boolean>(True).ToBe(True);
  finally
    Inventory.Free;
  end;
end;

procedure TTestInventoryTests.TestPlatformRulesResolveBySpecificity;
var
  Cases, Suites: Integer;
  Inventory: TLWPTTestInventory;
begin
  Inventory := TLWPTTestInventory.Create(TEST_INVENTORY_PATH);
  try
    Expect<Boolean>(Inventory.Resolve(
      'packages/httpclient/source/HTTPClient.Test.pas', 'darwin', 'aarch64',
      Suites, Cases)).ToBe(True);
    Expect<Integer>(Suites).ToBe(5);
    Expect<Integer>(Cases).ToBe(64);
    Expect<Boolean>(Inventory.Resolve(
      'packages/httpclient/source/HTTPClient.Test.pas', 'windows', 'i386',
      Suites, Cases)).ToBe(True);
    Expect<Integer>(Cases).ToBe(61);
  finally
    Inventory.Free;
  end;
end;

procedure TTestInventoryTests.TestAmbiguousRulesFailClosed;
var
  Failed: Boolean;
  Inventory: TLWPTTestInventory;
  Lines: TStringList;
  Path: string;
  Cases, Suites: Integer;
begin
  {$IFDEF UNIX}
  Path := TemporaryPath('separate.tsv');
  Lines := TStringList.Create;
  try
    Lines.Add(TEST_INVENTORY_SCHEMA);
    Lines.Add('platform'#9'darwin/aarch64');
    Lines.Add('program'#9'*'#9'src/one\two.Test.pas'#9'1'#9'3');
    Lines.Add('program'#9'*'#9'src/one/two.Test.pas'#9'1'#9'5');
    Lines.SaveToFile(Path);
  finally
    Lines.Free;
  end;
  Inventory := TLWPTTestInventory.Create(Path);
  try
    Expect<Boolean>(Inventory.Resolve('src/one\two.Test.pas', 'darwin',
      'aarch64', Suites, Cases)).ToBe(True);
    Expect<Integer>(Cases).ToBe(3);
    Expect<Boolean>(Inventory.Resolve('src/one/two.Test.pas', 'darwin',
      'aarch64', Suites, Cases)).ToBe(True);
    Expect<Integer>(Cases).ToBe(5);
  finally
    Inventory.Free;
    DeleteFile(Path);
  end;
  {$ENDIF}
  Path := TemporaryPath('ambiguous.tsv');
  Lines := TStringList.Create;
  try
    Lines.Add(TEST_INVENTORY_SCHEMA);
    Lines.Add('platform'#9'darwin/aarch64');
    Lines.Add('program'#9'*'#9'a.Test.pas'#9'1'#9'1');
    Lines.Add('program'#9'*'#9'a.Test.pas'#9'1'#9'1');
    Lines.SaveToFile(Path);
  finally
    Lines.Free;
  end;
  Inventory := TLWPTTestInventory.Create(Path);
  try
    Failed := False;
    try
      Inventory.Resolve('a.Test.pas', 'darwin', 'aarch64', Suites,
        Cases);
    except
      on ELWPTTestInventoryError do Failed := True;
    end;
    Expect<Boolean>(Failed).ToBe(True);
  finally
    Inventory.Free;
    DeleteFile(Path);
  end;
end;

procedure TTestInventoryTests.TestTaxonomyColumnIsRejected;
var
  Failed: Boolean;
  Lines: TStringList;
  Path: string;
begin
  Path := TemporaryPath('taxonomy-column.tsv');
  Lines := TStringList.Create;
  try
    Lines.Add(TEST_INVENTORY_SCHEMA);
    Lines.Add('platform'#9'darwin/aarch64');
    Lines.Add('program'#9'*'#9'unit'#9'a.Test.pas'#9'1'#9'1');
    Lines.SaveToFile(Path);
  finally
    Lines.Free;
  end;
  Failed := False;
  try
    TLWPTTestInventory.Create(Path).Free;
  except
    on E: ELWPTTestInventoryError do
      Failed := Pos('invalid test inventory row', E.Message) > 0;
  end;
  Expect<Boolean>(Failed).ToBe(True);
  DeleteFile(Path);
end;

procedure TTestInventoryTests.TestStaleDocumentationFailsWithUpdateCommand;
var
  Failed: Boolean;
  Inventory: TLWPTTestInventory;
  InventoryPath, Path: string;
  Lines: TStringList;
begin
  InventoryPath := TemporaryPath('stale.tsv');
  Path := TemporaryPath('stale.md');
  Inventory := nil;
  Lines := TStringList.Create;
  try
    Lines.Add(TEST_INVENTORY_SCHEMA);
    Lines.Add('platform'#9'darwin/aarch64');
    Lines.Add('platform'#9'windows/i386');
    Lines.Add('program'#9'*'#9'a.Test.pas'#9'1'#9'3');
    Lines.Add('program'#9'windows/*'#9'a.Test.pas'#9'1'#9'2');
    Lines.SaveToFile(InventoryPath);
    Lines.Clear;
    Lines.Add('| **`a.Test.pas`** | stale | What it asserts |');
    Lines.Add('Prose stays.');
    Lines.SaveToFile(Path);
    Inventory := TLWPTTestInventory.Create(InventoryPath);
    Failed := False;
    try
      Inventory.ValidateDocumentation(Path);
    except
      on E: ELWPTTestInventoryError do
        Failed := (Pos('documentation is stale', E.Message) > 0)
          and (Pos('update-test-inventory.pas', E.Message) > 0);
    end;
    Expect<Boolean>(Failed).ToBe(True);

    { The update changes the count cell alone, and the check then passes. }
    Inventory.WriteDocumentation(Path);
    Inventory.ValidateDocumentation(Path);
    Lines.LoadFromFile(Path);
    Expect<Integer>(Lines.Count).ToBe(2);
    Expect<string>(Lines[0]).ToBe('| **`a.Test.pas`** | '
      + '3 tests in 1 suite (darwin/aarch64); '
      + '2 tests in 1 suite (windows/i386) | What it asserts |');
    Expect<string>(Lines[1]).ToBe('Prose stays.');
  finally
    Inventory.Free;
    Lines.Free;
    DeleteFile(InventoryPath);
    DeleteFile(Path);
  end;
end;

procedure TTestInventoryTests.SetupTests;
begin
  Test('platform rules resolve by specificity',
    TestPlatformRulesResolveBySpecificity);
  Test('ambiguous platform rules fail closed', TestAmbiguousRulesFailClosed);
  Test('inventory rows reject a runner-owned taxonomy column',
    TestTaxonomyColumnIsRejected);
  Test('canonical documentation is current',
    TestCanonicalDocumentationIsCurrent);
  Test('stale documentation names the update command',
    TestStaleDocumentationFailsWithUpdateCommand);
  Test('the running platform is declared', TestRunningPlatformIsDeclared);
  Test('documentation requires one row per inventory path',
    TestMissingDocumentationRowFails);
end;

begin
  TestRunnerProgram.AddSuite(TTestInventoryTests.Create('test inventory'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.
