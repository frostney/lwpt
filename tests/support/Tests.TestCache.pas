{ The private cache and worker state of the tests for compiled-test reuse. }
unit Tests.TestCache;

{$mode delphi}{$H+}

interface

uses
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,

  LWPT.Core;

type
  TTestCacheFixture = class(TTestSuite)
  protected
    FScratch: string;
    FRepositoryRoot: string;
    function CacheEnvironment(const ACacheRoot, AMarker: string): TStringArray;
    procedure RequireSuccess(const ALabel: string; const ARun: TLwptResult);
    procedure BeforeAll; override;
  end;

implementation

uses
  Classes,

  Tests.Scratch,

  LWPT.ObjectStore,
  LWPT.WorkerBudget;

procedure TTestCacheFixture.BeforeAll;
begin
  FScratch := CreateScratchRoot('test-cache');
  FRepositoryRoot := GetCurrentDir;
end;

function TTestCacheFixture.CacheEnvironment(const ACacheRoot,
  AMarker: string): TStringArray;
begin
  SetLength(Result, 5);
  Result[0] := CACHE_DIR_ENV + '=' + ACacheRoot;
  Result[1] := 'CACHE_EXEC_MARKER=' + AMarker;
  Result[2] := WORKER_STATE_DIR_ENV + '=' + FScratch + '/worker-state';
  Result[3] := WORKER_BUDGET_ENV + '=2';
  Result[4] := WORKER_LEASE_TOKEN_ENV + '=';
end;

procedure TTestCacheFixture.RequireSuccess(const ALabel: string;
  const ARun: TLwptResult);
var
  Diagnostics: TStringList;
begin
  if ARun.ExitCode = 0 then Exit;
  Diagnostics := TStringList.Create;
  try
    DumpRunFailure(ALabel, ARun, 0, Diagnostics);
    Fail(Diagnostics.Text);
  finally
    Diagnostics.Free;
  end;
end;

end.
