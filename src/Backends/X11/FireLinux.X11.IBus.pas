unit FireLinux.X11.IBus;

interface

uses
  System.Types, FireLinux.DBus;

type
  TIBusContext = class
  private
    FBus: TDBusConnection;
    FPath: string;
    function Request(const Member: string; const Args: array of TDBusValue): TDBusMessage;
    function GetFd: Integer;
  public
    constructor Create(const Address: string);
    destructor Destroy; override;
    procedure SetSpot(const Spot: TPoint);
    function ProcessKey(Key, Code, State: Cardinal): Boolean;
    function NextSignal: TDBusMessage;
    property Fd: Integer read GetFd;
  end;

function FindIBusAddress: string;

function IBusText(Value: TDBusValue): TDBusValue;

function IBusUnwrap(Value: TDBusValue): TDBusValue;

implementation

uses
  System.SysUtils, System.IOUtils;

const
  Service = 'org.freedesktop.IBus';
  InputContext = 'org.freedesktop.IBus.InputContext';
  MethodTimeout = 250;
  CapPreeditText = 1;
  CapFocus = 8;

function ReadAddressFile(const Name: string): string;
var
  Line: string;
begin
  Result := '';
  if TFile.Exists(Name) then
    for Line in TFile.ReadAllLines(Name, TEncoding.UTF8) do
      if Line.StartsWith('IBUS_ADDRESS=') then
        Exit(Line.Substring(13).Trim);
end;

function FindIBusAddress: string;
var
  Name, Config, Machine, Host, Display, SocketName: string;
  Sep: Integer;
begin
  Result := GetEnvironmentVariable('IBUS_ADDRESS');
  if Result <> '' then
    Exit;
  Name := GetEnvironmentVariable('IBUS_ADDRESS_FILE');
  if Name <> '' then
    Exit(ReadAddressFile(Name));
  Config := GetEnvironmentVariable('XDG_CONFIG_HOME');
  if Config = '' then
    Config := TPath.Combine(GetHomePath, '.config');
  Config := TPath.Combine(Config, 'ibus/bus');
  Name := '/var/lib/dbus/machine-id';
  if not TFile.Exists(Name) then
    Name := '/etc/machine-id';
  if not TFile.Exists(Name) then
    Exit;
  Machine := TFile.ReadAllText(Name, TEncoding.UTF8).Trim;
  SocketName := GetEnvironmentVariable('WAYLAND_DISPLAY');
  if (SocketName <> '') and (ExtractFileName(SocketName) = SocketName) then
  begin
    Result := ReadAddressFile(TPath.Combine(Config, Machine + '-unix-' + SocketName));
    if Result <> '' then
      Exit;
  end;
  Display := GetEnvironmentVariable('DISPLAY');
  Sep := LastDelimiter(':', Display);
  if Sep = 0 then
    Exit;
  Host := Copy(Display, 1, Sep - 1);
  if Host = '' then
    Host := 'unix';
  Display := Copy(Display, Sep + 1, MaxInt);
  Sep := Pos('.', Display);
  if Sep <> 0 then
    SetLength(Display, Sep - 1);
  Result := ReadAddressFile(TPath.Combine(Config, Machine + '-' + Host + '-' + Display));
end;

function IBusUnwrap(Value: TDBusValue): TDBusValue;
begin
  Result := nil;
  if (Value <> nil) and (Value.Signature = 'v') and (Value.Children.Count = 1) then
    Result := Value.Children[0];
end;

function IBusText(Value: TDBusValue): TDBusValue;
begin
  Result := IBusUnwrap(Value);
  if (Result = nil) or (Result.Signature <> '(sa{sv}sv)') or
    (Result.Children[0].Text <> 'IBusText') then
    Result := nil;
end;

constructor TIBusContext.Create(const Address: string);
var
  Arg: TDBusValue;
  Reply: TDBusMessage;
  Member: string;
begin
  inherited Create;
  FBus := TDBusConnection.Create(nil, Address);
  for Member in ['UpdatePreeditText', 'UpdatePreeditTextWithMode', 'ShowPreeditText', 'HidePreeditText', 'CommitText', 'ForwardKeyEvent'] do
    FBus.Subscribe(InputContext, Member);
  Arg := TDBusValue.Str('firelinux');
  try
    Reply := FBus.Call(Service, '/org/freedesktop/IBus', Service, 'CreateInputContext', [Arg], MethodTimeout);
    try
      if (Reply.Signature <> 'o') or (Reply.Body.Count <> 1) then
        raise EDBusError.Create('Invalid IBus input context');
      FPath := Reply.Body[0].Text;
    finally
      Reply.Free;
    end;
  finally
    Arg.Free;
  end;
  Request('SetCapabilities', [TDBusValue.UInt(CapPreeditText or CapFocus)]).Free;
  Request('FocusIn', []).Free;
end;

destructor TIBusContext.Destroy;
begin
  try
    if FPath <> '' then
    try
      FBus.Call(Service, FPath, 'org.freedesktop.IBus.Service', 'Destroy', [], MethodTimeout).Free;
    except
      on E: EDBusError do
        ; // The daemon also drops the context when its private client disconnects.
    end;
  finally
    FBus.Free;
    inherited;
  end;
end;

function TIBusContext.Request(const Member: string; const Args: array of TDBusValue): TDBusMessage;
var
  Arg: TDBusValue;
begin
  try
    Result := FBus.Call(Service, FPath, InputContext, Member, Args, MethodTimeout);
  finally
    for Arg in Args do
      Arg.Free;
  end;
end;

function TIBusContext.GetFd: Integer;
begin
  Result := FBus.Fd;
end;

function IntArg(Value: Integer): TDBusValue;
begin
  Result := TDBusValue.Create('i');
  Result.Number := Cardinal(Value);
end;

procedure TIBusContext.SetSpot(const Spot: TPoint);
begin
  Request('SetCursorLocation', [IntArg(Spot.X), IntArg(Spot.Y), IntArg(1), IntArg(1)]).Free;
end;

function TIBusContext.ProcessKey(Key, Code, State: Cardinal): Boolean;
var
  Reply: TDBusMessage;
begin
  Reply := Request('ProcessKeyEvent', [TDBusValue.UInt(Key), TDBusValue.UInt(Code), TDBusValue.UInt(State)]);
  try
    if (Reply.Signature <> 'b') or (Reply.Body.Count <> 1) then
      raise EDBusError.Create('Invalid IBus key response');
    Result := Reply.Body[0].Number <> 0;
  finally
    Reply.Free;
  end;
end;

function TIBusContext.NextSignal: TDBusMessage;
begin
  repeat
    Result := FBus.WaitSignal(FPath, InputContext, '', 0);
    if (Result = nil) or (Result.Sender = Service) then
      Exit;
    Result.Free;
  until False;
end;

end.

