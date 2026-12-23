unit FireLinux.X11.InputMethod;

interface

uses
  System.Types, FMX.Text, FMUX.Api, FireLinux.X11.Xlib, FireLinux.X11.IBus;

type
  TXImeFormatProc = procedure(Data: Pointer; Cursor: Integer; const Attributes: TArray<TMarkedTextAttribute>);

  TXImeForwardKey = procedure(Window, Sym: TXID; Code, State: Cardinal);

  TXInputMethod = class
  private
    FDisplay, FMethod, FContext, FFontSet: Pointer;
    FWindow, FStyle: TXID;
    FData: Pointer;
    FStart, FChange, FCommit: TFmuxImeCommitProc;
    FFormat: TXImeFormatProc;
    FForwardKey: TXImeForwardKey;
    FIBus: TIBusContext;
    FIBusFailed, FPreeditVisible, FIBusPending: Boolean;
    FIBusSpotSent: Boolean;
    FIBusScreenSpot: TPoint;
    FPoint: TPoint;
    FPreedit: string;
    FAttributes: TArray<TMarkedTextAttribute>;
    FCaret: Integer;
    FCaretHidden: Boolean;
    FGeneration: Cardinal;
    FFocused, FDirty, FMarked: Boolean;
    FStartCallback, FDrawCallback, FDoneCallback, FCaretCallback, FDestroyCallback: TXIMCallback;
    procedure Open;
    procedure CreateContext;
    procedure CloseContext;
    procedure DeliverPreedit;
    procedure ClearPreedit;
    procedure ResetPreedit;
    function OpenIBus: Boolean;
    procedure IBusLost(const Error: string);
    procedure UpdateIBusSpot;
    function GetIBusFd: Integer;
  public
    constructor Create(Display: Pointer; ForwardKey: TXImeForwardKey = nil);
    destructor Destroy; override;
    procedure Enter(Window: TXID; StartProc, ChangeProc, CommitProc: TFmuxImeCommitProc; Data: Pointer; const Spot: TPoint; FormatProc: TXImeFormatProc = nil);
    procedure Leave(Window: TXID);
    procedure Focus(Window: TXID);
    procedure SetSpot(const Spot: TPoint);
    function Filter(var Event: TXEvent): Boolean;
    function HandleIBusKey(const Event: TXKeyEvent; Sym: TXID): Boolean;
    function PumpIBus: Boolean;
    function Lookup(var Event: TXEvent; var Sym: TXID; out Value: string; out Commit: Boolean): Boolean;
    procedure CommitText(const Value: string);
    property Window: TXID read FWindow;
    property Active: Boolean read FFocused;
    property IBusFd: Integer read GetIBusFd;
    property IBusPending: Boolean read FIBusPending;
  end;

implementation

uses
  System.Character, System.Math, System.SysUtils, Posix.Base, Posix.Locale,
  FireLinux.Log, FireLinux.DBus;

const
  XIMPreeditCallbacks = $0002;
  XIMPreeditPosition = $0004;
  XIMPreeditNothing = $0008;
  XIMPreeditNone = $0010;
  XIMStatusNothing = $0400;
  XIMStatusNone = $0800;
  XBufferOverflow = -1;
  XLookupNone = 1;
  XLookupChars = 2;
  XLookupBoth = 4;
  XIMReverse = 1;
  XIMUnderline = 2;
  XIMHighlight = 4;
  XIMPrimary = 32;
  XIMSecondary = 64;
  XIMTertiary = 128;
  XIMIsInvisible = 0;
  XIMForwardChar = 0;
  XIMBackwardChar = 1;
  XIMForwardWord = 2;
  XIMBackwardWord = 3;
  XIMLineStart = 8;
  XIMLineEnd = 9;
  XIMAbsolutePosition = 10;
  IBusReleaseMask = Cardinal(1) shl 30;

type
  PXIMStyles = ^TXIMStyles;

  TXIMStyles = record
    Count: Word;
    Styles: PXID;
  end;

  PXIMText = ^TXIMText;

  TXIMText = record
    Length: Word;
    Feedback: PXID;
    WideChar: Integer;
    Chars: Pointer;
  end;

  PXIMPreeditDraw = ^TXIMPreeditDraw;

  TXIMPreeditDraw = record
    Caret, First, Count: Integer;
    Text: PXIMText;
  end;

  PXIMPreeditCaret = ^TXIMPreeditCaret;

  TXIMPreeditCaret = record
    Position, Direction, Style: Integer;
  end;

function mbstowcs(Wide: PCardinal; Text: PAnsiChar; Count: NativeUInt): NativeUInt; cdecl; external libc name 'mbstowcs';

function WideString(Chars: PCardinal; Count: Integer): string;
var
  Value: Cardinal;
  Index, Length: Integer;
begin
  SetLength(Result, Count * 2);
  Length := 0;
  for Index := 0 to Count - 1 do
  begin
    Value := Chars^;
    Inc(Chars);
    if Value <= $FFFF then
    begin
      Inc(Length);
      Result[Length] := Char(Value);
    end
    else if Value <= $10FFFF then
    begin
      Result[Length + 1] := Char($D800 + ((Value - $10000) shr 10));
      Result[Length + 2] := Char($DC00 + ((Value - $10000) and $3FF));
      Inc(Length, 2);
    end;
  end;
  SetLength(Result, Length);
end;

function PreeditText(const Text: TXIMText): string;
var
  Wide: TArray<Cardinal>;
  Count: NativeUInt;
begin
  Result := '';
  if (Text.Length = 0) or (Text.Chars = nil) then
    Exit;
  if Text.WideChar <> 0 then
    Exit(WideString(Text.Chars, Text.Length));
  SetLength(Wide, Text.Length);
  Count := mbstowcs(@Wide[0], Text.Chars, Length(Wide));
  if Count <= NativeUInt(Length(Wide)) then
    Result := WideString(@Wide[0], Count);
end;

function NextUtf16Index(const Value: string; Index: Integer): Integer;
begin
  Result := Index + 1;
  if (Index < Length(Value)) and Value[Index].IsHighSurrogate and Value[Index + 1].IsLowSurrogate then
    Inc(Result);
end;

function Utf16Index(const Value: string; CharIndex: Integer; Start: Integer = 1): Integer;
begin
  Result := Start;
  while (Result <= Length(Value)) and (CharIndex > 0) do
  begin
    Result := NextUtf16Index(Value, Result);
    Dec(CharIndex);
  end;
end;

function FeedbackAttributes(const Value: string; const Text: TXIMText): TArray<TMarkedTextAttribute>;
var
  I, J, First, Last: Integer;
  Flags: TXID;
  Attribute: TMarkedTextAttribute;
begin
  SetLength(Result, Length(Value));
  First := 1;
  I := 0;
  while First <= Length(Value) do
  begin
    Attribute := TMarkedTextAttribute.Converted;
    if (Text.Feedback <> nil) and (I < Text.Length) then
    begin
      Flags := PXID(PByte(Text.Feedback) + I * SizeOf(TXID))^;
      if Flags and (XIMReverse or XIMPrimary) <> 0 then
        Attribute := TMarkedTextAttribute.TargetNotConverted
      else if Flags and (XIMHighlight or XIMSecondary) <> 0 then
        Attribute := TMarkedTextAttribute.TargetConverted
      else if Flags and XIMTertiary <> 0 then
        Attribute := TMarkedTextAttribute.InputError
      else if Flags and XIMUnderline = 0 then
        Attribute := TMarkedTextAttribute.Input;
    end;
    Last := NextUtf16Index(Value, First);
    for J := First - 1 to Last - 2 do
      Result[J] := Attribute;
    First := Last;
    Inc(I);
  end;
end;

function OnPreeditStart(Context, Client, Data: Pointer): Integer; cdecl;
begin
  TXInputMethod(Client).ResetPreedit;
  Result := -1;
end;

procedure OnPreeditDraw(Context, Client, Data: Pointer); cdecl;
var
  IM: TXInputMethod;
  Draw: PXIMPreeditDraw;
  First, Last: Integer;
  Value: string;
  Attributes: TArray<TMarkedTextAttribute>;
begin
  IM := TXInputMethod(Client);
  Draw := Data;
  if Draw = nil then
    Exit;
  try
    First := Utf16Index(IM.FPreedit, Draw.First);
    Last := Utf16Index(IM.FPreedit, Draw.Count, First);
    Value := '';
    if Draw.Text <> nil then
    begin
      if Draw.Text.Chars = nil then
        Value := Copy(IM.FPreedit, First, Last - First)
      else
        Value := PreeditText(Draw.Text^);
      Attributes := FeedbackAttributes(Value, Draw.Text^);
    end;
    IM.FAttributes := Copy(IM.FAttributes, 0, First - 1) + Attributes +
      Copy(IM.FAttributes, Last - 1, MaxInt);
    Delete(IM.FPreedit, First, Last - First);
    Insert(Value, IM.FPreedit, First);
    IM.FCaret := Max(0, Draw.Caret);
    IM.FDirty := True;
  except
    // Never raise through an Xlib callback.
    IM.ResetPreedit;
    IM.FDirty := True;
  end;
end;

procedure OnPreeditCaret(Context, Client, Data: Pointer); cdecl;
var
  IM: TXInputMethod;
  Caret: PXIMPreeditCaret;
  Position, Limit, Index: Integer;
  Offsets: TArray<Integer>;
begin
  Caret := Data;
  if Caret = nil then
    Exit;
  IM := TXInputMethod(Client);
  try
    Limit := 0;
    Index := 1;
    SetLength(Offsets, Length(IM.FPreedit) + 1);
    while Index <= Length(IM.FPreedit) do
    begin
      Offsets[Limit] := Index;
      Index := NextUtf16Index(IM.FPreedit, Index);
      Inc(Limit);
    end;
    Position := EnsureRange(IM.FCaret, 0, Limit);
    case Caret.Direction of
      XIMAbsolutePosition:
        Position := EnsureRange(Caret.Position, 0, Limit);
      XIMForwardChar:
        Position := Min(Position + 1, Limit);
      XIMBackwardChar:
        Position := Max(Position - 1, 0);
      XIMLineStart:
        Position := 0;
      XIMLineEnd:
        Position := Limit;
      XIMForwardWord:
        begin
          while (Position < Limit) and not IM.FPreedit[Offsets[Position]].IsWhiteSpace do
            Inc(Position);
          while (Position < Limit) and IM.FPreedit[Offsets[Position]].IsWhiteSpace do
            Inc(Position);
        end;
      XIMBackwardWord:
        begin
          while (Position > 0) and IM.FPreedit[Offsets[Position - 1]].IsWhiteSpace do
            Dec(Position);
          while (Position > 0) and not IM.FPreedit[Offsets[Position - 1]].IsWhiteSpace do
            Dec(Position);
        end;
    end;
    Caret.Position := Position;
    IM.FCaret := Position;
    IM.FCaretHidden := Caret.Style = XIMIsInvisible;
    IM.FDirty := True;
  except
    // Never raise through an Xlib callback.
    Caret.Position := IM.FCaret;
  end;
end;

procedure OnPreeditDone(Context, Client, Data: Pointer); cdecl;
var
  IM: TXInputMethod;
begin
  IM := TXInputMethod(Client);
  IM.ResetPreedit;
  IM.FDirty := True;
end;

procedure OnMethodDestroyed(Method, Client, Data: Pointer); cdecl;
var
  IM: TXInputMethod;
begin
  IM := TXInputMethod(Client);
  IM.FMethod := nil;
  IM.FContext := nil;
  IM.FFocused := False;
  IM.ResetPreedit;
  IM.FDirty := True;
end;

constructor TXInputMethod.Create(Display: Pointer; ForwardKey: TXImeForwardKey);
begin
  inherited Create;
  FDisplay := Display;
  FForwardKey := ForwardKey;
  FPreeditVisible := True;
  FStartCallback.ClientData := Self;
  FStartCallback.Callback := @OnPreeditStart;
  FDrawCallback.ClientData := Self;
  FDrawCallback.Callback := @OnPreeditDraw;
  FDoneCallback.ClientData := Self;
  FDoneCallback.Callback := @OnPreeditDone;
  FCaretCallback.ClientData := Self;
  FCaretCallback.Callback := @OnPreeditCaret;
  FDestroyCallback.ClientData := Self;
  FDestroyCallback.Callback := @OnMethodDestroyed;
end;

destructor TXInputMethod.Destroy;
begin
  CloseContext;
  if FMethod <> nil then
    XCloseIM(FMethod);
  if FFontSet <> nil then
    XFreeFontSet(FDisplay, FFontSet);
  inherited;
end;

procedure TXInputMethod.Open;
begin
  if FMethod <> nil then
    Exit;
  if (setlocale(LC_CTYPE, '') = nil) or (XSupportsLocale() = 0) then
    Exit;
  if XSetLocaleModifiers('') = nil then
    Exit;
  FMethod := XOpenIM(FDisplay, nil, nil, nil);
  if FMethod <> nil then
    XSetIMValues(FMethod, 'destroyCallback', @FDestroyCallback, nil);
end;

procedure TXInputMethod.CreateContext;
const
  Styles: array[0..6] of TXID = (XIMPreeditCallbacks or XIMStatusNothing,
    XIMPreeditCallbacks or XIMStatusNone, XIMPreeditPosition or XIMStatusNothing,
    XIMPreeditPosition or XIMStatusNone, XIMPreeditNothing or XIMStatusNothing,
    XIMPreeditNothing or XIMStatusNone, XIMPreeditNone or XIMStatusNone);
var
  Supported: PXIMStyles;
  Style: TXID;
  Index, MissingCount: Integer;
  Attributes, Missing, DefaultText: Pointer;
  Mask: NativeInt;
  Spot: TXPoint;
begin
  Open;
  if FMethod = nil then
    Exit;
  Supported := nil;
  if (XGetIMValues(FMethod, 'queryInputStyle', @Supported, nil) <> nil) or (Supported = nil) then
    Exit;
  try
    for Style in Styles do
    begin
      Index := 0;
      while (Index < Supported.Count) and (PXID(PByte(Supported.Styles) + Index * SizeOf(TXID))^ <> Style) do
        Inc(Index);
      if Index = Supported.Count then
        Continue;
      Attributes := nil;
      if Style and XIMPreeditCallbacks <> 0 then
      begin
        Attributes := XVaCreateNestedList(0, 'preeditStartCallback', @FStartCallback,
          'preeditDrawCallback', @FDrawCallback, 'preeditDoneCallback', @FDoneCallback,
          'preeditCaretCallback', @FCaretCallback, nil);
        if Attributes = nil then
          Continue;
      end
      else if Style and XIMPreeditPosition <> 0 then
      begin
        if FFontSet = nil then
        begin
          Missing := nil;
          FFontSet := XCreateFontSet(FDisplay, 'fixed', @Missing, @MissingCount, @DefaultText);
          if Missing <> nil then
            XFreeStringList(Missing);
        end;
        if FFontSet = nil then
          Continue;
        Spot.X := EnsureRange(FPoint.X, Low(SmallInt), High(SmallInt));
        Spot.Y := EnsureRange(FPoint.Y, Low(SmallInt), High(SmallInt));
        Attributes := XVaCreateNestedList(0, 'spotLocation', @Spot, 'fontSet', FFontSet, nil, nil, nil, nil, nil);
        if Attributes = nil then
          Continue;
      end;
      try
        if Attributes <> nil then
          FContext := XCreateIC(FMethod, 'inputStyle', Style, 'clientWindow', FWindow,
            'focusWindow', FWindow, 'preeditAttributes', Attributes, nil)
        else
          FContext := XCreateIC(FMethod, 'inputStyle', Style, 'clientWindow', FWindow,
            'focusWindow', FWindow, nil, nil, nil);
      finally
        if Attributes <> nil then
          XFree(Attributes);
      end;
      if FContext <> nil then
      begin
        FStyle := Style;
        WlLog(TWlLogLevel.Debug, 'X11 XIM: input style $%x', [Style]);
        Mask := 0;
        if XGetICValues(FContext, 'filterEvents', @Mask, nil) = nil then
          AddXEventMask(FDisplay, FWindow, Mask);
        Break;
      end;
    end;
  finally
    XFree(Supported);
  end;
end;

procedure TXInputMethod.CloseContext;
var
  Context: Pointer;
begin
  FreeAndNil(FIBus);
  FIBusPending := False;
  Context := FContext;
  FContext := nil;
  if Context <> nil then
  begin
    if FFocused then
      XUnsetICFocus(Context);
    XDestroyIC(Context);
  end;
  FFocused := False;
  FStyle := 0;
end;

procedure TXInputMethod.Enter(Window: TXID; StartProc, ChangeProc, CommitProc: TFmuxImeCommitProc; Data: Pointer; const Spot: TPoint; FormatProc: TXImeFormatProc);
begin
  Leave(FWindow);
  if (Window = 0) or (Data = nil) then
    Exit;
  FWindow := Window;
  FData := Data;
  FStart := StartProc;
  FChange := ChangeProc;
  FCommit := CommitProc;
  FFormat := FormatProc;
  FPoint := Spot;
end;

procedure TXInputMethod.Leave(Window: TXID);
begin
  if (Window = 0) or (Window <> FWindow) then
    Exit;
  Inc(FGeneration);
  CloseContext;
  FWindow := 0;
  FData := nil;
  FStart := nil;
  FChange := nil;
  FCommit := nil;
  FFormat := nil;
  FIBusFailed := False;
  ResetPreedit;
  FMarked := False;
  FDirty := False;
end;

procedure TXInputMethod.Focus(Window: TXID);
var
  Reset: Pointer;
begin
  if FFocused and (Window <> FWindow) then
  begin
    Inc(FGeneration);
    FFocused := False;
    FreeAndNil(FIBus);
    FIBusPending := False;
    if FContext <> nil then
    begin
      XUnsetICFocus(FContext);
      Reset := Xutf8ResetIC(FContext);
      if Reset <> nil then
        XFree(Reset);
    end;
    ResetPreedit;
    ClearPreedit;
  end;
  if (Window <> 0) and (Window = FWindow) and not FFocused then
  begin
    if OpenIBus then
      Exit;
    if FContext = nil then
      CreateContext;
    if FContext <> nil then
    begin
      FFocused := True;
      XSetICFocus(FContext);
    end;
  end;
end;

procedure TXInputMethod.SetSpot(const Spot: TPoint);
var
  NativeSpot: TXPoint;
  Attributes: Pointer;
begin
  if FIBus <> nil then
  begin
    FPoint := Spot;
    try
      UpdateIBusSpot;
    except
      on E: EDBusError do
        IBusLost(E.Message);
    end;
    Exit;
  end;
  if Spot = FPoint then
    Exit;
  FPoint := Spot;
  if (FContext = nil) or (FStyle and XIMPreeditPosition = 0) then
    Exit;
  NativeSpot.X := EnsureRange(Spot.X, Low(SmallInt), High(SmallInt));
  NativeSpot.Y := EnsureRange(Spot.Y, Low(SmallInt), High(SmallInt));
  Attributes := XVaCreateNestedList(0, 'spotLocation', @NativeSpot, nil, nil, nil, nil, nil, nil, nil);
  if Attributes <> nil then
  try
    XSetICValues(FContext, 'preeditAttributes', Attributes, nil);
  finally
    XFree(Attributes);
  end;
end;

procedure TXInputMethod.ResetPreedit;
begin
  FPreedit := '';
  FAttributes := nil;
  FCaret := 0;
  FCaretHidden := False;
  FPreeditVisible := True;
end;

procedure TXInputMethod.ClearPreedit;
var
  Generation: Cardinal;
  Empty: Char;
begin
  FDirty := False;
  if not FMarked then
    Exit;
  FMarked := False;
  Generation := FGeneration;
  Empty := #0;
  if Assigned(FChange) then
  begin
    FChange(FData, @Empty);
    if Generation = FGeneration then
      FChange(FData, nil);
  end;
end;

procedure TXInputMethod.DeliverPreedit;
var
  Generation: Cardinal;
  Value: string;
  Cursor: Integer;
begin
  if not FDirty then
    Exit;
  if (FPreedit = '') or not FFocused or not FPreeditVisible then
  begin
    ClearPreedit;
    Exit;
  end;
  FDirty := False;
  Generation := FGeneration;
  Value := FPreedit;
  if not FMarked then
  begin
    FMarked := True;
    if Assigned(FStart) then
      FStart(FData, PChar(Value));
  end;
  if (Generation = FGeneration) and Assigned(FChange) then
  begin
    if Assigned(FFormat) then
    begin
      Cursor := -1;
      if not FCaretHidden then
        Cursor := Utf16Index(Value, FCaret) - 1;
      FFormat(FData, Cursor, FAttributes);
    end;
    FChange(FData, PChar(Value));
  end;
end;

function TXInputMethod.Filter(var Event: TXEvent): Boolean;
begin
  Result := (FIBus = nil) and (FMethod <> nil) and (XFilterEvent(@Event, 0) <> 0);
  DeliverPreedit;
end;

function TXInputMethod.GetIBusFd: Integer;
begin
  Result := -1;
  if FIBus <> nil then
    Result := FIBus.Fd;
end;

function TXInputMethod.OpenIBus: Boolean;
var
  Modifier, Address: string;
begin
  Result := False;
  if FIBusFailed then
    Exit;
  Modifier := GetEnvironmentVariable('XMODIFIERS');
  if Modifier <> '' then
  begin
    if not Modifier.StartsWith('@im=ibus') or
      ((Length(Modifier) > 8) and (Modifier[9] <> '@')) then
      Exit;
  end
  else if (GetEnvironmentVariable('IBUS_ADDRESS') = '') and
    (GetEnvironmentVariable('IBUS_ADDRESS_FILE') = '') and
    (GetEnvironmentVariable('GTK_IM_MODULE') <> 'ibus') and
    (GetEnvironmentVariable('QT_IM_MODULE') <> 'ibus') then
  begin
    var Selection := XInternAtom(FDisplay, '@server=ibus', 1);
    if (Selection = 0) or (XGetSelectionOwner(FDisplay, Selection) = 0) then
      Exit;
  end;
  try
    Address := FindIBusAddress;
    if Address = '' then
      Exit;
    FIBus := TIBusContext.Create(Address);
    FFocused := True;
    FIBusPending := True;
    FIBusSpotSent := False;
    UpdateIBusSpot;
    Result := True;
    WlLog(TWlLogLevel.Debug, 'X11 IME: native IBus input context');
  except
    on E: Exception do
    begin
      FIBusFailed := True;
      FreeAndNil(FIBus);
      FIBusPending := False;
      FFocused := False;
      WlLog(TWlLogLevel.Debug, 'X11 IBus unavailable: ' + E.Message);
    end;
  end;
end;

procedure TXInputMethod.IBusLost(const Error: string);
var
  Generation: Cardinal;
begin
  Generation := FGeneration;
  WlLog(TWlLogLevel.Debug, 'X11 IBus disconnected: ' + Error);
  FIBusFailed := True;
  FreeAndNil(FIBus);
  FIBusPending := False;
  FFocused := False;
  ResetPreedit;
  ClearPreedit;
  if Generation = FGeneration then
    Focus(FWindow);
end;

procedure TXInputMethod.UpdateIBusSpot;
var
  ScreenSpot: TPoint;
  Child: TXID;
begin
  ScreenSpot := FPoint;
  XTranslateCoordinates(FDisplay, FWindow, XRootWindow(FDisplay, XDefaultScreen(FDisplay)), FPoint.X, FPoint.Y,
    @ScreenSpot.X, @ScreenSpot.Y, @Child);
  if FIBusSpotSent and (FIBusScreenSpot = ScreenSpot) then
    Exit;
  FIBus.SetSpot(ScreenSpot);
  FIBusSpotSent := True;
  FIBusScreenSpot := ScreenSpot;
  FIBusPending := True;
end;

function TXInputMethod.HandleIBusKey(const Event: TXKeyEvent; Sym: TXID): Boolean;
var
  State: Cardinal;
begin
  Result := False;
  if (FIBus = nil) or (Event.Header.Window <> FWindow) or (Event.KeyCode < 8) or (Sym = 0) then
    Exit;
  State := Event.State and $FF;
  if Event.Header.Kind = 3 then
    State := State or IBusReleaseMask;
  try
    Result := FIBus.ProcessKey(Sym, Event.KeyCode - 8, State);
    PumpIBus;
  except
    on E: EDBusError do
    begin
      // The daemon may have processed this event before losing the connection.
      IBusLost(E.Message);
      Result := True;
    end;
  end;
end;

function IBusAttributes(Text: TDBusValue; const Value: string): TArray<TMarkedTextAttribute>;
var
  List, Entry, Attr: TDBusValue;
  I, First, Last: Integer;
  Style: TMarkedTextAttribute;
begin
  SetLength(Result, Length(Value));
  for I := 0 to High(Result) do
    Result[I] := TMarkedTextAttribute.Converted;
  List := IBusUnwrap(Text.Children[3]);
  if (List = nil) or (List.Signature <> '(sa{sv}av)') or (List.Children[0].Text <> 'IBusAttrList') then
    Exit;
  for Entry in List.Children[2].Children do
  begin
    Attr := IBusUnwrap(Entry);
    if (Attr = nil) or (Attr.Signature <> '(sa{sv}uuuu)') or (Attr.Children[0].Text <> 'IBusAttribute') then
      Continue;
    case Attr.Children[2].Number of
      1:
        case Attr.Children[3].Number of
          0:
            Style := TMarkedTextAttribute.Input;
          2, 3:
            Style := TMarkedTextAttribute.TargetConverted;
          4:
            Style := TMarkedTextAttribute.InputError;
        else
          Continue;
        end;
      3:
        Style := TMarkedTextAttribute.TargetNotConverted;
    else
      Continue;
    end;
    First := Utf16Index(Value, Min(Attr.Children[4].Number, UInt64(Length(Value)))) - 1;
    Last := Utf16Index(Value, Min(Attr.Children[5].Number, UInt64(Length(Value)))) - 1;
    for I := First to Last - 1 do
      Result[I] := Style;
  end;
end;

function TXInputMethod.PumpIBus: Boolean;
var
  Msg: TDBusMessage;
  Text: TDBusValue;
  Generation: Cardinal;
  Budget: Integer;
begin
  Result := False;
  FIBusPending := False;
  Generation := FGeneration;
  for Budget := 1 to 256 do
  begin
    if (FIBus = nil) or (Generation <> FGeneration) then
      Exit;
    try
      Msg := FIBus.NextSignal;
    except
      on E: EDBusError do
      begin
        IBusLost(E.Message);
        Exit;
      end;
    end;
    if Msg = nil then
      Exit;
    Result := True;
    try
      if (Msg.Member = 'ShowPreeditText') or (Msg.Member = 'HidePreeditText') then
      begin
        FPreeditVisible := Msg.Member = 'ShowPreeditText';
        FDirty := True;
      end
      else if ((Msg.Member = 'UpdatePreeditText') and (Msg.Signature = 'vub')) or
        ((Msg.Member = 'UpdatePreeditTextWithMode') and (Msg.Signature = 'vubu')) then
      begin
        Text := IBusText(Msg.Body[0]);
        if Text <> nil then
        begin
          FPreedit := Text.Children[2].Text;
          FCaret := Min(Msg.Body[1].Number, UInt64(Length(FPreedit)));
          FPreeditVisible := Msg.Body[2].Number <> 0;
          FAttributes := IBusAttributes(Text, FPreedit);
          FDirty := True;
        end;
      end
      else if (Msg.Member = 'CommitText') and (Msg.Signature = 'v') then
      begin
        Text := IBusText(Msg.Body[0]);
        if (Text <> nil) and (Text.Children[2].Text <> '') then
          CommitText(Text.Children[2].Text);
      end
      else if (Msg.Member = 'ForwardKeyEvent') and (Msg.Signature = 'uuu') and Assigned(FForwardKey) then
        FForwardKey(FWindow, Msg.Body[0].Number, Msg.Body[1].Number, Msg.Body[2].Number);
      if Generation = FGeneration then
        DeliverPreedit;
    finally
      Msg.Free;
    end;
  end;
  FIBusPending := FIBus <> nil;
end;

function TXInputMethod.Lookup(var Event: TXEvent; var Sym: TXID; out Value: string; out Commit: Boolean): Boolean;
var
  Buffer: array[0..127] of AnsiChar;
  Bytes: UTF8String;
  Count, Status: Integer;
begin
  Value := '';
  Commit := False;
  Result := FFocused and (FContext <> nil);
  if not Result then
    Exit;
  Count := Xutf8LookupString(FContext, @Event.Key, @Buffer[0], Length(Buffer), @Sym, @Status);
  if (Status = XBufferOverflow) and (Count > 0) and (Count <= 1024 * 1024) and (FContext <> nil) then
  begin
    SetLength(Bytes, Count);
    Count := Xutf8LookupString(FContext, @Event.Key, PAnsiChar(Bytes), Length(Bytes), @Sym, @Status);
    if (Count >= 0) and (Count <= Length(Bytes)) then
      SetLength(Bytes, Count)
    else
      Bytes := '';
  end
  else if (Count > 0) and (Count <= Length(Buffer)) then
    SetString(Bytes, PAnsiChar(@Buffer[0]), Count);
  if (Status = XLookupNone) or (Status = XBufferOverflow) then
    Sym := 0;
  if Status in [XLookupChars, XLookupBoth] then
    Value := string(Bytes);
  Commit := (Value <> '') and ((Status = XLookupChars) or FMarked or (Event.Key.KeyCode = 0));
  if not Commit then
    DeliverPreedit;
end;

procedure TXInputMethod.CommitText(const Value: string);
var
  Generation: Cardinal;
begin
  Generation := FGeneration;
  ResetPreedit;
  FDirty := False;
  if not FMarked and Assigned(FStart) then
    FStart(FData, nil);
  if Generation = FGeneration then
  begin
    FMarked := False;
    if Assigned(FCommit) then
      FCommit(FData, PChar(Value));
  end;
end;

end.

