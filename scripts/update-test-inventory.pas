#!/usr/bin/env instantfpc

{ Writes the count cell of each test program in docs/contributor/testing.md
  from tests/test-inventory.tsv, or checks it with --check. InstantFPC
  compiles this again only when this file changes, not LWPT.TestInventory. }
program UpdateTestInventory;

{$mode delphi}{$H+}

uses
  SysUtils,
  LWPT.TestInventory;

const
  DOCUMENTATION_PATH = 'docs/contributor/testing.md';

var
  CheckOnly: Boolean;
  Inventory: TLWPTTestInventory;
begin
  try
    CheckOnly := (ParamCount = 1) and (ParamStr(1) = '--check');
    if (ParamCount > 1) or ((ParamCount = 1) and not CheckOnly) then
      raise Exception.Create('usage: update-test-inventory.pas [--check]');
    Inventory := TLWPTTestInventory.Create(TEST_INVENTORY_PATH);
    try
      if CheckOnly then Inventory.ValidateDocumentation(DOCUMENTATION_PATH)
      else Inventory.WriteDocumentation(DOCUMENTATION_PATH);
    finally
      Inventory.Free;
    end;
  except
    on E: Exception do
    begin
      WriteLn(ErrOutput, 'test inventory: ', E.Message);
      Halt(1);
    end;
  end;
end.
