{ Shared FMUX input state. All callbacks and timers run on the UI thread. }
unit FireLinux.Input;

interface

uses
  System.Types, FMUX.Api, FireLinux.RasterFrame;

type
  // UI thread. Linux evdev codes, independent of layout and IME. Code 0 resets all keys.
  TPhysicalKeyHandler = procedure(Code: Word; Pressed: Boolean) of object;

  IFireLinuxPhysicalKeyboard = interface
    ['{ADC6279D-049F-4790-B6BA-E8189F3C0BA2}']
    procedure Subscribe(Handler: TPhysicalKeyHandler);
    procedure Unsubscribe(Handler: TPhysicalKeyHandler);
  end;

  IWindowInput = interface
    procedure Detach;
    procedure SetRecognizer(Index: Integer; Enabled: Boolean);
    procedure Contact(Kind: TFmuxTouchKind; Seq: NativeInt; const Client: TPointF; UseLast: Boolean = False);
    procedure Cancel;
    procedure LongPress;
    procedure Hover(const Client: TPointF);
    procedure Leave;
    procedure SetHint(const Text: string);
    procedure ShowHint;
    procedure DrawHint(Frame: PRasterFrame);
  end;

function AttachInput(Wnd: Pointer; const Info: TFmuxCreateStruct): IWindowInput;

procedure AssignInputApi;

procedure PhysicalKey(Code: Word; Pressed: Boolean);

implementation

uses
  System.SysUtils, System.Math, System.UITypes, System.Generics.Collections,
  FMX.Types, FMX.Forms, FMX.Platform, FireLinux.Menus, FireLinux.Posix,
  FireLinux.CairoApi, FireLinux.Log;

const
  Slop = 8;
  HoldMs = 500;
  TapMs = 300;

type
  TPhysicalKeyboard = class(TInterfacedObject, IFireLinuxPhysicalKeyboard)
    Handlers: TList<TPhysicalKeyHandler>;
    constructor Create;
    destructor Destroy; override;
    procedure Subscribe(Handler: TPhysicalKeyHandler);
    procedure Unsubscribe(Handler: TPhysicalKeyHandler);
  end;

  TContact = record
    Seq: NativeInt;
    Origin, Position: TPointF;
    Down: Int64;
  end;

  TWindowInput = class(TInterfacedObject, IWindowInput)
  private
    FWnd: Pointer;
    FInfo: TFmuxCreateStruct;
    FPoints: TArray<TContact>;
    FEnabled: set of TFmuxGestureKind;
    FActive: Boolean;
    FKind: TFmuxGestureKind;
    FHoldTimer, FHintTimer: NativeInt;
    FDistance, FAngle, FPreviousAngle: Single;
    FMoved, FMulti, FTapPending, FCancelling: Boolean;
    FLastTap: Int64;
    FTapPos: TPointF;
    FHint: string;
    FHovering, FShown: Boolean;
    FPointer: TPointF;
    procedure Gesture(Kind: TFmuxGestureKind; State: TFmuxGestureState);
    procedure FinishGesture;
    procedure Move;
    procedure Tap;
    procedure DeliverTap(Kind: TFmuxGestureKind);
    procedure HideHint;
    procedure ArmHint;
  public
    constructor Create(Wnd: Pointer; const Info: TFmuxCreateStruct);
    procedure Detach;
    procedure SetRecognizer(Index: Integer; Enabled: Boolean);
    procedure Contact(Kind: TFmuxTouchKind; Seq: NativeInt; const Client: TPointF; UseLast: Boolean = False);
    procedure Cancel;
    procedure LongPress;
    procedure Hover(const Client: TPointF);
    procedure Leave;
    procedure SetHint(const Text: string);
    procedure ShowHint;
    procedure DrawHint(Frame: PRasterFrame);
  end;

var
  Windows: TDictionary<Pointer, IWindowInput>;
  Keyboard: TPhysicalKeyboard;

constructor TPhysicalKeyboard.Create;
begin
  inherited;
  Handlers := TList<TPhysicalKeyHandler>.Create;
end;

destructor TPhysicalKeyboard.Destroy;
begin
  Keyboard := nil;
  Handlers.Free;
  inherited;
end;

procedure TPhysicalKeyboard.Subscribe(Handler: TPhysicalKeyHandler);
begin
  if Assigned(Handler) and not Handlers.Contains(Handler) then
    Handlers.Add(Handler);
end;

procedure TPhysicalKeyboard.Unsubscribe(Handler: TPhysicalKeyHandler);
begin
  Handlers.Remove(Handler);
end;

procedure PhysicalKey(Code: Word; Pressed: Boolean);
begin
  if Keyboard <> nil then
    for var Handler in Keyboard.Handlers do
      Handler(Code, Pressed);
end;

function AttachInput(Wnd: Pointer; const Info: TFmuxCreateStruct): IWindowInput;
begin
  Result := TWindowInput.Create(Wnd, Info);
  Windows.Add(Wnd, Result);
end;

procedure AddTooltip(Wnd: Pointer; Text: PChar); cdecl;
var
  Input: IWindowInput;
begin
  if Windows.TryGetValue(Wnd, Input) then
    Input.SetHint(string(Text));
end;

procedure RemoveTooltip(Wnd: Pointer); cdecl;
begin
  AddTooltip(Wnd, nil);
end;

procedure AddGestureRecognizer(Wnd: Pointer; ARec: Integer); cdecl;
var
  Input: IWindowInput;
begin
  if Windows.TryGetValue(Wnd, Input) then
    Input.SetRecognizer(ARec, True);
end;

procedure RemoveGestureRecognizer(Wnd: Pointer; ARec: Integer); cdecl;
var
  Input: IWindowInput;
begin
  if Windows.TryGetValue(Wnd, Input) then
    Input.SetRecognizer(ARec, False);
end;

procedure AssignInputApi;
begin
  if not TPlatformServices.Current.SupportsPlatformService(IFireLinuxPhysicalKeyboard) then
  begin
    Keyboard := TPhysicalKeyboard.Create;
    TPlatformServices.Current.AddPlatformService(IFireLinuxPhysicalKeyboard, Keyboard);
  end;
  FMUX.Api.FmuxAddTooltip := AddTooltip;
  FMUX.Api.FmuxRemoveTooltip := RemoveTooltip;
  FMUX.Api.FmuxAddGestureRecognizer := AddGestureRecognizer;
  FMUX.Api.FmuxRemoveGestureRecognizer := RemoveGestureRecognizer;
end;

procedure StopTimer(var Timer: NativeInt);
begin
  if Timer <> 0 then
    FmuxDestroyTimer(Timer);
  Timer := 0;
end;

procedure HoldTimer(Data, Code: Pointer); cdecl;
var
  Input: IWindowInput;
begin
  if Windows.TryGetValue(Data, Input) then
    Input.LongPress;
end;

procedure HintTimer(Data, Code: Pointer); cdecl;
var
  Input: IWindowInput;
begin
  if Windows.TryGetValue(Data, Input) then
    Input.ShowHint;
end;

constructor TWindowInput.Create(Wnd: Pointer; const Info: TFmuxCreateStruct);
begin
  inherited Create;
  FWnd := Wnd;
  FInfo := Info;
  FInfo.Title := nil;
end;

procedure TWindowInput.Detach;
begin
  // The form may already be tearing down. Do not call back into it.
  StopTimer(FHoldTimer);
  StopTimer(FHintTimer);
  Windows.Remove(FWnd);
  FWnd := nil;
  FInfo := Default(TFmuxCreateStruct);
end;

procedure TWindowInput.SetRecognizer(Index: Integer; Enabled: Boolean);
var
  Kind: TFmuxGestureKind;
begin
  if not InRange(Index, 0, Ord(High(TFmuxGestureKind))) then
    Exit;
  Kind := TFmuxGestureKind(Index);
  if Enabled then
    Include(FEnabled, Kind)
  else
  begin
    Exclude(FEnabled, Kind);
    if Kind = TFmuxGestureKind.LongTap then
      StopTimer(FHoldTimer);
    if FActive and (FKind = Kind) then
      FinishGesture;
  end;
end;

function Angle(const A, B: TPointF): Single;
begin
  Result := ArcTan2(B.Y - A.Y, B.X - A.X);
end;

function DeltaAngle(A, B: Single): Single;
begin
  Result := ArcTan2(Sin(A - B), Cos(A - B));
end;

procedure TWindowInput.Gesture(Kind: TFmuxGestureKind; State: TFmuxGestureState);
var
  Value: TFmuxGestureData;
  A: Single;
begin
  if (FWnd = nil) or not Assigned(FInfo.Gesture) then
    Exit;
  FKind := Kind;
  FActive := State <> TFmuxGestureState.Finish;
  Value := Default(TFmuxGestureData);
  if Length(FPoints) = 2 then
  begin
    A := Angle(FPoints[0].Position, FPoints[1].Position);
    Value.Angle := DeltaAngle(A, FAngle);
    Value.AngleDelta := DeltaAngle(A, FPreviousAngle);
    FPreviousAngle := A;
    Value.Offset := FPoints[0].Position.Distance(FPoints[1].Position) - FDistance;
  end;
  FInfo.Gesture(FInfo.Data, Kind, State, Value);
end;

procedure TWindowInput.FinishGesture;
begin
  if FActive then
    Gesture(FKind, TFmuxGestureState.Finish);
end;

procedure TWindowInput.LongPress;
begin
  StopTimer(FHoldTimer);
  if (Length(FPoints) = 1) and not FMoved and not FMulti and
    (TFmuxGestureKind.LongTap in FEnabled) then
  begin
    FTapPending := False;
    Gesture(TFmuxGestureKind.LongTap, TFmuxGestureState.Start);
  end;
end;

procedure TWindowInput.Move;
var
  A, B: TPointF;
  Zoom, Turn: Single;
begin
  if FActive then
  begin
    Gesture(FKind, TFmuxGestureState.Inertia);
    Exit;
  end;
  if not FMoved then
    Exit;
  // FMXLinux has one gesture target. Lock on the dominant movement until release.
  if (Length(FPoints) = 1) and not FMulti and (TFmuxGestureKind.Pan in FEnabled) then
    Gesture(TFmuxGestureKind.Pan, TFmuxGestureState.Start)
  else if Length(FPoints) = 2 then
  begin
    A := FPoints[0].Position;
    B := FPoints[1].Position;
    Zoom := Abs(A.Distance(B) - FDistance);
    Turn := Abs(DeltaAngle(Angle(A, B), FAngle)) * FDistance;
    if not (TFmuxGestureKind.Zoom in FEnabled) then
      Zoom := 0;
    if not (TFmuxGestureKind.Rotate in FEnabled) then
      Turn := 0;
    if (Turn > Zoom) and (Turn >= Slop) then
      Gesture(TFmuxGestureKind.Rotate, TFmuxGestureState.Start)
    else if Zoom >= Slop then
      Gesture(TFmuxGestureKind.Zoom, TFmuxGestureState.Start)
    else if (TFmuxGestureKind.Pan in FEnabled) and
      ((A + B).Distance(FPoints[0].Origin + FPoints[1].Origin) >= 2 * Slop) then
      Gesture(TFmuxGestureKind.Pan, TFmuxGestureState.Start);
  end;
end;

// FMXLinux 1.82's TLinuxWindowHandle.Gesture forwards pan, rotate, zoom
// and long tap only. Route discrete taps to the enabled control on this form.
procedure TWindowInput.DeliverTap(Kind: TFmuxGestureKind);
var
  I: Integer;
  Form: TCommonCustomForm;
  Hit, Target: IGestureControl;
  Info: TGestureEventInfo;
begin
  if (FWnd = nil) or (FInfo.Data = nil) or (Screen = nil) or (Length(FPoints) = 0) then
    Exit;
  for I := 0 to Screen.FormCount - 1 do
  begin
    Form := Screen.Forms[I];
    if Pointer(Form) <> FInfo.Data then
      Continue;
    Info := Default(TGestureEventInfo);
    Info.Location := FPoints[0].Position;
    Info.TapLocation := FPoints[High(FPoints)].Position;
    Info.GestureID := igiZoom + Ord(Kind);
    Info.Flags := [TInteractiveGestureFlag.gfBegin, TInteractiveGestureFlag.gfEnd];
    if Supports(Form.ObjectAtPoint(Form.ClientToScreen(Info.Location)), IGestureControl, Hit) and
      Supports(Hit.GetFirstControlWithGesture(TInteractiveGesture(Ord(Kind))), IGestureControl, Target) then
      Target.CMGesture(Info);
    Exit;
  end;
end;

procedure TWindowInput.Tap;
var
  Kind: TFmuxGestureKind;
  Now: Int64;
begin
  if FMoved or not FTapPending or FActive then
    Exit;
  FTapPending := False;
  Now := MonotonicMs;
  if Length(FPoints) = 2 then
  begin
    if Now - FPoints[1].Down > TapMs then
      Exit;
    if FPoints[1].Down - FPoints[0].Down >= TapMs then
      Kind := TFmuxGestureKind.PressAndTap
    else
      Kind := TFmuxGestureKind.TwoFingerTap;
  end
  else
  begin
    if FMulti or (Now - FPoints[0].Down > TapMs) then
      Exit;
    if (FLastTap = 0) or (Now - FLastTap > TapMs) or
      (FTapPos.Distance(FPoints[0].Position) > 2 * Slop) then
    begin
      FLastTap := Now;
      FTapPos := FPoints[0].Position;
      Exit;
    end;
    FLastTap := 0;
    Kind := TFmuxGestureKind.DoubleTap;
  end;
  if Kind in FEnabled then
  begin
    Gesture(Kind, TFmuxGestureState.Start);
    FinishGesture;
    try
      DeliverTap(Kind);
    except
      Application.HandleException(nil);
    end;
  end;
end;

// FMX expects screen coordinates and queries its touch table during Gesture.
// Begin/update the touch first and finish gestures before removing the contact.
procedure TWindowInput.Contact(Kind: TFmuxTouchKind; Seq: NativeInt; const Client: TPointF; UseLast: Boolean);
var
  I: Integer;
  P: TPointF;
  Click: Boolean;
  KeepAlive: IWindowInput;
begin
  if (FWnd = nil) or FCancelling then
    Exit;
  KeepAlive := Self;
  I := 0;
  while (I < Length(FPoints)) and (FPoints[I].Seq <> Seq) do
    Inc(I);
  if Kind = TFmuxTouchKind.TouchBegin then
  begin
    if I <> Length(FPoints) then
      Exit;
    Leave;
    if I = 0 then
    begin
      FMoved := False;
      FMulti := False;
      FTapPending := True;
      if TFmuxGestureKind.LongTap in FEnabled then
        FHoldTimer := FmuxCreateTimer(HoldMs, HoldTimer, FWnd, nil);
    end
    else
    begin
      StopTimer(FHoldTimer);
      if FActive and (FKind = TFmuxGestureKind.LongTap) then
        FTapPending := True;
      FinishGesture;
      if (FWnd = nil) or (I <> Length(FPoints)) then
        Exit;
      FMulti := True;
      FLastTap := 0;
      if I > 1 then
        FTapPending := False;
      FDistance := FPoints[0].Position.Distance(Client);
      FAngle := Angle(FPoints[0].Position, Client);
      FPreviousAngle := FAngle;
    end;
    SetLength(FPoints, I + 1);
    FPoints[I].Down := MonotonicMs;
    FPoints[I].Seq := Seq;
    FPoints[I].Origin := Client;
  end
  else if I = Length(FPoints) then
    Exit;
  if not UseLast then
    FPoints[I].Position := Client;
  if FPoints[I].Position.Distance(FPoints[I].Origin) >= Slop then
  begin
    FMoved := True;
    FLastTap := 0;
    StopTimer(FHoldTimer);
  end;
  P := FmuxClientToScreen(FWnd, FPoints[I].Position);
  Click := False;
  if Kind = TFmuxTouchKind.TouchEnd then
  begin
    StopTimer(FHoldTimer);
    Click := not FMulti and not FMoved and not FActive and FTapPending;
    Tap;
    FinishGesture;
    if (FWnd = nil) or (Length(FPoints) <= I) or (FPoints[I].Seq <> Seq) then
      Exit;
    Delete(FPoints, I, 1);
  end;
  if Assigned(FInfo.Touch) then
    FInfo.Touch(FInfo.Data, Kind, P.X, P.Y, Seq);
  if (FWnd = nil) or FCancelling then
    Exit;
  if (Kind = TFmuxTouchKind.TouchUpdate) and (I < Length(FPoints)) and (FPoints[I].Seq = Seq) then
    Move
  else if Click and Assigned(FInfo.Motion) then
  begin
    // Commit a tap only after it can no longer become a drag, hold or multi-touch gesture.
    if FInfo.Popup and HandlePopupMenuPress(P) then
      Exit;
    FInfo.Motion(FInfo.Data, TFmuxMotionKind.Down, P.X, P.Y, FMUX_STATE_LEFT);
    if Assigned(FInfo.Motion) then
      FInfo.Motion(FInfo.Data, TFmuxMotionKind.Up, P.X, P.Y, FMUX_STATE_LEFT);
  end;
end;

procedure TWindowInput.Cancel;
var
  C: TContact;
  P: TPointF;
  KeepAlive: IWindowInput;
begin
  if FCancelling or (FWnd = nil) then
    Exit;
  KeepAlive := Self;
  FCancelling := True;
  try
    Leave;
    StopTimer(FHoldTimer);
    FLastTap := 0;
    FinishGesture;
    // FMUX has no cancel phase. Balance every begin without synthesizing clicks.
    while (Length(FPoints) > 0) and (FWnd <> nil) do
    begin
      C := FPoints[High(FPoints)];
      SetLength(FPoints, Length(FPoints) - 1);
      P := FmuxClientToScreen(FWnd, C.Position);
      if Assigned(FInfo.Touch) then
        FInfo.Touch(FInfo.Data, TFmuxTouchKind.TouchEnd, P.X, P.Y, C.Seq);
    end;
  finally
    FCancelling := False;
  end;
end;

procedure TWindowInput.HideHint;
begin
  StopTimer(FHintTimer);
  if FShown then
  begin
    FShown := False;
    FmuxInvalidateRect(FWnd, RectF(0, 0, MaxInt, MaxInt));
  end;
end;

procedure TWindowInput.ArmHint;
begin
  if FHovering and (FHint <> '') and (FHintTimer = 0) and not FShown and
    (Length(FPoints) = 0) then
    FHintTimer := FmuxCreateTimer(500, HintTimer, FWnd, nil);
end;

procedure TWindowInput.SetHint(const Text: string);
begin
  if Text <> FHint then
  begin
    HideHint;
    FHint := Text;
  end;
  ArmHint;
end;

procedure TWindowInput.Hover(const Client: TPointF);
begin
  if not FHovering or (FPointer.Distance(Client) > 3) then
  begin
    HideHint;
    FPointer := Client;
  end;
  FHovering := True;
  ArmHint;
end;

procedure TWindowInput.Leave;
begin
  FHovering := False;
  HideHint;
end;

procedure TWindowInput.ShowHint;
begin
  StopTimer(FHintTimer);
  if FHovering and (FHint <> '') then
  begin
    FShown := True;
    FmuxInvalidateRect(FWnd, RectF(0, 0, MaxInt, MaxInt));
  end;
end;

procedure TWindowInput.DrawHint(Frame: PRasterFrame);
var
  Surface, Cr, Layout, Font: Pointer;
  Text: UTF8String;
  Bounds: TPangoRectangle;
  W, H, X, Y, MaxW, MaxH: Integer;
begin
  if not FShown or not Frame.Drawn or (Frame.Bits = nil) or (Frame.Scale <= 0) then
    Exit;
  MaxW := Floor(Frame.Width / Frame.Scale);
  MaxH := Floor(Frame.Height / Frame.Scale);
  if (MaxW < 28) or (MaxH < 24) then
    Exit;
  try
    LoadGraphicsLibraries;
    Surface := cairo_image_surface_create_for_data(Frame.Bits, CAIRO_FORMAT_ARGB32,
      Frame.Width, Frame.Height, Frame.Stride);
    try
      Cr := cairo_create(Surface);
      try
        cairo_scale(Cr, Frame.Scale, Frame.Scale);
        Layout := pango_cairo_create_layout(Cr);
        try
          Font := pango_font_description_new();
          try
            pango_font_description_set_family(Font, 'Sans');
            pango_font_description_set_absolute_size(Font, 13 * PANGO_SCALE);
            pango_layout_set_font_description(Layout, Font);
          finally
            pango_font_description_free(Font);
          end;
          Text := UTF8String(FHint);
          pango_layout_set_text(Layout, PAnsiChar(Text), Length(Text));
          pango_layout_set_width(Layout, Min(360, MaxW - 16) * PANGO_SCALE);
          pango_layout_set_height(Layout, (MaxH - 10) * PANGO_SCALE);
          pango_layout_set_wrap(Layout, PANGO_WRAP_WORD_CHAR);
          pango_layout_set_ellipsize(Layout, PANGO_ELLIPSIZE_END);
          pango_layout_get_extents(Layout, nil, @Bounds);
          W := Min(MaxW, Ceil(Bounds.Width / PANGO_SCALE) + 16);
          H := Min(MaxH, Ceil(Bounds.Height / PANGO_SCALE) + 10);
          X := EnsureRange(Round(FPointer.X) + 10, 0, MaxW - W);
          Y := Round(FPointer.Y) + 20;
          if Y + H > MaxH then
            Y := EnsureRange(Round(FPointer.Y) - H - 6, 0, MaxH - H);
          // Opaque overlay on the outgoing frame only, never on the retained Cairo canvas.
          cairo_set_source_rgba(Cr, 0.13, 0.14, 0.17, 1);
          cairo_rectangle(Cr, X, Y, W, H);
          cairo_fill(Cr);
          cairo_set_source_rgba(Cr, 1, 1, 1, 1);
          cairo_move_to(Cr, X + 8 - Bounds.X / PANGO_SCALE, Y + 5 - Bounds.Y / PANGO_SCALE);
          pango_cairo_show_layout(Cr, Layout);
        finally
          g_object_unref(Layout);
        end;
      finally
        cairo_destroy(Cr);
      end;
      cairo_surface_flush(Surface);
    finally
      cairo_surface_destroy(Surface);
    end;
  except
    on E: Exception do
      WlLogOnce('tooltip', E.Message);
  end;
end;

initialization
  Windows := TDictionary<Pointer, IWindowInput>.Create;

finalization
  Windows.Free;

end.

