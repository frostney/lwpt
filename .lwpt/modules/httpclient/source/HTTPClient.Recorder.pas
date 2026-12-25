unit HTTPClient.Recorder;

{ Fills in the exchange of the hop a request is making, and reports it once
  what it led to is known. }

{$I Shared.inc}

interface

uses
  SysUtils,

  HTTPClient.Types;

type
  { Without an event it does nothing. }
  THTTPExchangeRecorder = class
  private
    FOnExchange: THTTPExchangeEvent;
    FExchange: THTTPExchange;
    FStep: THTTPExchangeStep;
    FStepStarted: Int64;
    { A step has begun and not ended. }
    FInStep: Boolean;
    { A hop has begun and was not reported yet. }
    FInHop: Boolean;
  public
    constructor Create(const AOnExchange: THTTPExchangeEvent);

    procedure BeginHop(const AMethod, AURL: string);
    { Ends the step under way, if any, and begins AStep. }
    procedure BeginStep(const AStep: THTTPExchangeStep);
    { Ends the step under way, if any: what follows belongs to none. }
    procedure EndStep;
    procedure SetRemoteAddress(const AAddress: string);
    procedure SetRequest(const AHeaders: THTTPHeaders;
      const AHeaderBytes, ABodyBytes: Integer);
    { AResponse needs no body yet. }
    procedure SetResponse(const AProtocol: string;
      const AResponse: THTTPResponse; const AHeaderBytes: Integer);
    { The hop's response has been read; ReportHop or FailHop follows. }
    procedure EndHop(const ABodyBytes: Integer);
    { Reports the hop under way, if any. }
    procedure ReportHop;
    { Reports it as the one the request failed at. }
    procedure FailHop(const AError: Exception);
  end;

implementation

uses
  HTTPClient.Clock;

constructor THTTPExchangeRecorder.Create(
  const AOnExchange: THTTPExchangeEvent);
begin
  inherited Create;
  FOnExchange := AOnExchange;
end;

procedure THTTPExchangeRecorder.BeginHop(const AMethod, AURL: string);
var
  Step: THTTPExchangeStep;
begin
  if not Assigned(FOnExchange) then
    Exit;
  FExchange := Default(THTTPExchange);
  FExchange.Method := AMethod;
  FExchange.URL := AURL;
  for Step := Low(THTTPExchangeStep) to High(THTTPExchangeStep) do
    FExchange.StepNanoseconds[Step] := HTTP_STEP_NOT_MADE;
  FExchange.StartedEpochNanoseconds := EpochNanoseconds;
  FExchange.StartedNanoseconds := MonotonicNanoseconds;
  FInHop := True;
end;

procedure THTTPExchangeRecorder.BeginStep(const AStep: THTTPExchangeStep);
begin
  EndStep;
  if not FInHop then
    Exit;
  FStep := AStep;
  FStepStarted := MonotonicNanoseconds;
  FInStep := True;
end;

procedure THTTPExchangeRecorder.EndStep;
begin
  if FInStep then
    FExchange.StepNanoseconds[FStep] := MonotonicNanoseconds - FStepStarted;
  FInStep := False;
end;

procedure THTTPExchangeRecorder.SetRemoteAddress(const AAddress: string);
begin
  FExchange.RemoteAddress := AAddress;
end;

procedure THTTPExchangeRecorder.SetRequest(const AHeaders: THTTPHeaders;
  const AHeaderBytes, ABodyBytes: Integer);
begin
  FExchange.RequestHeaders := AHeaders;
  FExchange.RequestHeaderBytes := AHeaderBytes;
  FExchange.RequestBodyBytes := ABodyBytes;
end;

procedure THTTPExchangeRecorder.SetResponse(const AProtocol: string;
  const AResponse: THTTPResponse; const AHeaderBytes: Integer);
begin
  if not FInHop then
    Exit;
  FExchange.ResponseProtocol := AProtocol;
  FExchange.StatusCode := AResponse.StatusCode;
  FExchange.StatusText := AResponse.StatusText;
  FExchange.ResponseHeaders := Copy(AResponse.Headers);
  FExchange.ResponseHeaderBytes := AHeaderBytes;
end;

procedure THTTPExchangeRecorder.EndHop(const ABodyBytes: Integer);
begin
  EndStep;
  if not FInHop then
    Exit;
  FExchange.ResponseBodyBytes := ABodyBytes;
  FExchange.FinishedNanoseconds := MonotonicNanoseconds;
end;

procedure THTTPExchangeRecorder.ReportHop;
begin
  if not FInHop then
    Exit;
  FInHop := False;
  FOnExchange(FExchange);
end;

procedure THTTPExchangeRecorder.FailHop(const AError: Exception);
begin
  EndStep;
  if FExchange.FinishedNanoseconds = 0 then
    FExchange.FinishedNanoseconds := MonotonicNanoseconds;
  FExchange.Error := string(AError.Message);
  if AError is EHTTPDestinationDenied then
    FExchange.DeniedScope := EHTTPDestinationDenied(AError).Scope;
  ReportHop;
end;

end.
