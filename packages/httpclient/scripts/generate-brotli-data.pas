#!/usr/bin/env instantfpc
program GenerateBrotliData;

{ Generates source/HTTPClient.BrotliData.pas: the static dictionary of the
  Brotli format (RFC 7932 Appendix A) and its word transforms (Appendix B),
  from one commit of the reference implementation. From this package's
  directory:

    BASE=https://raw.githubusercontent.com/google/brotli
    COMMIT=db24a98aed38a16de78cc05ca15cdd8dc2a0d92d
    curl -LO "$BASE/$COMMIT/c/common/dictionary.bin"
    curl -LO "$BASE/$COMMIT/c/common/transform.c"
    instantfpc scripts/generate-brotli-data.pas "$COMMIT" dictionary.bin \
      transform.c source/HTTPClient.BrotliData.pas

  The commit above is google/brotli 1.2.1. }

{$mode delphi}{$H+}

uses
  Classes,
  CRC,
  SysUtils;

const
  { The format fixes both tables, so a source that differs is a wrong source.
    RFC 7932 Appendix A names the dictionary's CRC-32. }
  DICTIONARY_LENGTH = 122784;
  DICTIONARY_CRC = $5136CB04;
  TRANSFORM_COUNT = 121;
  BYTES_PER_LINE = 24;

  { The order of BrotliWordTransformType in c/common/transform.h. }
  TRANSFORM_TYPES: array[0..20] of string = (
    'IDENTITY',
    'OMIT_LAST_1', 'OMIT_LAST_2', 'OMIT_LAST_3', 'OMIT_LAST_4', 'OMIT_LAST_5',
    'OMIT_LAST_6', 'OMIT_LAST_7', 'OMIT_LAST_8', 'OMIT_LAST_9',
    'UPPERCASE_FIRST', 'UPPERCASE_ALL',
    'OMIT_FIRST_1', 'OMIT_FIRST_2', 'OMIT_FIRST_3', 'OMIT_FIRST_4',
    'OMIT_FIRST_5', 'OMIT_FIRST_6', 'OMIT_FIRST_7', 'OMIT_FIRST_8',
    'OMIT_FIRST_9');

  { google/brotli's LICENSE. }
  LICENSE: array[0..18] of string = (
    'Copyright (c) 2009, 2010, 2013-2016 by the Brotli Authors.',
    '',
    'Permission is hereby granted, free of charge, to any person obtaining a copy',
    'of this software and associated documentation files (the "Software"), to deal',
    'in the Software without restriction, including without limitation the rights',
    'to use, copy, modify, merge, publish, distribute, sublicense, and/or sell',
    'copies of the Software, and to permit persons to whom the Software is',
    'furnished to do so, subject to the following conditions:',
    '',
    'The above copyright notice and this permission notice shall be included in',
    'all copies or substantial portions of the Software.',
    '',
    'THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR',
    'IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,',
    'FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL THE',
    'AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER',
    'LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,',
    'OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN',
    'THE SOFTWARE.');

function ReadBytes(const APath: string): TBytes;
var
  Stream: TFileStream;
begin
  Stream := TFileStream.Create(APath, fmOpenRead or fmShareDenyWrite);
  try
    Result := nil;
    SetLength(Result, Stream.Size);
    Stream.ReadBuffer(Result[0], Length(Result));
  finally
    Stream.Free;
  end;
end;

function ReadText(const APath: string): string;
var
  Bytes: TBytes;
begin
  Bytes := ReadBytes(APath);
  SetString(Result, PAnsiChar(@Bytes[0]), Length(Bytes));
end;

{ What ASource has between AStart and the next AFinish, without comments. }
function Section(const ASource, AStart, AFinish: string): string;
var
  CommentEnd, CommentStart, Finish, Start: Integer;
begin
  Start := Pos(AStart, ASource);
  if Start = 0 then
    raise Exception.CreateFmt('transform.c has no %s', [AStart]);
  Inc(Start, Length(AStart));
  Finish := Pos(AFinish, ASource, Start);
  if Finish = 0 then
    raise Exception.CreateFmt('transform.c does not end %s', [AStart]);
  Result := Copy(ASource, Start, Finish - Start);
  repeat
    CommentStart := Pos('/*', Result);
    if CommentStart = 0 then
      Break;
    CommentEnd := Pos('*/', Result, CommentStart);
    if CommentEnd = 0 then
      raise Exception.Create('transform.c has a comment without an end');
    Delete(Result, CommentStart, CommentEnd + 2 - CommentStart);
  until False;
end;

procedure Append(var ABytes: TBytes; const AValue: Integer);
begin
  if (AValue < 0) or (AValue > High(Byte)) then
    raise Exception.CreateFmt('%d is no byte', [AValue]);
  SetLength(ABytes, Length(ABytes) + 1);
  ABytes[High(ABytes)] := AValue;
end;

{ The bytes of a C string literal's adjacent parts, with the escapes the
  source uses: octal, \xHH and single characters. }
function ParseCString(const ASource: string): TBytes;
var
  Digits: string;
  I: Integer;
  IsInside: Boolean;
begin
  Result := nil;
  IsInside := False;
  I := 1;
  while I <= Length(ASource) do
  begin
    if ASource[I] = '"' then
      IsInside := not IsInside
    else if IsInside and (ASource[I] <> '\') then
      Append(Result, Ord(ASource[I]))
    else if IsInside then
    begin
      Inc(I);
      case ASource[I] of
        '0'..'7':
        begin
          Digits := '';
          while (Length(Digits) < 3) and (ASource[I] in ['0'..'7']) do
          begin
            Digits := Digits + ASource[I];
            Inc(I);
          end;
          Dec(I);
          Append(Result, StrToInt('&' + Digits));
        end;
        'x':
        begin
          Append(Result, StrToInt('$' + Copy(ASource, I + 1, 2)));
          Inc(I, 2);
        end;
        'n': Append(Result, 10);
        't': Append(Result, 9);
        '"', '''', '\': Append(Result, Ord(ASource[I]));
      else
        raise Exception.CreateFmt('Unknown escape \%s', [ASource[I]]);
      end;
    end;
    Inc(I);
  end;
end;

{ The items of a C initializer. }
function ParseItems(const ASource: string): TStringArray;
var
  Item, Part: string;
begin
  Result := nil;
  for Part in ASource.Split([',']) do
  begin
    Item := Trim(Part);
    if Item = '' then
      Continue;
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := Item;
  end;
end;

function TransformKind(const AName: string): Integer;
begin
  for Result := 0 to High(TRANSFORM_TYPES) do
    if AName = 'BROTLI_TRANSFORM_' + TRANSFORM_TYPES[Result] then
      Exit;
  raise Exception.CreateFmt('Unknown transform %s', [AName]);
end;

{ Three bytes for each transform: where its prefix is in AAffixes, what it
  does, and where its suffix is. }
function ParseTransforms(const ASource: string;
  const AAffixes: TBytes): TBytes;
var
  I: Integer;
  Items, Offsets: TStringArray;

  procedure AppendAffix(const AIndex: string);
  var
    Offset: Integer;
  begin
    Offset := StrToInt(StringReplace(Offsets[StrToInt(AIndex)], '0x', '$', []));
    if (Offset >= Length(AAffixes)) or
       (Offset + AAffixes[Offset] >= Length(AAffixes)) then
      raise Exception.Create('A transform reads past the affixes');
    Append(Result, Offset);
  end;

begin
  Result := nil;
  Offsets := ParseItems(Section(ASource, 'kPrefixSuffixMap[50] = {', '}'));
  Items := ParseItems(Section(ASource, 'kTransformsData[] = {', '}'));
  if Length(Items) <> TRANSFORM_COUNT * 3 then
    raise Exception.CreateFmt('Expected %d transforms, found %d items',
      [TRANSFORM_COUNT, Length(Items)]);
  I := 0;
  while I < Length(Items) do
  begin
    AppendAffix(Items[I]);
    Append(Result, TransformKind(Items[I + 1]));
    AppendAffix(Items[I + 2]);
    Inc(I, 3);
  end;
end;

procedure AddArray(const ALines: TStrings; const AName: string;
  const AValues: TBytes);
var
  I: Integer;
  Line: string;
begin
  ALines.Add('');
  ALines.Add(Format('  %s: array[0..%d] of Byte = (',
    [AName, High(AValues)]));
  Line := '';
  for I := 0 to High(AValues) do
  begin
    Line := Line + IntToStr(AValues[I]);
    if I = High(AValues) then
      ALines.Add('    ' + Line)
    else if (I + 1) mod BYTES_PER_LINE = 0 then
    begin
      ALines.Add('    ' + Line + ',');
      Line := '';
    end
    else
      Line := Line + ', ';
  end;
  ALines.Add('  );');
end;

procedure Generate(const ACommit, ADictionaryPath, ATransformPath,
  AOutputPath: string);
var
  Affixes, Dictionary: TBytes;
  Line, Source: string;
  Lines: TStringList;
begin
  Dictionary := ReadBytes(ADictionaryPath);
  if (Length(Dictionary) <> DICTIONARY_LENGTH) or
     (CRC32(CRC32(0, nil, 0), @Dictionary[0], Length(Dictionary)) <>
      DICTIONARY_CRC) then
    raise Exception.CreateFmt('%s is not the RFC 7932 dictionary',
      [ADictionaryPath]);
  Source := ReadText(ATransformPath);
  Affixes := ParseCString(Section(Source, 'kPrefixSuffix[217] =', ';'));
  { The literal's implicit terminator, an empty string. }
  Append(Affixes, 0);

  Lines := TStringList.Create;
  try
    Lines.LineBreak := #10;
    Lines.Add('unit HTTPClient.BrotliData;');
    Lines.Add('');
    Lines.Add('{$I Shared.inc}');
    Lines.Add('');
    Lines.Add('// Generated by scripts/generate-brotli-data.pas');
    Lines.Add('// Source: c/common/dictionary.bin and c/common/transform.c of');
    Lines.Add('// github.com/google/brotli at ' + ACommit + ',');
    Lines.Add('// used under its MIT license:');
    Lines.Add('//');
    for Line in LICENSE do
      Lines.Add(TrimRight('// ' + Line));
    Lines.Add('');
    Lines.Add('interface');
    Lines.Add('');
    Lines.Add('const');
    Lines.Add('  // BROTLI_TRANSFORMS: three bytes a transform, its prefix and suffix as');
    Lines.Add('  // offsets in BROTLI_AFFIXES around what it does to the word: a value');
    Lines.Add('  // from BROTLI_OMIT_LAST to BROTLI_OMIT_LAST + 9 drops that many of its');
    Lines.Add('  // last bytes (0 leaves it as it is), one from BROTLI_OMIT_FIRST drops');
    Lines.Add('  // one and more of its first. BROTLI_AFFIXES: strings, each a length');
    Lines.Add('  // byte and that many bytes');
    Lines.Add('  BROTLI_OMIT_LAST = 0;');
    Lines.Add(Format('  BROTLI_UPPERCASE_FIRST = %d;',
      [TransformKind('BROTLI_TRANSFORM_UPPERCASE_FIRST')]));
    Lines.Add(Format('  BROTLI_UPPERCASE_ALL = %d;',
      [TransformKind('BROTLI_TRANSFORM_UPPERCASE_ALL')]));
    Lines.Add(Format('  BROTLI_OMIT_FIRST = %d;',
      [TransformKind('BROTLI_TRANSFORM_OMIT_FIRST_1')]));
    Lines.Add(Format('  BROTLI_TRANSFORM_COUNT = %d;', [TRANSFORM_COUNT]));
    AddArray(Lines, 'BROTLI_TRANSFORMS', ParseTransforms(Source, Affixes));
    AddArray(Lines, 'BROTLI_AFFIXES', Affixes);
    AddArray(Lines, 'BROTLI_DICTIONARY', Dictionary);
    Lines.Add('');
    Lines.Add('implementation');
    Lines.Add('');
    Lines.Add('end.');
    Lines.SaveToFile(AOutputPath);
  finally
    Lines.Free;
  end;
end;

begin
  if ParamCount <> 4 then
  begin
    WriteLn(StdErr, 'Usage: generate-brotli-data COMMIT DICTIONARY.BIN ' +
      'TRANSFORM.C OUTPUT.PAS');
    Halt(1);
  end;
  try
    Generate(ParamStr(1), ParamStr(2), ParamStr(3), ParamStr(4));
  except
    on E: Exception do
    begin
      WriteLn(StdErr, E.Message);
      Halt(1);
    end;
  end;
end.
