{ XInput 2.2 touch events over the Xlib connection already used by FireLinux. }
unit FireLinux.X11.Touch;

interface

uses
  System.Types, FireLinux.X11.Xlib;

type
  TXContact = record
    Window: TXID;
    Seq: NativeInt;
    Phase: Integer;
    Position: TPointF;
  end;

  TXTouch = record
  private
    FOpcode: Integer;
  public
    procedure Initialize(Display: Pointer);
    procedure SelectWindow(Display: Pointer; Window: TXID);
    function Read(Display: Pointer; var E: TXEvent; out Contact: TXContact): Boolean;
  end;

implementation

uses
  Posix.Stdlib;

const
  GenericEvent = 35;
  XISelectEvents = 46;
  XIQueryVersion = 47;
  TouchBegin = 18;
  TouchUpdate = 19;
  TouchEnd = 20;
  AllMasterDevices = 1;

type
  PRequest = ^TRequest;

  TRequest = packed record
    Major, Minor: Byte;
    Words: Word;
    case Integer of
      0:
        (Version, Revision: Word);
      1:
        (Window: Cardinal;
        Count, Pad, Device, MaskWords: Word;
        Mask: Cardinal);
  end;

  TReply = packed record
    Header, Words: Cardinal;
    Version, Revision: Word;
    Pad: array[0..4] of Cardinal;
  end;

  // Fixed prefix of xXIDeviceEvent (XI2proto.h), prior to the variable masks.
  TWire = packed record
    Kind, Extension: Byte;
    Sequence: Word;
    Words: Cardinal;
    EventType, Device: Word;
    Time, Detail, Root, Window, Child: Cardinal;
    RootX, RootY, X, Y: Integer;
  end;

  // XGenericEventCookie uses native alignment, unlike the wire event.
  TCookie = record
    Kind: Integer;
    Serial: NativeUInt;
    Sent: Integer;
    Display: Pointer;
    Extension, EventType: Integer;
    Cookie: Cardinal;
    Data: Pointer;
  end;

var
  GetRequest: function(D: Pointer; Opcode: Byte; Size: NativeUInt): PRequest; cdecl;
  GetData: function(D, Event: Pointer): Integer; cdecl;
  FreeData: procedure(D, Event: Pointer); cdecl;

function Decode(D: Pointer; var Cookie: TCookie; var Wire: TWire): Integer; cdecl;
var
  Contact: ^TXContact;
begin
  Result := 0;
  if (Wire.Words < 4) or (Wire.EventType < TouchBegin) or (Wire.EventType > TouchEnd) then
    Exit;
  // Xlib takes ownership and releases this allocation in XFreeEventData.
  Contact := malloc(SizeOf(TXContact));
  if Contact = nil then
    Exit;
  Contact.Window := Wire.Window;
  Contact.Seq := (NativeInt(Wire.Device) shl 32) or Wire.Detail;
  Contact.Phase := Wire.EventType - TouchBegin;
  Contact.Position := PointF(Wire.X / 65536, Wire.Y / 65536);
  Cookie.Kind := GenericEvent;
  Cookie.Display := D;
  Cookie.Extension := Wire.Extension;
  Cookie.EventType := Wire.EventType;
  Cookie.Sent := Ord(Wire.Kind and $80 <> 0);
  Cookie.Data := Contact;
  Result := 1;
end;

procedure TXTouch.Initialize(Display: Pointer);
var
  Query: function(D: Pointer; Name: PAnsiChar; Opcode, Event, Error: PInteger): Integer; cdecl;
  Reply: function(D: Pointer; var R: TReply; Extra, Discard: Integer): Integer; cdecl;
  RegisterCookie: function(D: Pointer; Opcode: Integer; Handler: Pointer): Pointer; cdecl;
  Opcode, Event, Error: Integer;
  Req: PRequest;
  R: TReply;
begin
  FOpcode := 0;
  Query := XlibSymbol('XQueryExtension');
  GetRequest := XlibSymbol('_XGetRequest');
  Reply := XlibSymbol('_XReply');
  GetData := XlibSymbol('XGetEventData');
  FreeData := XlibSymbol('XFreeEventData');
  RegisterCookie := XlibSymbol('XESetWireToEventCookie');
  if not (Assigned(Query) and Assigned(GetRequest) and Assigned(Reply) and
    Assigned(GetData) and Assigned(FreeData) and Assigned(RegisterCookie)) then
    Exit;
  if Query(Display, 'XInputExtension', @Opcode, @Event, @Error) = 0 then
    Exit;
  LockWire(Display);
  try
    Req := GetRequest(Display, Opcode, 8);
    if Req = nil then
      Exit;
    Req.Minor := XIQueryVersion;
    Req.Version := 2;
    Req.Revision := 2;
    if (Reply(Display, R, 0, 1) = 0) or (R.Version <> 2) or (R.Revision < 2) then
      Exit;
  finally
    UnlockWire(Display);
  end;
  RegisterCookie(Display, Opcode, @Decode);
  FOpcode := Opcode;
end;

procedure TXTouch.SelectWindow(Display: Pointer; Window: TXID);
var
  Req: PRequest;
begin
  if FOpcode = 0 then
    Exit;
  LockWire(Display);
  try
    Req := GetRequest(Display, FOpcode, SizeOf(TRequest));
    if Req = nil then
      Exit;
    Req.Minor := XISelectEvents;
    Req.Window := Window;
    Req.Count := 1;
    Req.Pad := 0;
    Req.Device := AllMasterDevices;
    Req.MaskWords := 1;
    Req.Mask := (1 shl TouchBegin) or (1 shl TouchUpdate) or (1 shl TouchEnd);
  finally
    UnlockWire(Display);
  end;
end;

function TXTouch.Read(Display: Pointer; var E: TXEvent; out Contact: TXContact): Boolean;
var
  Cookie: TCookie absolute E;
begin
  Result := False;
  if (FOpcode = 0) or (Cookie.Kind <> GenericEvent) or (Cookie.Extension <> FOpcode) or
    (GetData(Display, @E) = 0) then
    Exit;
  try
    if Cookie.Data <> nil then
    begin
      Move(Cookie.Data^, Contact, SizeOf(Contact));
      Result := True;
    end;
  finally
    FreeData(Display, @E);
  end;
end;

end.

