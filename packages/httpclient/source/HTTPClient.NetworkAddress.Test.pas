{ HTTPClient.NetworkAddress.Test — addresses as text, networks, and the IPv4
  hosts IPv6 addresses stand for. HTTPClient.Test covers which addresses are
  globally reachable. }

program HTTPClient.NetworkAddress.Test;

{$I Shared.inc}

uses
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}

  TestingPascalLibrary,

  HTTPClient.NetworkAddress;

type
  TNetworkAddressTests = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestIPv4Text;
    procedure TestIPv6Text;
    procedure TestRefusedText;
    procedure TestEquality;
    procedure TestNetworks;
    procedure TestRefusedNetworks;
    procedure TestTranslatedAddresses;
    procedure TestPrivateAddresses;
  end;

const
  NO_ADDRESS = 'none';

{ AText parsed and written again. }
function Reformatted(const AText: string): string;
var
  Address: TNetworkAddress;
begin
  if TryParseIPAddress(AText, Address) then
    Result := FormatIPAddress(Address)
  else
    Result := NO_ADDRESS;
end;

function Contains(const ANetwork, AAddress: string): Boolean;
var
  Address, Network: TNetworkAddress;
  PrefixLength: Integer;
begin
  Result := TryParseCIDR(ANetwork, Network, PrefixLength) and
    TryParseIPAddress(AAddress, Address) and
    IsAddressInNetwork(Address, Network, PrefixLength);
end;

function Translated(const AText: string): string;
var
  Address, IPv4: TNetworkAddress;
begin
  if TryParseIPAddress(AText, Address) and
     TryGetTranslatedIPv4(Address, IPv4) then
    Result := FormatIPAddress(IPv4)
  else
    Result := NO_ADDRESS;
end;

procedure TNetworkAddressTests.TestIPv4Text;
begin
  Expect<string>(Reformatted('0.0.0.0')).ToBe('0.0.0.0');
  Expect<string>(Reformatted('192.0.2.255')).ToBe('192.0.2.255');
end;

procedure TNetworkAddressTests.TestIPv6Text;
begin
  { RFC 5952: lower case, no leading zeros, the longest run of at least two
    zero groups shortened, the first of equal ones. }
  Expect<string>(Reformatted('2001:DB8:0:0:0:0:0:1')).ToBe('2001:db8::1');
  Expect<string>(Reformatted('2001:0db8:0:1:1:1:1:1')).ToBe(
    '2001:db8:0:1:1:1:1:1');
  Expect<string>(Reformatted('2001:0:0:1:0:0:0:1')).ToBe('2001:0:0:1::1');
  Expect<string>(Reformatted('2001:db8:0:0:1:0:0:1')).ToBe(
    '2001:db8::1:0:0:1');
  Expect<string>(Reformatted('::')).ToBe('::');
  Expect<string>(Reformatted('1::')).ToBe('1::');
  Expect<string>(Reformatted('[::1]')).ToBe('::1');
  Expect<string>(Reformatted('1:2:3:4:5:6:7:8')).ToBe('1:2:3:4:5:6:7:8');
  { One host has one spelling. }
  Expect<string>(Reformatted('::ffff:192.0.2.1')).ToBe('192.0.2.1');
  Expect<string>(Reformatted('::ffff:c000:201')).ToBe('192.0.2.1');
  Expect<string>(Reformatted('64:ff9b::192.0.2.1')).ToBe(
    '64:ff9b::c000:201');
end;

procedure TNetworkAddressTests.TestRefusedText;
begin
  Expect<string>(Reformatted('')).ToBe(NO_ADDRESS);
  Expect<string>(Reformatted('127.1')).ToBe(NO_ADDRESS);
  Expect<string>(Reformatted('010.0.0.1')).ToBe(NO_ADDRESS);
  Expect<string>(Reformatted('1.2.3.256')).ToBe(NO_ADDRESS);
  Expect<string>(Reformatted('[1.2.3.4]')).ToBe(NO_ADDRESS);
  Expect<string>(Reformatted('fe80::1%1')).ToBe(NO_ADDRESS);
  Expect<string>(Reformatted('[::1')).ToBe(NO_ADDRESS);
  Expect<string>(Reformatted(':1:2:3:4:5:6:7')).ToBe(NO_ADDRESS);
  Expect<string>(Reformatted('1:2:3:4:5:6:7::8')).ToBe(NO_ADDRESS);
  Expect<string>(Reformatted('1.2.3.4::')).ToBe(NO_ADDRESS);
  Expect<string>(Reformatted('example.com')).ToBe(NO_ADDRESS);
end;

procedure TNetworkAddressTests.TestEquality;
var
  Address, Other: TNetworkAddress;
begin
  TryParseIPAddress('::1', Address);
  TryParseIPAddress('0:0::1', Other);
  Expect<Boolean>(AddressesEqual(Address, Other)).ToBe(True);
  TryParseIPAddress('::2', Other);
  Expect<Boolean>(AddressesEqual(Address, Other)).ToBe(False);
  { The same first bytes in another family. }
  TryParseIPAddress('1.2.3.4', Address);
  TryParseIPAddress('102:304::', Other);
  Expect<Boolean>(AddressesEqual(Address, Other)).ToBe(False);
end;

procedure TNetworkAddressTests.TestNetworks;
begin
  Expect<Boolean>(Contains('10.0.0.0/8', '10.255.0.1')).ToBe(True);
  Expect<Boolean>(Contains('10.0.0.0/8', '11.0.0.1')).ToBe(False);
  Expect<Boolean>(Contains('192.0.2.128/25', '192.0.2.127')).ToBe(False);
  Expect<Boolean>(Contains('192.0.2.128/25', '192.0.2.200')).ToBe(True);
  Expect<Boolean>(Contains('0.0.0.0/0', '203.0.113.9')).ToBe(True);
  Expect<Boolean>(Contains('0.0.0.0/0', '::1')).ToBe(False);
  Expect<Boolean>(Contains('2001:db8::/33', '2001:db8:7fff::1')).ToBe(True);
  Expect<Boolean>(Contains('2001:db8::/33', '2001:db8:8000::1')).ToBe(False);
  Expect<Boolean>(Contains('::ffff:10.0.0.0/104', '10.1.2.3')).ToBe(True);
end;

procedure TNetworkAddressTests.TestRefusedNetworks;
var
  Network: TNetworkAddress;
  PrefixLength: Integer;

  function IsNetwork(const AText: string): Boolean;
  begin
    Result := TryParseCIDR(AText, Network, PrefixLength);
  end;

begin
  Expect<Boolean>(IsNetwork('10.0.0.0')).ToBe(False);
  Expect<Boolean>(IsNetwork('10.0.0.0/33')).ToBe(False);
  Expect<Boolean>(IsNetwork('::/129')).ToBe(False);
  Expect<Boolean>(IsNetwork('10.0.0.0/')).ToBe(False);
  Expect<Boolean>(IsNetwork('10.0.0.0/-1')).ToBe(False);
  Expect<Boolean>(IsNetwork('10.0.0.0/8/8')).ToBe(False);
  Expect<Boolean>(IsNetwork('10/8')).ToBe(False);
end;

procedure TNetworkAddressTests.TestTranslatedAddresses;
begin
  Expect<string>(Translated('64:ff9b::a00:1')).ToBe('10.0.0.1');
  Expect<string>(Translated('2002:7f00:1::')).ToBe('127.0.0.1');
  Expect<string>(Translated('2001:db8::1')).ToBe(NO_ADDRESS);
  Expect<string>(Translated('10.0.0.1')).ToBe(NO_ADDRESS);
end;

procedure TNetworkAddressTests.TestPrivateAddresses;
begin
  Expect<Boolean>(IsPrivateNetworkAddress('192.168.1.1')).ToBe(True);
  Expect<Boolean>(IsPrivateNetworkAddress('fd00::1')).ToBe(True);
  Expect<Boolean>(IsPrivateNetworkAddress('8.8.8.8')).ToBe(False);
  Expect<Boolean>(IsPrivateNetworkAddress('2606:4700::1111')).ToBe(False);
  Expect<Boolean>(IsPrivateNetworkAddress('example.com')).ToBe(True);
end;

procedure TNetworkAddressTests.SetupTests;
begin
  Test('writes an IPv4 address as it reads it', TestIPv4Text);
  Test('writes the short form of an IPv6 address', TestIPv6Text);
  Test('refuses other spellings', TestRefusedText);
  Test('compares addresses, not spellings', TestEquality);
  Test('finds an address in a network', TestNetworks);
  Test('refuses text that is no network', TestRefusedNetworks);
  Test('finds the IPv4 host behind a translated address',
    TestTranslatedAddresses);
  Test('takes an address that is not globally reachable as private',
    TestPrivateAddresses);
end;

begin
  TestRunnerProgram.AddSuite(TNetworkAddressTests.Create('Network addresses'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.
