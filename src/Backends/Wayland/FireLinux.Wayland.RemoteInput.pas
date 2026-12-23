unit FireLinux.Wayland.RemoteInput;

interface

uses
  FireLinux.DBus;

function OpenRemote(const Parent: string; const Pump: TDBusPump): Boolean;

procedure CloseRemote;

function RemoteSelected: Boolean;

function RemoteMotion(X, Y: Single): Boolean;

function RemoteButton(Button: Integer; Down: Boolean): Boolean;

function RemoteWheel(H, V: Integer): Boolean;

function RemoteKey(Key: Cardinal; Ch: Char; State: Integer; Down: Boolean): Boolean;

implementation

uses
  System.SysUtils, System.Math, FireLinux.Portal, FireLinux.Log, FireLinux.Keys,
  FireLinux.Desktop;

const
  Destination = 'org.freedesktop.portal.Desktop';
  PortalPath = '/org/freedesktop/portal/desktop';
  Remote = 'org.freedesktop.portal.RemoteDesktop';
  Session = 'org.freedesktop.portal.Session';
  ScreenCast = 'org.freedesktop.portal.ScreenCast';

var
  Bus: TDBusConnection;
  Handle: string;
  Stream: Cardinal;
  Selected: Boolean;
  Keys: TGeneratedKeys;
  Buttons: Integer;

function RemoteSelected: Boolean;
begin
  Result := Selected;
end;

function PathArg: TDBusValue;
begin
  Result := TDBusValue.Str(Handle, 'o');
end;

function Options: TDBusValue;
begin
  Result := TDBusValue.Create('a{sv}');
end;

function OpenRemote(const Parent: string; const Pump: TDBusPump): Boolean;
var
  Id: TGUID;
  Opt, Data, Devices, Streams, H: TDBusValue;
begin
  Result := False;
  if Selected or (Bus <> nil) then
    Exit;
  Bus := TDBusConnection.Create(Pump);
  try
    CreateGUID(Id);
    Opt := Options;
    Opt.AddOption('session_handle_token', TDBusValue.Str('fire_' +
        GUIDToString(Id).Replace('{', '').Replace('}', '').Replace('-', '')));
    Data := DesktopPortalRequest(Bus, Remote, 'CreateSession', [Opt]);
    if Data = nil then
      Exit;
    try
      H := Data.Item('session_handle');
      if (H = nil) or ((H.Signature <> 's') and (H.Signature <> 'o')) or
        not H.Text.StartsWith(PortalPath + '/session/') then
        Exit;
      Handle := H.Text;
    finally
      Data.Free;
    end;
    Bus.Subscribe(Session, 'Closed');
    Bus.AddMatch('type=''signal'',sender=''' + Destination + ''',interface=''' +
      Session + ''',member=''Closed'',path=''' + Handle + '''');
    Opt := Options;
    Opt.AddOption('types', TDBusValue.UInt(3)); // keyboard and pointer
    Data := DesktopPortalRequest(Bus, Remote, 'SelectDevices', [PathArg, Opt]);
    if Data = nil then
      Exit;
    Data.Free;
    // Absolute coordinates require one monitor stream. We only need its node ID,
    // never open a PipeWire connection or consume any video frames.
    Opt := Options;
    Opt.AddOption('types', TDBusValue.UInt(1));
    Opt.AddOption('multiple', TDBusValue.Bool(False));
    Data := DesktopPortalRequest(Bus, ScreenCast, 'SelectSources', [PathArg, Opt]);
    if Data = nil then
      Exit;
    Data.Free;
    Data := DesktopPortalRequest(Bus, Remote, 'Start', [PathArg, TDBusValue.Str(Parent), Options]);
    if Data = nil then
      Exit;
    try
      Devices := Data.Item('devices');
      Streams := Data.Item('streams');
      if (Devices = nil) or (Devices.Signature <> 'u') or (Devices.Number and 3 <> 3) or
        (Streams = nil) or (Streams.Signature <> 'a(ua{sv})') or (Streams.Children.Count <> 1) then
        Exit;
      Stream := Streams.Children[0].Children[0].Number;
    finally
      Data.Free;
    end;
    Bus.StopPumping;
    Selected := True;
    Result := True;
  finally
    if not Result then
      CloseRemote;
  end;
end;

function Signed(Value: Integer): TDBusValue;
begin
  Result := TDBusValue.Create('i');
  Result.Number := Cardinal(Value);
end;

function Coord(Value: Double): TDBusValue;
begin
  Result := TDBusValue.Create('d');
  Move(Value, Result.Number, SizeOf(Value));
end;

function Notify(const Method: string; const Args: array of TDBusValue): Boolean;
var
  V: TDBusValue;
  Closed: TDBusMessage;
begin
  Result := False;
  try
    if Bus = nil then
      Exit;
    try
      Closed := Bus.WaitSignal(Handle, Session, 'Closed', 0);
      if Closed <> nil then
      begin
        Closed.Free;
        FreeAndNil(Bus);
        Exit;
      end;
      Bus.Call(Destination, PortalPath, Remote, 'Notify' + Method, Args, 1000).Free;
      Result := True;
    except
      on E: EDBusError do
      begin
        WlLog(TWlLogLevel.Warning, 'Remote input: %s', [E.Message]);
        // Stay in failed remote mode until EndRemoteInput. A rejected event
        // must never be redirected to a local control.
        FreeAndNil(Bus);
      end;
    end;
  finally
    for V in Args do
      V.Free;
  end;
end;

function RemoteMotion(X, Y: Single): Boolean;
begin
  Result := (X >= 0) and (Y >= 0) and Notify('PointerMotionAbsolute',
    [PathArg, Options, TDBusValue.UInt(Stream), Coord(X), Coord(Y)]);
end;

function RemoteButton(Button: Integer; Down: Boolean): Boolean;
const
  Codes: array[1..3] of Integer = ($110, $112, $111);
var
  N: Integer;
begin
  N := MouseButtonNumber(Button);
  Result := (N > 0) and Notify('PointerButton', [PathArg, Options, Signed(Codes[N]), TDBusValue.UInt(Ord(Down))]);
  if Result then
    if Down then
      Buttons := Buttons or (1 shl N)
    else
      Buttons := Buttons and not (1 shl N);
end;

function RemoteWheel(H, V: Integer): Boolean;
begin
  Result := ((V = 0) or Notify('PointerAxisDiscrete', [PathArg, Options, TDBusValue.UInt(0), Signed(-V)])) and
    ((H = 0) or Notify('PointerAxisDiscrete', [PathArg, Options, TDBusValue.UInt(1), Signed(H)]));
end;

function Emit(Code: Cardinal; Down: Boolean): Boolean;
begin
  if Code >= ModifierBase then
    Code := ModifierSymbols[Code - ModifierBase];
  Result := Notify('KeyboardKeysym', [PathArg, Options, Signed(Code), TDBusValue.UInt(Ord(Down))]);
end;

function RemoteKey(Key: Cardinal; Ch: Char; State: Integer; Down: Boolean): Boolean;
begin
  Result := Keys.Send(VirtualKeySym(Key, Ch), State and not ModifierState(Key), Down, Emit);
end;

procedure CloseRemote;
var
  I: Integer;
begin
  if Bus <> nil then
    Bus.StopPumping;
  Keys.ReleaseAll(Emit);
  for I := 1 to 3 do
    if Buttons and (1 shl I) <> 0 then
      RemoteButton(I, False);
  Buttons := 0;
  if (Bus <> nil) and (Handle <> '') then
  try
    Bus.Call(Destination, Handle, Session, 'Close', [], 500).Free;
  except
    on E: EDBusError do
      ; // disconnected or already revoked
  end;
  FreeAndNil(Bus);
  Handle := '';
  Selected := False;
end;

initialization

finalization
  CloseRemote;

end.

