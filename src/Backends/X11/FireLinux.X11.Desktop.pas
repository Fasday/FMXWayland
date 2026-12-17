{ X11 desktop capture, XFIXES and XTEST over FireLinux's UI-thread Xlib connection. }
unit FireLinux.X11.Desktop;

{$POINTERMATH ON}

interface

uses
  FireLinux.X11.Xlib;

procedure InitDesktop(D: Pointer; Root: TXID);

procedure CloseDesktop;

function ScreenImage: Pointer; cdecl;

function EmptyCursor: TXID;

function CursorImage(var HotX, HotY: Integer): Pointer; cdecl;

function CursorSerial: Pointer; cdecl;

function SendMotion(X, Y: Integer): Boolean;

function SendButton(Button: Integer; Down: Boolean): Boolean;

function SendWheel(DX, DY: Single): Boolean; cdecl;

function SendKey(Key: Cardinal; Ch: Char; State: Integer; Down: Boolean): Boolean;

implementation

uses
  System.Math, System.SysUtils, FMUX.Api, FireLinux.Cairo, FireLinux.Desktop,
  FireLinux.Keys, FireLinux.Xkb;

type
  // Wire layouts from xfixesproto.h and xtestproto.h (no native-size XIDs).
  TReply = packed record
    Header, Words: Cardinal;
    X, Y: SmallInt;
    Width, Height, HotX, HotY: Word;
    Serial, Pad1, Pad2: Cardinal;
  end;

  PInput = ^TInput;

  TInput = packed record
    Major, Minor: Byte;
    Words: Word;
    Kind, Detail: Byte;
    Pad: Word;
    Time, Root, Pad1, Pad2: Cardinal;
    X, Y: SmallInt;
    Pad3, Pad4: Cardinal;
  end;

var
  Display: Pointer;
  RootWindow: TXID;
  Fixes, Test: Integer;
  Buttons: Integer;
  Keys: TGeneratedKeys;
  QueryExtension: function(D: Pointer; Name: PAnsiChar; Opcode, Event, Error: PInteger): Integer; cdecl;
  GetRequest: function(D: Pointer; Opcode: Byte; Size: NativeUInt): PByte; cdecl;
  Reply: function(D: Pointer; var R: TReply; Extra, Discard: Integer): Integer; cdecl;
  ReadData: function(D, Data: Pointer; Size: NativeInt): Integer; cdecl;
  SkipWords: procedure(D: Pointer; Size: NativeUInt); cdecl;
  GetImage: function(D: Pointer; W: TXID; X, Y: Integer; Width, Height: Cardinal; Planes: NativeUInt; Format: Integer): PXImage; cdecl;
  GetPixel: function(Image: PXImage; X, Y: Integer): NativeUInt; cdecl;
  Lookup: function(D: Pointer; Code: Byte; Group, Level: Integer): TXID; cdecl;
  GroupState: function(D: Pointer; Device: Cardinal; State: Pointer): Integer; cdecl;
  Keycode: function(D: Pointer; Sym: TXID): Byte; cdecl;
  QueryKeys: function(D, Map: Pointer): Integer; cdecl;
  Borrowed: array[0..3] of Boolean;

procedure InitDesktop(D: Pointer; Root: TXID);
var
  Event, Error: Integer;
  Req: PByte;
  R: TReply;
begin
  Display := D;
  RootWindow := Root;
  GetImage := XlibSymbol('XGetImage');
  GetPixel := XlibSymbol('XGetPixel');
  Lookup := XlibSymbol('XkbKeycodeToKeysym');
  GroupState := XlibSymbol('XkbGetState');
  Keycode := XlibSymbol('XKeysymToKeycode');
  QueryKeys := XlibSymbol('XQueryKeymap');
  QueryExtension := XlibSymbol('XQueryExtension');
  GetRequest := XlibSymbol('_XGetRequest');
  Reply := XlibSymbol('_XReply');
  ReadData := XlibSymbol('_XRead');
  SkipWords := XlibSymbol('_XEatDataWords');
  Fixes := 0;
  Test := 0;
  if not (Assigned(QueryExtension) and Assigned(GetRequest) and Assigned(Reply)) then
    Exit;
  if Assigned(ReadData) and Assigned(SkipWords) and
    (QueryExtension(D, 'XFIXES', @Fixes, @Event, @Error) <> 0) then
  begin
    LockWire(D);
    try
      Req := GetRequest(D, Fixes, 12);
      if Req = nil then
        Fixes := 0
      else
      begin
        Req[1] := 0; // QueryVersion 1.0
        PCardinal(Req + 4)^ := 1;
        PCardinal(Req + 8)^ := 0;
        if Reply(D, R, 0, 1) = 0 then
          Fixes := 0;
      end;
    finally
      UnlockWire(D);
    end;
  end
  else
    Fixes := 0;
  if QueryExtension(D, 'XTEST', @Test, @Event, @Error) = 0 then
    Test := 0;
end;

function Channel(Value, Mask: Cardinal): Cardinal;
begin
  if Mask = 0 then
    Exit(0);
  Value := Value and Mask;
  while (Mask and 1) = 0 do
  begin
    Value := Value shr 1;
    Mask := Mask shr 1;
  end;
  Result := (UInt64(Value) * 255 + Mask div 2) div Mask;
end;

function ScreenImage: Pointer; cdecl;
var
  Root: TXID;
  X, Y: Integer;
  W, H, Border, Depth, Pixel: Cardinal;
  Image: PXImage;
  B: PFmuxBitmap;
  Row, Dest: PCardinal;
  Fast: Boolean;
begin
  Result := nil;
  if (Display = nil) or not Assigned(GetImage) or
    (XGetGeometry(Display, RootWindow, @Root, @X, @Y, @W, @H, @Border, @Depth) = 0) or
    (W = 0) or (H = 0) or (UInt64(W) * H > 67108864) then
    Exit;
  Image := GetImage(Display, RootWindow, 0, 0, W, H, High(NativeUInt), 2); // ZPixmap
  if Image = nil then
    Exit;
  try
    Fast := (Image.BitsPerPixel = 32) and (Image.ByteOrder = 0) and
      (Image.RedMask = $FF0000) and (Image.GreenMask = $FF00) and (Image.BlueMask = $FF);
    if (Image.Data = nil) or (Image.RedMask = 0) or (not Fast and not Assigned(GetPixel)) then
      Exit;
    B := FmuxBitmapCreate(W, H, nil);
    Dest := B.Data;
    for Y := 0 to Integer(H) - 1 do
    begin
      Row := PCardinal(PByte(Image.Data) + Y * Image.BytesPerLine);
      for X := 0 to Integer(W) - 1 do
      begin
        if Fast then
          Pixel := Row[X]
        else
        begin
          Pixel := GetPixel(Image, X, Y);
          Pixel := (Channel(Pixel, Image.RedMask) shl 16) or
            (Channel(Pixel, Image.GreenMask) shl 8) or Channel(Pixel, Image.BlueMask);
        end;
        Dest^ := Pixel or $FF000000;
        Inc(Dest);
      end;
    end;
    Result := B;
  finally
    XDestroyImage(Image);
  end;
end;

// A transparent cursor for our windows only. Do not hide the pointer on the root.
function EmptyCursor: TXID;
var
  CreateBitmap: function(D: Pointer; W: TXID; Data: Pointer; Width, Height: Cardinal): TXID; cdecl;
  CreateCursor: function(D: Pointer; Source, Mask: TXID; Fore, Back: Pointer; X, Y: Cardinal): TXID; cdecl;
  FreePixmap: function(D: Pointer; Pixmap: TXID): Integer; cdecl;
  ZeroColor: array[0..1] of UInt64;
  Blank: Byte;
  Mask: TXID;
begin
  Result := 0;
  CreateBitmap := XlibSymbol('XCreateBitmapFromData');
  CreateCursor := XlibSymbol('XCreatePixmapCursor');
  FreePixmap := XlibSymbol('XFreePixmap');
  if not (Assigned(CreateBitmap) and Assigned(CreateCursor) and Assigned(FreePixmap)) then
    Exit;
  Blank := 0;
  Mask := CreateBitmap(Display, RootWindow, @Blank, 1, 1);
  if Mask = 0 then
    Exit;
  try
    FillChar(ZeroColor, SizeOf(ZeroColor), 0);
    Result := CreateCursor(Display, Mask, Mask, @ZeroColor, @ZeroColor, 0, 0);
  finally
    FreePixmap(Display, Mask);
  end;
end;

function ReadCursor(var R: TReply; Pixels: Boolean): Boolean;
var
  Req: PByte;
begin
  Result := False;
  if Fixes = 0 then
    Exit;
  Req := GetRequest(Display, Fixes, 4);
  if Req = nil then
    Exit;
  Req[1] := 4; // GetCursorImage
  Result := Reply(Display, R, 0, Ord(not Pixels)) <> 0;
end;

function CursorSerial: Pointer; cdecl;
var
  R: TReply;
begin
  LockWire(Display);
  try
    if ReadCursor(R, False) then
      Result := Pointer(NativeUInt(R.Serial))
    else
      Result := nil;
  finally
    UnlockWire(Display);
  end;
end;

function CursorImage(var HotX, HotY: Integer): Pointer; cdecl;
var
  R: TReply;
  B: PFmuxBitmap;
begin
  Result := nil;
  HotX := 0;
  HotY := 0;
  LockWire(Display);
  try
    if not ReadCursor(R, True) then
      Exit;
    if (R.Words = 0) or (R.Words > 4096 * 4096) or
      (R.Words <> Cardinal(R.Width) * R.Height) then
    begin
      SkipWords(Display, R.Words);
      Exit;
    end;
    try
      B := FmuxBitmapCreate(R.Width, R.Height, nil);
    except
      SkipWords(Display, R.Words);
      raise;
    end;
    ReadData(Display, B.Data, R.Words * 4);
  finally
    UnlockWire(Display);
  end;
  HotX := R.HotX;
  HotY := R.HotY;
  Result := B;
end;

function Fake(Kind, Detail: Byte; X, Y: SmallInt): Boolean;
var
  Req: PInput;
begin
  Result := False;
  if Test = 0 then
    Exit;
  LockWire(Display);
  try
    Req := PInput(GetRequest(Display, Test, SizeOf(TInput)));
    if Req = nil then
      Exit;
    FillChar(Req.Kind, SizeOf(TInput) - 4, 0);
    Req.Minor := 2; // FakeInput
    Req.Kind := Kind;
    Req.Detail := Detail;
    if Kind = 6 then
    begin
      Req.Root := RootWindow;
      Req.X := X;
      Req.Y := Y;
    end;
  finally
    UnlockWire(Display);
  end;
  XFlush(Display);
  Result := True;
end;

function SendMotion(X, Y: Integer): Boolean;
begin
  Result := InRange(X, 0, High(SmallInt)) and InRange(Y, 0, High(SmallInt)) and Fake(6, 0, X, Y);
end;

function SendButton(Button: Integer; Down: Boolean): Boolean;
var
  N: Integer;
begin
  N := MouseButtonNumber(Button);
  Result := (N > 0) and Fake(5 - Ord(Down), N, 0, 0);
  if Result then
    if Down then
      Buttons := Buttons or (1 shl N)
    else
      Buttons := Buttons and not (1 shl N);
end;

function SendWheel(DX, DY: Single): Boolean; cdecl;
var
  V, H, I, Code: Integer;
begin
  H := WheelSteps(DX);
  V := WheelSteps(DY);
  Result := False;
  if ((V = 0) and (H = 0)) or ((DX <> 0) and (H = 0)) or ((DY <> 0) and (V = 0)) then
    Exit;
  for I := 1 to Abs(V) + Abs(H) do
  begin
    if I <= Abs(V) then
      Code := IfThen(V > 0, 4, 5)
    else
      Code := IfThen(H > 0, 7, 6);
    if not Fake(4, Code, 0, 0) or not Fake(5, Code, 0, 0) then
      Exit;
  end;
  Result := True;
end;

function Emit(Code: Cardinal; Down: Boolean): Boolean;
var
  I: Integer;
  Map: array[0..31] of Byte;
begin
  if Code >= ModifierBase then
  begin
    I := Code - ModifierBase;
    Code := Keycode(Display, ModifierSymbols[I]);
    if Code = 0 then
      Exit(False);
    if Down then
      Borrowed[I] := Assigned(QueryKeys) and (QueryKeys(Display, @Map) <> 0) and
        (Map[Code shr 3] and (1 shl (Code and 7)) <> 0);
    if Borrowed[I] then
      Exit(True);
  end;
  Result := Fake(3 - Ord(Down), Code, 0, 0);
end;

function SendKey(Key: Cardinal; Ch: Char; State: Integer; Down: Boolean): Boolean;
var
  Sym, Code, Value: Cardinal;
  Group, Level, I: Integer;
  Xkb: array[0..31] of Byte;
begin
  Result := False;
  if (Test = 0) or not Assigned(Keycode) or (Key > High(Word)) then
    Exit;
  Sym := VirtualKeySym(Key, Ch);
  Code := VirtualKeyEvdev(Key);
  State := State and not ModifierState(Key);
  if (Ch = #0) and (Code <> 0) then
    Inc(Code, 8)
  else if (Ch >= ' ') and Assigned(Lookup) then
  begin
    // Use the active group, without ever rewriting the user's keyboard map.
    Code := 0;
    Group := 0;
    if Assigned(GroupState) and (GroupState(Display, $100, @Xkb) = 0) then
      Group := Xkb[0];
    for Level := 0 to 1 do
    begin
      for I := 8 to 255 do
      begin
        Value := Lookup(Display, I, Group, Level);
        if (Value = 0) or ((Value <> Sym) and (not Assigned(xkb_keysym_to_utf32) or
          (xkb_keysym_to_utf32(Value) <> Ord(Ch)))) then
          Continue;
        Code := I;
        if Level = 1 then
          State := State or FMUX_STATE_SHIFT;
        Break;
      end;
      if Code <> 0 then
        Break;
    end;
  end
  else if Sym <> 0 then
    Code := Keycode(Display, Sym)
  else
    Exit;
  Result := Keys.Send(Code, State, Down, Emit);
end;

procedure CloseDesktop;
var
  I: Integer;
begin
  Keys.ReleaseAll(Emit);
  for I := 1 to 3 do
    if Buttons and (1 shl I) <> 0 then
      SendButton(I, False);
  Display := nil;
  Test := 0;
  Fixes := 0;
end;

end.

