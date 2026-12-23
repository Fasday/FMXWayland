{ X Present 1.0 over the UI thread's Xlib connection. }
unit FireLinux.X11.Present;

interface

uses
  FireLinux.X11.Xlib, FireLinux.X11.Surface;

type
  TXPresentEvent = record
    Window, Subscription, Serial, Pixmap: Cardinal;
    Kind: Word;
    UST, MSC: UInt64;
  end;

  TXPresenter = record
  private
    FSubscription, FPixmap: TXID;
    FWidth, FHeight: Integer;
    FSerial: Cardinal;
    FDeadline, FPaintAt: Int64;
    FLastUST, FLastMSC: UInt64;
    FPaintCost: Integer;
    FWaiting: Byte;
    FDisabled: Boolean;
    function Prepare(D: Pointer; W: TXID; Width, Height, Depth: Integer): Boolean;
  public
    procedure Release(D: Pointer);
    procedure Notify(const Event: TXPresentEvent);
    function Busy: Boolean;
    function PaintDelay(Now: Int64): Integer;
    function Expired(Now: Int64): Boolean;
    procedure Submit(D: Pointer; W: TXID; GC: Pointer; const Buffer: IXSurface; Width, Height, Depth: Integer; Alpha, AllowPresent: Boolean; PaintStart: Int64);
  end;

procedure InitPresent(D: Pointer);

function ReadPresent(D: Pointer; var E: TXEvent; out Event: TXPresentEvent): Boolean;

function PresentError(D: Pointer; Error: PXErrorEvent): Boolean;

implementation

uses
  System.SysUtils, Posix.Stdlib, FireLinux.Posix, FireLinux.Log;

const
  CompleteNotify = 1;
  IdleNotify = 2;
  PresentOptionCopy = 2;
  GenericEvent = 35;

type
  // Wire layout from presentproto.h. All XIDs are 32-bit on the wire.
  PRequest = ^TRequest;

  TRequest = packed record
    Major, Minor: Byte;
    Words: Word;
    Arg1, Arg2, Arg3: Cardinal;
    Regions, OffsetAndCrtc, Fences: UInt64;
    Options, Pad: Cardinal;
    TargetMSC, Divisor, Remainder: UInt64;
  end;

  TReply = packed record
    Header, Words, Major, Minor: Cardinal;
    Pad: array[0..3] of Cardinal;
  end;

  TWire = packed record
    Kind, Extension: Byte;
    Sequence: Word;
    Words: Cardinal;
    EventType: Word;
    Detail, Mode: Byte;
    Subscription, Window, Serial: Cardinal;
    case Integer of
      0:
        (Pixmap: Cardinal);
      1:
        (UST, MSC: UInt64);
  end;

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
  Opcode: Integer;
  GetRequest: function(D: Pointer; Code: Byte; Size: NativeUInt): PRequest; cdecl;
  GetData: function(D, Event: Pointer): Integer; cdecl;
  FreeData: procedure(D, Event: Pointer); cdecl;
  AllocID: function(D: Pointer): TXID; cdecl;
  CreatePixmap: function(D: Pointer; W: TXID; Width, Height, Depth: Cardinal): TXID; cdecl;
  FreePixmap: function(D: Pointer; Pixmap: TXID): Integer; cdecl;
  Sync: function(D: Pointer; Discard: Integer): Integer; cdecl;
  NextRequest: function(D: Pointer): NativeUInt; cdecl;
  Checking: Pointer;
  CreateSerial, SelectSerial: NativeUInt;
  CreateFailed, SelectFailed: Boolean;

function Decode(D: Pointer; var Cookie: TCookie; var Wire: TWire): Integer; cdecl;
var
  Event: ^TXPresentEvent;
begin
  Result := 0;
  if (Wire.Kind <> GenericEvent) or not (Wire.EventType in [CompleteNotify, IdleNotify]) or
    ((Wire.EventType = CompleteNotify) and ((Wire.Words < 2) or (Wire.Detail <> 0))) then
    Exit;
  Event := malloc(SizeOf(TXPresentEvent));
  if Event = nil then
    Exit;
  Event^ := Default(TXPresentEvent);
  Event.Window := Wire.Window;
  Event.Subscription := Wire.Subscription;
  Event.Serial := Wire.Serial;
  Event.Kind := Wire.EventType;
  if Wire.EventType = CompleteNotify then
  begin
    Event.UST := Wire.UST;
    Event.MSC := Wire.MSC;
  end
  else
    Event.Pixmap := Wire.Pixmap;
  Cookie.Kind := GenericEvent;
  Cookie.Display := D;
  Cookie.Extension := Wire.Extension;
  Cookie.EventType := Wire.EventType;
  Cookie.Sent := 0;
  Cookie.Data := Event;
  Result := 1;
end;

procedure InitPresent(D: Pointer);
var
  Query: function(D: Pointer; Name: PAnsiChar; Code, Base, Error: PInteger): Integer; cdecl;
  Reply: function(D: Pointer; var R: TReply; Extra, Discard: Integer): Integer; cdecl;
  RegisterCookie: function(D: Pointer; Code: Integer; Handler: Pointer): Pointer; cdecl;
  Code, Base, Error: Integer;
  Req: PRequest;
  R: TReply;
begin
  Opcode := 0;
  if GetEnvironmentVariable('FIRELINUX_X11_PRESENT') = '0' then
    Exit;
  Query := XlibSymbol('XQueryExtension');
  GetRequest := XlibSymbol('_XGetRequest');
  Reply := XlibSymbol('_XReply');
  GetData := XlibSymbol('XGetEventData');
  FreeData := XlibSymbol('XFreeEventData');
  RegisterCookie := XlibSymbol('XESetWireToEventCookie');
  AllocID := XlibSymbol('_XAllocID');
  CreatePixmap := XlibSymbol('XCreatePixmap');
  FreePixmap := XlibSymbol('XFreePixmap');
  Sync := XlibSymbol('XSync');
  NextRequest := XlibSymbol('XNextRequest');
  if not (Assigned(Query) and Assigned(GetRequest) and Assigned(Reply) and Assigned(GetData) and
    Assigned(FreeData) and Assigned(RegisterCookie) and Assigned(AllocID) and Assigned(CreatePixmap) and
    Assigned(FreePixmap) and Assigned(Sync) and Assigned(NextRequest)) then
    Exit;
  if Query(D, 'Present', @Code, @Base, @Error) = 0 then
    Exit;
  LockWire(D);
  try
    Req := GetRequest(D, Code, 12);
    if Req = nil then
      Exit;
    Req.Minor := 0;
    Req.Arg1 := 1;
    Req.Arg2 := 0;
    if (Reply(D, R, 0, 1) = 0) or (R.Major <> 1) then
      Exit;
  finally
    UnlockWire(D);
  end;
  RegisterCookie(D, Code, @Decode);
  Opcode := Code;
end;

function ReadPresent(D: Pointer; var E: TXEvent; out Event: TXPresentEvent): Boolean;
var
  Cookie: TCookie absolute E;
begin
  Result := (Opcode <> 0) and (Cookie.Kind = GenericEvent) and (Cookie.Extension = Opcode) and
    (GetData(D, @E) <> 0);
  if Result then
  try
    Result := Cookie.Data <> nil;
    if Result then
      Move(Cookie.Data^, Event, SizeOf(Event));
  finally
    FreeData(D, @E);
  end;
end;

function PresentError(D: Pointer; Error: PXErrorEvent): Boolean;
begin
  Result := (Checking <> nil) and (D = Checking);
  if not Result then
    Exit;
  if Error.Serial = CreateSerial then
    CreateFailed := True
  else if Error.Serial = SelectSerial then
    SelectFailed := True
  else
    Result := False;
end;

procedure TXPresenter.Release(D: Pointer);
begin
  // Window destruction also destroys the Present event selection.
  if FPixmap <> 0 then
    FreePixmap(D, FPixmap);
  FPixmap := 0;
  FWaiting := 0;
  FLastUST := 0;
  FLastMSC := 0;
  FPaintAt := 0;
  FPaintCost := 0;
end;

function TXPresenter.Prepare(D: Pointer; W: TXID; Width, Height, Depth: Integer): Boolean;
var
  Req: PRequest;
begin
  if FDisabled or (Opcode = 0) then
    Exit(False);
  if (FPixmap <> 0) and (Width = FWidth) and (Height = FHeight) then
    Exit(True);
  Release(D);
  CreateFailed := False;
  SelectFailed := False;
  SelectSerial := 0;
  CreateSerial := NextRequest(D);
  Checking := D;
  try
    FPixmap := CreatePixmap(D, W, Width, Height, Depth);
    if FSubscription = 0 then
    begin
      SelectSerial := NextRequest(D);
      LockWire(D);
      try
        FSubscription := AllocID(D);
        Req := GetRequest(D, Opcode, 16);
        SelectFailed := Req = nil;
        if not SelectFailed then
        begin
          Req.Minor := 3;
          Req.Arg1 := FSubscription;
          Req.Arg2 := W;
          Req.Arg3 := (1 shl CompleteNotify) or (1 shl IdleNotify);
        end;
      finally
        UnlockWire(D);
      end;
    end;
    Sync(D, 0);
  finally
    Checking := nil;
  end;
  if CreateFailed then
    FPixmap := 0;
  FDisabled := (FPixmap = 0) or SelectFailed;
  if FDisabled then
    Exit(False);
  FWidth := Width;
  FHeight := Height;
  WlLog(TWlLogLevel.Debug, 'X11: PresentPixmap %dx%d', [Width, Height]);
  Result := True;
end;

procedure TXPresenter.Notify(const Event: TXPresentEvent);
var
  Period: UInt64;
  Delay: Integer;
begin
  if (Event.Subscription <> FSubscription) or (Event.Serial <> FSerial) then
    Exit;
  if Event.Kind = CompleteNotify then
  begin
    FWaiting := FWaiting and not CompleteNotify;
    FPaintAt := 0;
    // Coalesce invalidations for up to a quarter refresh, including paint
    // cost. Some servers already target the following MSC near mid-period.
    // After any missed refresh, resume immediately. UST is in microseconds
    // and may use a different clock from the client's monotonic timer.
    if (FLastUST <> 0) and (Event.UST > FLastUST) and (Event.MSC > FLastMSC) and
      (Event.MSC - FLastMSC = 1) then
    begin
      Period := Event.UST - FLastUST;
      if (Period >= 4000) and (Period <= 40000) then
      begin
        Delay := Integer(Period div (4 * 1000)) - FPaintCost;
        if Delay > 0 then
          FPaintAt := MonotonicMs + Delay;
      end;
    end;
    FLastUST := Event.UST;
    FLastMSC := Event.MSC;
  end
  else if Event.Pixmap = FPixmap then
    FWaiting := FWaiting and not IdleNotify;
end;

function TXPresenter.Busy: Boolean;
begin
  Result := FWaiting <> 0;
end;

function TXPresenter.PaintDelay(Now: Int64): Integer;
begin
  if Now < FPaintAt then
    Result := FPaintAt - Now
  else
    Result := 0;
end;

function TXPresenter.Expired(Now: Int64): Boolean;
begin
  Result := Busy and (Now >= FDeadline);
  if Result then
  begin
    FDisabled := True;
    FWaiting := 0;
    WlLog(TWlLogLevel.Warning, 'X11: Present timeout, reverting to image upload');
  end;
end;

procedure TXPresenter.Submit(D: Pointer; W: TXID; GC: Pointer; const Buffer: IXSurface; Width, Height, Depth: Integer; Alpha, AllowPresent: Boolean; PaintStart: Int64);
var
  Req: PRequest;
begin
  if AllowPresent and Prepare(D, W, Width, Height, Depth) then
  begin
    Buffer.Present(FPixmap, GC, Alpha);
    LockWire(D);
    try
      Req := GetRequest(D, Opcode, SizeOf(TRequest));
      if Req <> nil then
      begin
        // Target 0 without Async requests the next refresh. Copy guarantees
        // IdleNotify even if this is the last frame the application submits.
        if FSerial = High(Cardinal) then
          FSerial := 0;
        Inc(FSerial);
        Req.Minor := 1;
        Req.Arg1 := W;
        Req.Arg2 := FPixmap;
        Req.Arg3 := FSerial;
        FillChar(Req.Regions, SizeOf(TRequest) - 16, 0);
        Req.Options := PresentOptionCopy;
        FWaiting := CompleteNotify or IdleNotify;
        var Submitted := MonotonicMs;
        FPaintCost := Submitted - PaintStart;
        FDeadline := Submitted + 250;
        Exit;
      end;
    finally
      UnlockWire(D);
    end;
    FDisabled := True;
  end;
  Buffer.Present(W, GC, Alpha);
end;

end.

