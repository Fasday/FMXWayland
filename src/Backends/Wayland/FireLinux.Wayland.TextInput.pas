unit FireLinux.Wayland.TextInput;

interface

uses
  System.Classes, System.SysUtils, System.Types,
  FireLinux.Wayland.Protocol.Wayland,
  FireLinux.Wayland.Protocol.TextInputUnstableV3,
  FireLinux.Wayland.Protocol.TextInputUnstableV1;

type
  TWaylandTextState = record
    Enabled, HasSurrounding: Boolean;
    Text: UTF8String;
    Cursor, Anchor: Integer; // UTF-8 bytes, never UTF-16 indices.
    CursorRect: TRect; // Logical surface coordinates, not buffer pixels.
    Hint, Purpose: Cardinal;
  end;

  TWaylandPreeditSpan = record
    Offset, Length, Style: Cardinal; // UTF-8 byte range from text-input-v1.
  end;

  TWaylandTextBatch = record
    Preedit, Commit: string;
    CursorBegin, CursorEnd: Integer;
    PreeditSpans: TArray<TWaylandPreeditSpan>;
    BeforeLength, AfterLength: Cardinal;
    HasCommitSelection: Boolean;
    CommitCursor, CommitAnchor: Integer; // v1 offsets into the committed document.
    DeleteOffset, DeleteCount: Integer; // v1, UTF-16 units relative to the caret.
  end;

  TWaylandTextInput = class
  private
    FProxy: Pzwp_text_input_v3;
    FV1: Pzwp_text_input_v1;
    FSeat: Pwl_seat;
    FKeyboardFocus: Pwl_surface;
    FSendKey: TProc<Cardinal, Boolean, TShiftState>;
    FV1Modifiers: array[0..31] of TShiftState;
    FV1HasSelection: Boolean;
    FV1CommitCursor, FV1CommitAnchor: Integer;
    FV1DeleteIndex: Integer;
    FV1DeleteLength: Cardinal;
    FV1Cursor: Integer;
    FV1Spans: TArray<TWaylandPreeditSpan>;
    FSurface, FEntered: Pwl_surface;
    FGetState: TFunc<TWaylandTextState>;
    FApply: TProc<TWaylandTextBatch>;
    FCancel: TProc;
    FState: TWaylandTextState;
    FPending: TWaylandTextBatch;
    FEnabled, FApplying, FWaitForDone: Boolean;
    FSerial, FEnableSerial, FGeneration: Cardinal;
    procedure CommitState;
    procedure Disable;
    procedure SyncV1(Cause: Cardinal);
    procedure V1String(Serial: Cardinal; Text: PAnsiChar; Preedit: Boolean);
    procedure ResetPending;
    procedure CancelComposition;
    procedure Enter(Surface: Pwl_surface);
    procedure Leave(Surface: Pwl_surface);
    procedure Done(Serial: Cardinal);
  public
    constructor Create(Manager: Pzwp_text_input_manager_v3; Seat: Pwl_seat);
    constructor CreateV1(Manager: Pzwp_text_input_manager_v1; Seat: Pwl_seat; const SendKey: TProc<Cardinal, Boolean, TShiftState>);
    destructor Destroy; override;
    procedure SetTarget(Surface: Pwl_surface; const GetState: TFunc<TWaylandTextState>; const Apply: TProc<TWaylandTextBatch>; const Cancel: TProc);
    procedure ClearTarget(Notify: Boolean = True);
    procedure KeyboardFocus(Surface: Pwl_surface);
    procedure Sync(Cause: Cardinal = ZWP_TEXT_INPUT_V3_CHANGE_CAUSE_OTHER);
    property TargetSurface: Pwl_surface read FSurface;
  end;

function MakeSurrounding(const Text: string; Cursor, Anchor: Integer): TWaylandTextState;

function TextPointToOffset(const Text: string; const Point: TPoint): Integer;

function Utf8RangeToUtf16(const Text: UTF8String; StartByte, ByteCount: Integer): Integer;

implementation

uses
  System.Math, FireLinux.Wayland.Client;

function TextPointToOffset(const Text: string; const Point: TPoint): Integer;
var
  I, Line: Integer;
begin
  I := 1;
  Line := 0;
  while (I <= Length(Text)) and (Line < Point.Y) do
  begin
    if Text[I] = #13 then
    begin
      Inc(Line);
      Inc(I);
      if (I <= Length(Text)) and (Text[I] = #10) then
        Inc(I);
    end
    else if Text[I] = #10 then
    begin
      Inc(Line);
      Inc(I);
    end
    else
      Inc(I);
  end;
  Result := I - 1;
  I := 0;
  while (Result < Length(Text)) and (I < Max(0, Point.X)) and not CharInSet(Text[Result + 1], [#10, #13]) do
  begin
    Inc(Result);
    Inc(I);
  end;
end;

function Boundary(const Text: UTF8String; Offset: Integer): Boolean;
begin
  Result := (Offset >= 0) and (Offset <= Length(Text));
  if Result and (Offset < Length(Text)) then
    Result := (Byte(Text[Offset + 1]) and $C0) <> $80;
end;

function Utf8RangeToUtf16(const Text: UTF8String; StartByte, ByteCount: Integer): Integer;
begin
  if (ByteCount < 0) or (StartByte < 0) or (StartByte > Length(Text)) or
    (ByteCount > Length(Text) - StartByte) or not Boundary(Text, StartByte) or
    not Boundary(Text, StartByte + ByteCount) then
    raise EArgumentException.Create('IME range is not on UTF-8 character boundaries');
  Result := Length(UTF8ToString(Copy(Text, StartByte + 1, ByteCount)));
end;

function MakeSurrounding(const Text: string; Cursor, Anchor: Integer): TWaylandTextState;
var
  First, Last, C, A: Integer;
  Bytes: UTF8String;
begin
  Result := Default(TWaylandTextState);
  Result.Enabled := True;
  Cursor := EnsureRange(Cursor, 0, Length(Text));
  Anchor := EnsureRange(Anchor, 0, Length(Text));
  // A UTF-16 selection must not divide a surrogate pair.
  if (Cursor > 0) and (Cursor < Length(Text)) and (Ord(Text[Cursor]) >= $D800) and (Ord(Text[Cursor]) <= $DBFF) and
    (Ord(Text[Cursor + 1]) >= $DC00) and (Ord(Text[Cursor + 1]) <= $DFFF) then
    Dec(Cursor);
  if (Anchor > 0) and (Anchor < Length(Text)) and (Ord(Text[Anchor]) >= $D800) and (Ord(Text[Anchor]) <= $DBFF) and
    (Ord(Text[Anchor + 1]) >= $DC00) and (Ord(Text[Anchor + 1]) <= $DFFF) then
    Dec(Anchor);
  Bytes := UTF8String(Text);
  C := Length(UTF8String(Copy(Text, 1, Cursor)));
  A := Length(UTF8String(Copy(Text, 1, Anchor)));
  if Abs(C - A) > 4000 then
    Exit; // Cannot describe the complete selection within the protocol limit.
  First := Max(0, Min(C, A) - (4000 - Abs(C - A)) div 2);
  while not Boundary(Bytes, First) do
    Inc(First);
  Last := Min(Length(Bytes), First + 4000);
  while not Boundary(Bytes, Last) do
    Dec(Last);
  Result.HasSurrounding := True;
  Result.Text := Copy(Bytes, First + 1, Last - First);
  Result.Cursor := C - First;
  Result.Anchor := A - First;
end;

procedure InputEnter(Data: Pointer; Input: Pzwp_text_input_v3; Surface: Pwl_surface); cdecl;
begin
  TWaylandTextInput(Data).Enter(Surface);
end;

procedure InputLeave(Data: Pointer; Input: Pzwp_text_input_v3; Surface: Pwl_surface); cdecl;
begin
  TWaylandTextInput(Data).Leave(Surface);
end;

procedure InputPreedit(Data: Pointer; Input: Pzwp_text_input_v3; Text: PAnsiChar; First, Last: Int32); cdecl;
begin
  with TWaylandTextInput(Data) do
  begin
    if Text = nil then
      FPending.Preedit := ''
    else
      FPending.Preedit := UTF8ToString(Text);
    FPending.CursorBegin := First;
    FPending.CursorEnd := Last;
  end;
end;

procedure InputCommit(Data: Pointer; Input: Pzwp_text_input_v3; Text: PAnsiChar); cdecl;
begin
  if Text = nil then
    TWaylandTextInput(Data).FPending.Commit := ''
  else
    TWaylandTextInput(Data).FPending.Commit := UTF8ToString(Text);
end;

procedure InputDelete(Data: Pointer; Input: Pzwp_text_input_v3; Before_, After_: UInt32); cdecl;
begin
  with TWaylandTextInput(Data) do
  begin
    FPending.BeforeLength := Before_;
    FPending.AfterLength := After_;
  end;
end;

procedure InputDone(Data: Pointer; Input: Pzwp_text_input_v3; Serial: UInt32); cdecl;
begin
  TWaylandTextInput(Data).Done(Serial);
end;

const
  Listener: Tzwp_text_input_v3_listener = (enter: InputEnter; leave: InputLeave;
      preedit_string: InputPreedit; commit_string: InputCommit; delete_surrounding_text: InputDelete; done: InputDone);

constructor TWaylandTextInput.Create(Manager: Pzwp_text_input_manager_v3; Seat: Pwl_seat);
begin
  inherited Create;
  FProxy := zwp_text_input_manager_v3_get_text_input(Manager, Seat);
  zwp_text_input_v3_add_listener(FProxy, @Listener, Self);
end;

procedure V1Enter(Data: Pointer; Input: Pzwp_text_input_v1; Surface: Pwl_surface); cdecl;
begin
  with TWaylandTextInput(Data) do
    if FEnabled and (FSurface = Surface) then
      FEntered := Surface;
end;

procedure V1Leave(Data: Pointer; Input: Pzwp_text_input_v1); cdecl;
begin
  with TWaylandTextInput(Data) do
    if FEntered <> nil then
    begin
      FEntered := nil;
      FV1DeleteLength := 0;
      FV1HasSelection := False;
      FV1Cursor := Low(Integer);
      FV1Spans := nil;
      CancelComposition;
    end;
end;

procedure V1Modifiers(Data: Pointer; Input: Pzwp_text_input_v1; Map: Pwl_array); cdecl;
var
  Positions: PByte;
  Index, First, Last: NativeUInt;
  Name: UTF8String;
begin
  with TWaylandTextInput(Data) do
  begin
    FillChar(FV1Modifiers, SizeOf(FV1Modifiers), 0);
    if (Map = nil) or (Map.data = nil) then
      Exit;
    Positions := Map.data;
    First := 0;
    Index := 0;
    while (First < Map.size) and (Index < Length(FV1Modifiers)) do
    begin
      Last := First;
      while (Last < Map.size) and (Positions[Last] <> 0) do
        Inc(Last);
      if Last = Map.size then
        Break;
      SetString(Name, PAnsiChar(Positions + First), Last - First);
      if Name = 'Shift' then
        FV1Modifiers[Index] := [ssShift]
      else if Name = 'Control' then
        FV1Modifiers[Index] := [ssCtrl]
      else if (Name = 'Mod1') or (Name = 'Alt') then
        FV1Modifiers[Index] := [ssAlt]
      else if (Name = 'Mod4') or (Name = 'Super') then
        FV1Modifiers[Index] := [ssCommand];
      Inc(Index);
      First := Last + 1;
    end;
  end;
end;

procedure V1PanelState(Data: Pointer; Input: Pzwp_text_input_v1; State: Cardinal); cdecl;
begin
end;

procedure V1Preedit(Data: Pointer; Input: Pzwp_text_input_v1; Serial: Cardinal; Text, Commit: PAnsiChar); cdecl;
begin
  TWaylandTextInput(Data).V1String(Serial, Text, True);
end;

procedure V1Style(Data: Pointer; Input: Pzwp_text_input_v1; Index, Length, Style: Cardinal); cdecl;
var
  Span: TWaylandPreeditSpan;
begin
  if Length = 0 then
    Exit;
  Span.Offset := Index;
  Span.Length := Length;
  Span.Style := Style;
  with TWaylandTextInput(Data) do
    FV1Spans := FV1Spans + [Span];
end;

procedure V1PreeditCursor(Data: Pointer; Input: Pzwp_text_input_v1; Index: Integer); cdecl;
begin
  TWaylandTextInput(Data).FV1Cursor := Max(Index, -1);
end;

procedure V1Commit(Data: Pointer; Input: Pzwp_text_input_v1; Serial: Cardinal; Text: PAnsiChar); cdecl;
begin
  TWaylandTextInput(Data).V1String(Serial, Text, False);
end;

procedure V1CommitCursor(Data: Pointer; Input: Pzwp_text_input_v1; Index, Anchor: Integer); cdecl;
begin
  with TWaylandTextInput(Data) do
  begin
    FV1HasSelection := True;
    FV1CommitCursor := Index;
    FV1CommitAnchor := Anchor;
  end;
end;

procedure V1Delete(Data: Pointer; Input: Pzwp_text_input_v1; Index: Integer; Length: Cardinal); cdecl;
begin
  with TWaylandTextInput(Data) do
  begin
    FV1DeleteIndex := Index;
    FV1DeleteLength := Length;
  end;
end;

procedure V1Key(Data: Pointer; Input: Pzwp_text_input_v1; Serial, Time, Sym, State, Modifiers: Cardinal); cdecl;
var
  Shift: TShiftState;
  I: Integer;
begin
  with TWaylandTextInput(Data) do
  begin
    if not FEnabled or (FEntered <> FSurface) or (Int32(Serial - FEnableSerial) < 0) or not Assigned(FSendKey) then
      Exit;
    Shift := [];
    for I := 0 to High(FV1Modifiers) do
      if Modifiers and (Cardinal(1) shl I) <> 0 then
        Shift := Shift + FV1Modifiers[I];
    FSendKey(Sym, State = WL_KEYBOARD_KEY_STATE_PRESSED, Shift);
  end;
end;

procedure V1Language(Data: Pointer; Input: Pzwp_text_input_v1; Serial: Cardinal; Language: PAnsiChar); cdecl;
begin
end;

procedure V1Direction(Data: Pointer; Input: Pzwp_text_input_v1; Serial, Direction: Cardinal); cdecl;
begin
end;

const
  V1Listener: Tzwp_text_input_v1_listener = (enter: V1Enter; leave: V1Leave;
      modifiers_map: V1Modifiers; input_panel_state: V1PanelState; preedit_string: V1Preedit;
      preedit_styling: V1Style; preedit_cursor: V1PreeditCursor; commit_string: V1Commit;
      cursor_position: V1CommitCursor; delete_surrounding_text: V1Delete; keysym: V1Key;
      Language: V1Language; text_direction: V1Direction);

constructor TWaylandTextInput.CreateV1(Manager: Pzwp_text_input_manager_v1; Seat: Pwl_seat; const SendKey: TProc<Cardinal, Boolean, TShiftState>);
begin
  inherited Create;
  FSeat := Seat;
  FSendKey := SendKey;
  FV1Cursor := Low(Integer);
  FV1 := zwp_text_input_manager_v1_create_text_input(Manager);
  zwp_text_input_v1_add_listener(FV1, V1Listener, Self);
end;

destructor TWaylandTextInput.Destroy;
begin
  // Owners may already be destroyed: never invoke application callbacks from teardown.
  FApply := nil;
  FCancel := nil;
  FGetState := nil;
  if FV1 <> nil then
  begin
    Disable;
    wl_proxy_destroy(Pwl_proxy(FV1));
  end;
  if FProxy <> nil then
    zwp_text_input_v3_destroy(FProxy);
  inherited;
end;

procedure TWaylandTextInput.ResetPending;
begin
  FPending := Default(TWaylandTextBatch);
end;

procedure TWaylandTextInput.CommitState;
begin
  zwp_text_input_v3_commit(FProxy);
  Inc(FSerial);
end;

procedure TWaylandTextInput.CancelComposition;
var
  Cancel: TProc;
begin
  ResetPending;
  Cancel := FCancel;
  if Assigned(Cancel) then
    Cancel();
end;

procedure TWaylandTextInput.SetTarget(Surface: Pwl_surface; const GetState: TFunc<TWaylandTextState>; const Apply: TProc<TWaylandTextBatch>; const Cancel: TProc);
begin
  ClearTarget;
  Inc(FGeneration);
  FSurface := Surface;
  FGetState := GetState;
  FApply := Apply;
  FCancel := Cancel;
  Sync;
end;

procedure TWaylandTextInput.ClearTarget(Notify: Boolean);
var
  Cancel: TProc;
begin
  Inc(FGeneration);
  if Notify then
    Cancel := FCancel;
  FGetState := nil;
  FApply := nil;
  FCancel := nil;
  FSurface := nil;
  FWaitForDone := False;
  ResetPending;
  Disable;
  if Assigned(Cancel) then
    Cancel();
end;

procedure TWaylandTextInput.Enter(Surface: Pwl_surface);
begin
  FEntered := Surface;
  FEnabled := False;
  FWaitForDone := False;
  ResetPending;
  Sync;
end;

procedure TWaylandTextInput.Leave(Surface: Pwl_surface);
begin
  if Surface <> FEntered then
    Exit;
  FEntered := nil;
  FEnabled := False;
  FWaitForDone := False;
  CancelComposition;
end;

function SameState(const A, B: TWaylandTextState): Boolean;
begin
  Result := (A.Enabled = B.Enabled) and (A.HasSurrounding = B.HasSurrounding) and (A.Text = B.Text) and
    (A.Cursor = B.Cursor) and (A.Anchor = B.Anchor) and (A.CursorRect = B.CursorRect) and
    (A.Hint = B.Hint) and (A.Purpose = B.Purpose);
end;

procedure TWaylandTextInput.Disable;
begin
  if not FEnabled then
    Exit;
  if FV1 <> nil then
  begin
    zwp_text_input_v1_hide_input_panel(FV1);
    zwp_text_input_v1_deactivate(FV1, FSeat);
    FEntered := nil;
    FV1DeleteLength := 0;
    FV1HasSelection := False;
    FV1Cursor := Low(Integer);
    FV1Spans := nil;
  end
  else
  begin
    zwp_text_input_v3_disable(FProxy);
    CommitState;
  end;
  FEnabled := False;
end;

procedure TWaylandTextInput.KeyboardFocus(Surface: Pwl_surface);
begin
  if (FV1 = nil) or (Surface = FKeyboardFocus) then
    Exit;
  FKeyboardFocus := Surface;
  if (FSurface <> Surface) and FEnabled then
  begin
    Disable;
    CancelComposition;
  end;
  Sync;
end;

procedure TWaylandTextInput.SyncV1(Cause: Cardinal);
var
  State: TWaylandTextState;
  Generation, Purpose: Cardinal;
  Activating: Boolean;
begin
  if FApplying or (FSurface = nil) or (FSurface <> FKeyboardFocus) or not Assigned(FGetState) then
    Exit;
  Generation := FGeneration;
  State := FGetState();
  if Generation <> FGeneration then
    Exit;
  if not State.Enabled then
  begin
    if FEnabled then
    begin
      Disable;
      CancelComposition;
    end;
    Exit;
  end;
  Activating := not FEnabled;
  if not Activating and SameState(State, FState) then
    Exit;
  if Activating then
    zwp_text_input_v1_activate(FV1, FSeat, FSurface)
  else if (Cause = ZWP_TEXT_INPUT_V3_CHANGE_CAUSE_OTHER) and
    ((State.Text <> FState.Text) or (State.Cursor <> FState.Cursor) or (State.Anchor <> FState.Anchor)) then
  begin
    zwp_text_input_v1_reset(FV1);
    FV1DeleteLength := 0;
    FV1HasSelection := False;
    FV1Cursor := Low(Integer);
    FV1Spans := nil;
    FEnableSerial := FSerial + 1;
  end;
  if State.HasSurrounding then
    zwp_text_input_v1_set_surrounding_text(FV1, PAnsiChar(State.Text), State.Cursor, State.Anchor)
  else
    zwp_text_input_v1_set_surrounding_text(FV1, '', 0, 0);
  Purpose := State.Purpose;
  // v1 has no PIN purpose, so v3's PIN uses the password purpose and later values shift down.
  if Purpose >= ZWP_TEXT_INPUT_V3_CONTENT_PURPOSE_PIN then
    Dec(Purpose);
  zwp_text_input_v1_set_content_type(FV1, State.Hint, Purpose);
  zwp_text_input_v1_set_cursor_rectangle(FV1, State.CursorRect.Left, State.CursorRect.Top,
    Max(1, State.CursorRect.Width), Max(1, State.CursorRect.Height));
  Inc(FSerial);
  zwp_text_input_v1_commit_state(FV1, FSerial);
  if Activating then
  begin
    FEnableSerial := FSerial;
    zwp_text_input_v1_show_input_panel(FV1);
  end;
  FEnabled := True;
  FState := State;
end;

procedure TWaylandTextInput.V1String(Serial: Cardinal; Text: PAnsiChar; Preedit: Boolean);
var
  FirstByte, LastByte: Int64;
  DeleteLength: Cardinal;
  DeleteIndex: Integer;
begin
  if Preedit then
  begin
    FPending.Preedit := UTF8ToString(Text);
    FPending.PreeditSpans := FV1Spans;
    FPending.CursorBegin := FV1Cursor;
    FPending.CursorEnd := FV1Cursor;
    FV1Cursor := Low(Integer);
    FV1Spans := nil;
  end
  else
  begin
    FPending.Commit := UTF8ToString(Text);
    FV1Spans := nil;
    FV1Cursor := Low(Integer);
    FPending.HasCommitSelection := FV1HasSelection and (Serial = FSerial);
    FPending.CommitCursor := FV1CommitCursor;
    FPending.CommitAnchor := FV1CommitAnchor;
    FV1HasSelection := False;
    DeleteLength := FV1DeleteLength;
    DeleteIndex := FV1DeleteIndex;
    FV1DeleteLength := 0;
    FirstByte := Int64(FState.Cursor) + DeleteIndex;
    LastByte := FirstByte + DeleteLength;
    if (Serial = FSerial) and FState.HasSurrounding and (DeleteLength > 0) and
      (FirstByte >= 0) and (LastByte <= Length(FState.Text)) and
      Boundary(FState.Text, FirstByte) and Boundary(FState.Text, LastByte) then
    begin
      FPending.DeleteOffset := Utf8RangeToUtf16(FState.Text, 0, FirstByte) -
        Utf8RangeToUtf16(FState.Text, 0, FState.Cursor);
      FPending.DeleteCount := Utf8RangeToUtf16(FState.Text, FirstByte, DeleteLength);
    end;
  end;
  Done(Serial);
end;

procedure TWaylandTextInput.Sync(Cause: Cardinal);
var
  State: TWaylandTextState;
  Enabling: Boolean;
  Generation: Cardinal;
begin
  if FV1 <> nil then
  begin
    SyncV1(Cause);
    Exit;
  end;
  if FApplying or FWaitForDone or (FSurface = nil) or (FSurface <> FEntered) or not Assigned(FGetState) then
    Exit;
  Generation := FGeneration;
  State := FGetState();
  if Generation <> FGeneration then
    Exit;
  if not State.Enabled then
  begin
    if FEnabled then
    begin
      zwp_text_input_v3_disable(FProxy);
      CommitState;
      FEnabled := False;
      CancelComposition;
    end;
    Exit;
  end;
  Enabling := not FEnabled;
  if not Enabling and SameState(State, FState) then
    Exit;
  // enable resets the last advertised state, including surrounding-text support and privacy hints.
  if Enabling or (FState.HasSurrounding <> State.HasSurrounding) or (FState.Hint <> State.Hint) or
    (FState.Purpose <> State.Purpose) then
  begin
    if FEnabled then
    begin
      Generation := FGeneration;
      CancelComposition;
      if (Generation <> FGeneration) or not Assigned(FGetState) then
        Exit;
      State := FGetState();
    end;
    zwp_text_input_v3_enable(FProxy);
    Enabling := True;
  end;
  if State.HasSurrounding then
    zwp_text_input_v3_set_surrounding_text(FProxy, PAnsiChar(State.Text), State.Cursor, State.Anchor);
  zwp_text_input_v3_set_content_type(FProxy, State.Hint, State.Purpose);
  zwp_text_input_v3_set_cursor_rectangle(FProxy, State.CursorRect.Left, State.CursorRect.Top,
    Max(1, State.CursorRect.Width), Max(1, State.CursorRect.Height));
  zwp_text_input_v3_set_text_change_cause(FProxy, Cause);
  CommitState;
  if Enabling then
    FEnableSerial := FSerial;
  FEnabled := True;
  FState := State;
end;

procedure TWaylandTextInput.Done(Serial: Cardinal);
var
  Batch: TWaylandTextBatch;
  Apply: TProc<TWaylandTextBatch>;
  Generation: Cardinal;
begin
  Batch := FPending;
  ResetPending;
  if not FEnabled or (FSurface <> FEntered) then
    Exit;
  // A response belonging to a previous control must not insert text into the next control.
  if Int32(Serial - FEnableSerial) < 0 then
    Exit;
  Generation := FGeneration;
  Apply := FApply;
  FApplying := True;
  try
    if Assigned(Apply) then
      Apply(Batch);
  finally
    FApplying := False;
  end;
  if Generation <> FGeneration then
    Exit;
  FWaitForDone := (FV1 = nil) and (Serial <> FSerial);
  // A stale done still applies its batch; only state publication waits for a matching serial.
  if not FWaitForDone then
    Sync(ZWP_TEXT_INPUT_V3_CHANGE_CAUSE_INPUT_METHOD);
end;

end.

