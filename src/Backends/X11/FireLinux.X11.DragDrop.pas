unit FireLinux.X11.DragDrop;

interface

uses
  System.Classes, System.SysUtils, System.Types, FMX.Types, FMUX.Api,
  FireLinux.X11.Xlib, FireLinux.DragFormats;

type
  TXDropHandler = function(Window: TXID; const Drag: TDragObject; const Point: TPoint; Action: TFmuxDragAction): TFmuxDragOperation;

  TXDragDrop = class(TComponent)
  private
    type
      TSource = record
        Window, Target, Proxy, StartedAt, Timestamp: TXID;
        Drag: TDragObject;
        Types, CustomTypes, Actions: TArray<TXID>;
        CustomBytes: TArray<TBytes>;
        Text, UriList: TBytes;
        Finished: TProc<TFireLinuxDragAction>;
        Action, SentAction, AcceptedAction: TXID;
        Version: Integer;
        Point, SentPoint: TPoint;
        Waiting, Accepted, Released, Dropped: Boolean;
        Deadline: Int64;
      end;

      TTarget = record
        Window, Source, Requestor, TargetType, Action: TXID;
        Version: Integer;
        Mime: string;
        Position: TPoint;
        Operation: TFmuxDragOperation;
        Drag: TDragObject;
        Transfer: TMemoryStream;
        Deadline: Int64;
        Ready, Hovering, WatchSource: Boolean;
      end;
  private
    FDisplay: Pointer;
    FRoot: TXID;
    FHandler: TXDropHandler;
    FSource: TSource;
    FTarget: TTarget;
    FTargetSerial: Cardinal;
    FAware, FProxy, FEnter, FPosition, FStatus, FLeave, FDrop, FFinished, FSelection, FTypeList, FActionList, FProperty, FCopy, FMove, FLink, FPrivate, FTargets, FIncr, FInternal, FUri, FText, FUtf8, FPlain: TXID;
    procedure Send(Receiver, Window, Message: TXID; A, B, C, D, E: NativeInt);
    function ReadAtom(Window, Prop, Kind: TXID): TXID;
    procedure FindTarget(const Point: TPoint; out Window, Proxy: TXID; out Version: Integer);
    procedure MoveSource(const Point: TPoint; Time: TXID; State: Cardinal = 0);
    function SourceAction(State: Cardinal): TXID;
    function AllowsAction(Action: TXID): Boolean;
    procedure SendPosition;
    procedure DropSource;
    procedure EndSource(Notify: Boolean; Action: TFireLinuxDragAction = TFireLinuxDragAction.None);
    procedure ResetTarget(Notify: Boolean);
    procedure EnterTarget(const Event: TXClientEvent);
    procedure PositionTarget(const Event: TXClientEvent);
    procedure ReplyPosition;
    procedure ReadTarget(const Event: TXSelectionEvent);
    procedure ReadIncrement(const Event: TXPropertyEvent);
    procedure SetTargetData(const Bytes: TBytes; Valid: Boolean);
    procedure DropTarget;
    function AcceptAction(Operation: TFmuxDragOperation): TXID;
    function HandleClient(const Event: TXClientEvent): Boolean;
    function GetDragging: Boolean;
  protected
    procedure Notification(AComponent: TComponent; Operation: TOperation); override;
  public
    constructor Create(Display: Pointer; Root: TXID; Handler: TXDropHandler); reintroduce;
    destructor Destroy; override;
    procedure Advertise(Window: TXID);
    function BeginDrag(Window, Timestamp: TXID; const Point: TPoint; const Data: TDragObject): Boolean;
    function HandleEvent(const Event: TXEvent): Boolean;
    function HandlePointer(const Event: TXEvent): Boolean;
    function SelectionData(const Request: TXSelectionRequest; out Types: TArray<TXID>; out Data: TBytes): Boolean;
    procedure WindowGone(Window: TXID);
    procedure Cancel;
    procedure Tick(Now: Int64);
    property Dragging: Boolean read GetDragging;
  end;

implementation

uses
  System.Math, System.UITypes, System.Rtti, FMX.Controls, FMX.Forms,
  FireLinux.Posix;

const
  XdndVersion = 5;
  XAAtom = 4;
  XAWindow = 33;
  StructureNotifyMask = 1 shl 17;
  PropertyChangeMask = 1 shl 22;
  PointerGrabMask = ( 1 shl 2) or (1 shl 3) or (1 shl 6);
  TransferTimeout = 5000;
  StatusTimeout = 750;
  MaxTransfer = 16 * 1024 * 1024;

constructor TXDragDrop.Create(Display: Pointer; Root: TXID; Handler: TXDropHandler);

  function Atom(const Name: PAnsiChar): TXID;
  begin
    Result := XInternAtom(Display, Name, 0);
  end;

begin
  inherited Create(nil);
  FDisplay := Display;
  FRoot := Root;
  FHandler := Handler;
  FAware := Atom('XdndAware');
  FProxy := Atom('XdndProxy');
  FEnter := Atom('XdndEnter');
  FPosition := Atom('XdndPosition');
  FStatus := Atom('XdndStatus');
  FLeave := Atom('XdndLeave');
  FDrop := Atom('XdndDrop');
  FFinished := Atom('XdndFinished');
  FSelection := Atom('XdndSelection');
  FTypeList := Atom('XdndTypeList');
  FActionList := Atom('XdndActionList');
  FProperty := Atom('_FIRELINUX_XDND_DATA');
  FCopy := Atom('XdndActionCopy');
  FMove := Atom('XdndActionMove');
  FLink := Atom('XdndActionLink');
  FPrivate := Atom('XdndActionPrivate');
  FTargets := Atom('TARGETS');
  FIncr := Atom('INCR');
  FInternal := Atom('application/x-firelinux-drag');
  FUri := Atom(DragUriMime);
  FText := Atom(DragTextMime);
  FPlain := Atom('text/plain');
  FUtf8 := Atom('UTF8_STRING');
end;

destructor TXDragDrop.Destroy;
begin
  ResetTarget(False);
  EndSource(False);
  inherited;
end;

procedure TXDragDrop.Advertise(Window: TXID);
var
  Version: TXID;
begin
  Version := XdndVersion;
  XChangeProperty(FDisplay, Window, FAware, XAAtom, 32, 0, @Version, 1);
end;

procedure TXDragDrop.Send(Receiver, Window, Message: TXID; A, B, C, D, E: NativeInt);
var
  Event: TXEvent;
begin
  Event := Default(TXEvent);
  Event.Client.Header.Kind := 33;
  Event.Client.Header.Display := FDisplay;
  Event.Client.Header.Window := Window;
  Event.Client.MessageType := Message;
  Event.Client.Format := 32;
  Event.Client.Data[0] := A;
  Event.Client.Data[1] := B;
  Event.Client.Data[2] := C;
  Event.Client.Data[3] := D;
  Event.Client.Data[4] := E;
  XSendEvent(FDisplay, Receiver, 0, 0, @Event);
end;

function TXDragDrop.ReadAtom(Window, Prop, Kind: TXID): TXID;
var
  Bytes: TBytes;
  Typ: TXID;
  Format: Integer;
begin
  Result := 0;
  Bytes := ReadXProperty(FDisplay, Window, Prop, Typ, Format, 64);
  if (Typ = Kind) and (Format = 32) and (Length(Bytes) >= SizeOf(TXID)) then
    Result := PXID(Pointer(Bytes))^;
end;

procedure TXDragDrop.FindTarget(const Point: TPoint; out Window, Proxy: TXID; out Version: Integer);
var
  Current, Child, Receiver, CandidateVersion: TXID;
  Depth, X, Y: Integer;
begin
  Window := 0;
  Proxy := 0;
  Version := 0;
  Current := FRoot;
  for Depth := 0 to 31 do
  begin
    Receiver := ReadAtom(Current, FProxy, XAWindow);
    if (Receiver = 0) or (ReadAtom(Receiver, FProxy, XAWindow) <> Receiver) then
      Receiver := Current;
    CandidateVersion := ReadAtom(Receiver, FAware, XAAtom);
    if (CandidateVersion >= 3) and (CandidateVersion <= 255) then
    begin
      Window := Current;
      Proxy := Receiver;
      Version := Min(Integer(CandidateVersion), XdndVersion);
      if Current <> FRoot then
        Exit;
    end;
    if (XTranslateCoordinates(FDisplay, FRoot, Current, Point.X, Point.Y, @X, @Y, @Child) = 0) or
      (Child = 0) or (Child = Current) then
      Exit;
    Current := Child;
  end;
end;

function TXDragDrop.BeginDrag(Window, Timestamp: TXID; const Point: TPoint; const Data: TDragObject): Boolean;
var
  Files: UTF8String;
  Payload: TFireLinuxDragData;
  Format: TFireLinuxDragMime;
  FormatAtom, Existing: TXID;
  Duplicate: Boolean;
begin
  Result := False;
  if FSource.Window <> 0 then
    Exit;
  if Length(Data.Files) > 0 then
    Files := DragFilesToUriList(Data.Files);
  FSource.Drag := Data;
  if Data.Data.IsType<string>then
    FSource.Text := TEncoding.UTF8.GetBytes(Data.Data.AsString);
  if Length(Files) <= MaxTransfer then
  begin
    SetLength(FSource.UriList, Length(Files));
    if Length(Files) > 0 then
      System.Move(Files[1], FSource.UriList[0], Length(Files));
  end;
  if Length(FSource.Text) > MaxTransfer then
    FSource.Text := nil;
  if Length(FSource.UriList) > 0 then
    FSource.Types := [FUri];
  if Length(FSource.Text) > 0 then
    FSource.Types := FSource.Types + [FText, FUtf8, FPlain];
  if Data.Data.IsType<TFireLinuxDragData>then
  begin
    Payload := Data.Data.AsType<TFireLinuxDragData>;
    FSource.Finished := Payload.Finished;
    for Format in Payload.Formats do
    begin
      if not IsDragMimeType(Format.MimeType) or (Length(Format.Bytes) > MaxTransfer) then
        Continue;
      FormatAtom := XInternAtom(FDisplay, PAnsiChar(UTF8String(Format.MimeType)), 0);
      Duplicate := False;
      for Existing in FSource.Types do
        if Existing = FormatAtom then
        begin
          Duplicate := True;
          Break;
        end;
      if (FormatAtom = 0) or Duplicate then
        Continue;
      FSource.Types := FSource.Types + [FormatAtom];
      FSource.CustomTypes := FSource.CustomTypes + [FormatAtom];
      FSource.CustomBytes := FSource.CustomBytes + [Copy(Format.Bytes)];
    end;
  end;
  if (Payload.Actions = []) or (TFireLinuxDragAction.Copy in Payload.Actions) then
    FSource.Actions := [FCopy];
  if TFireLinuxDragAction.Move in Payload.Actions then
    FSource.Actions := FSource.Actions + [FMove];
  if TFireLinuxDragAction.Link in Payload.Actions then
    FSource.Actions := FSource.Actions + [FLink];
  if Length(FSource.Actions) = 0 then
  begin
    FSource := Default(TSource);
    Exit;
  end;
  if Length(FSource.Types) = 0 then
    FSource.Types := [FInternal];
  if XGrabPointer(FDisplay, Window, 0, PointerGrabMask, 1, 1, 0, 0, 0) <> 0 then
  begin
    FSource := Default(TSource);
    Exit;
  end;
  XSetSelectionOwner(FDisplay, FSelection, Window, Timestamp);
  if XGetSelectionOwner(FDisplay, FSelection) = Window then
  begin
    FSource.Window := Window;
    FSource.StartedAt := Timestamp;
    if FSource.Drag.Source is TComponent then
      TComponent(FSource.Drag.Source).FreeNotification(Self);
    if Length(FSource.Types) > 3 then
      XChangeProperty(FDisplay, Window, FTypeList, XAAtom, 32, 0, Pointer(FSource.Types), Length(FSource.Types));
    XChangeProperty(FDisplay, Window, FActionList, XAAtom, 32, 0, Pointer(FSource.Actions), Length(FSource.Actions));
    MoveSource(Point, Timestamp);
    Exit(True);
  end;
  XUngrabPointer(FDisplay, 0);
  FSource := Default(TSource);
end;

function TXDragDrop.AllowsAction(Action: TXID): Boolean;
var
  Offered: TXID;
begin
  if Action = FPrivate then
    Action := FCopy;
  for Offered in FSource.Actions do
    if Offered = Action then
      Exit(True);
  Result := False;
end;

function TXDragDrop.SourceAction(State: Cardinal): TXID;
const
  ShiftMask = 1;
  ControlMask = 4;
begin
  // Xdnd before version 5 has no result flag. Do not offer actions that can lose source data.
  if FSource.Version < 5 then
  begin
    if AllowsAction(FCopy) then
      Exit(FCopy);
    Exit(0);
  end;
  if (State and (ShiftMask or ControlMask) = (ShiftMask or ControlMask)) and AllowsAction(FLink) then
    Exit(FLink);
  if (State and ShiftMask <> 0) and AllowsAction(FMove) then
    Exit(FMove);
  Result := FSource.Actions[0];
end;

procedure TXDragDrop.MoveSource(const Point: TPoint; Time: TXID; State: Cardinal);
var
  Window, Proxy: TXID;
  Version, Index: Integer;
  Offered: array[0..2] of TXID;
  Flags: NativeInt;
begin
  FindTarget(Point, Window, Proxy, Version);
  FSource.Point := Point;
  FSource.Timestamp := Time;
  FSource.Version := Version;
  FSource.Action := SourceAction(State);
  if (Window <> FSource.Target) or (Proxy <> FSource.Proxy) then
  begin
    if FSource.Target <> 0 then
      Send(FSource.Proxy, FSource.Target, FLeave, FSource.Window, 0, 0, 0, 0);
    FSource.Target := Window;
    FSource.Proxy := Proxy;
    FSource.Waiting := False;
    FSource.Accepted := False;
    if Window <> 0 then
    begin
      Flags := Version shl 24;
      if Length(FSource.Types) > Length(Offered) then
        Flags := Flags or 1;
      for Index := 0 to High(Offered) do
        if Index < Length(FSource.Types) then
          Offered[Index] := FSource.Types[Index]
        else
          Offered[Index] := 0;
      Send(Proxy, Window, FEnter, FSource.Window, Flags, Offered[0], Offered[1], Offered[2]);
      SendPosition;
    end;
  end
  else if (Window <> 0) and ((Point <> FSource.SentPoint) or (FSource.Action <> FSource.SentAction)) and
    not FSource.Waiting then
    SendPosition;
end;

procedure TXDragDrop.SendPosition;
var
  XY: Cardinal;
begin
  XY := ((Cardinal(FSource.Point.X) and $FFFF) shl 16) or (Cardinal(FSource.Point.Y) and $FFFF);
  FSource.SentPoint := FSource.Point;
  FSource.Waiting := True;
  FSource.SentAction := FSource.Action;
  Send(FSource.Proxy, FSource.Target, FPosition, FSource.Window, 0, XY, FSource.Timestamp, FSource.SentAction);
end;

procedure TXDragDrop.DropSource;
begin
  if not FSource.Accepted then
  begin
    Cancel;
    Exit;
  end;
  FSource.Dropped := True;
  FSource.Deadline := MonotonicMs + TransferTimeout;
  Send(FSource.Proxy, FSource.Target, FDrop, FSource.Window, 0, FSource.Timestamp, 0, 0);
end;

type
  TXDragSourceWatch = class(TComponent)
    Source: TComponent;
    procedure Notification(AComponent: TComponent; Operation: TOperation); override;
  end;

procedure TXDragSourceWatch.Notification(AComponent: TComponent; Operation: TOperation);
begin
  inherited;
  if (Operation = opRemove) and (AComponent = Source) then
    Source := nil;
end;

procedure TXDragDrop.EndSource(Notify: Boolean; Action: TFireLinuxDragAction);
var
  Source: TObject;
  Control: IControl;
  Window: TXID;
  Watch: TXDragSourceWatch;
  ComponentSource: Boolean;
  Finished: TProc<TFireLinuxDragAction>;
begin
  Window := FSource.Window;
  if Window = 0 then
    Exit;
  Source := FSource.Drag.Source;
  if Source is TComponent then
  begin
    TComponent(Source).RemoveFreeNotification(Self);
    if (csDestroying in TComponent(Source).ComponentState) or
      ((TComponent(Source).Owner <> nil) and (csDestroying in TComponent(Source).Owner.ComponentState)) then
      Source := nil;
  end;
  if not FSource.Released then
    XUngrabPointer(FDisplay, 0);
  if XGetSelectionOwner(FDisplay, FSelection) = Window then
    XSetSelectionOwner(FDisplay, FSelection, 0, 0);
  XDeleteProperty(FDisplay, Window, FTypeList);
  XDeleteProperty(FDisplay, Window, FActionList);
  Finished := FSource.Finished;
  FSource := Default(TSource);
  if Notify and Supports(Source, IControl, Control) then
  try
    // Finish the control gesture even though the X pointer grab consumed the physical MouseUp.
    Watch := TXDragSourceWatch.Create(nil);
    try
      ComponentSource := Source is TComponent;
      if ComponentSource then
      begin
        Watch.Source := TComponent(Source);
        Watch.Source.FreeNotification(Watch);
      end;
      if Control.GetDragMode <> TDragMode.dmAutomatic then
        Control.MouseUp(TMouseButton.mbLeft, [], $FFFF, $FFFF);
      if not ComponentSource or (Watch.Source <> nil) then
        Control.DragEnd;
    finally
      Watch.Free;
    end;
  except
    Application.HandleException(nil);
  end;
  if Notify and Assigned(Finished) then
  try
    Finished(Action);
  except
    Application.HandleException(nil);
  end;
end;

procedure TXDragDrop.Notification(AComponent: TComponent; Operation: TOperation);
begin
  inherited;
  if (Operation = opRemove) and (FSource.Drag.Source = AComponent) then
    FSource.Drag.Source := nil;
  if (Operation = opRemove) and (FTarget.Drag.Source = AComponent) then
    FTarget.Drag.Source := nil;
end;

procedure TXDragDrop.ResetTarget(Notify: Boolean);
var
  State: TTarget;
  Attr: TXWindowAttributes;
begin
  if FTarget.Source = 0 then
    Exit;
  State := FTarget;
  FTarget := Default(TTarget);
  Inc(FTargetSerial);
  State.Transfer.Free;
  if State.Requestor <> 0 then
    XDestroyWindow(FDisplay, State.Requestor);
  if State.WatchSource and (XGetWindowAttributes(FDisplay, State.Source, Attr) <> 0) then
    XSelectInput(FDisplay, State.Source, Attr.YourEventMask and not StructureNotifyMask);
  if Notify and State.Hovering then
    FHandler(State.Window, State.Drag, State.Position, TFmuxDragAction.Cancel);
end;

procedure TXDragDrop.EnterTarget(const Event: TXClientEvent);
var
  Version, Format, Count: Integer;
  Bytes: TBytes;
  Typ, Candidate, Offered: TXID;
  Types, Preferred: TArray<TXID>;
  Attr: TXWindowAttributes;
  AtomName: PAnsiChar;
  Mime: string;
begin
  Version := (Cardinal(Event.Data[1]) shr 24) and $FF;
  if (Version < 3) or (Version > XdndVersion) or (Event.Data[0] = 0) then
    Exit;
  ResetTarget(True);
  FTarget.Window := Event.Header.Window;
  FTarget.Source := TXID(Event.Data[0]);
  FTarget.Version := Version;
  if (FSource.Window <> 0) and (FSource.Window = FTarget.Source) then
  begin
    FTarget.Ready := True;
    Exit;
  end;
  if (XGetWindowAttributes(FDisplay, FTarget.Source, Attr) <> 0) and
    (Attr.YourEventMask and StructureNotifyMask = 0) then
  begin
    XSelectInput(FDisplay, FTarget.Source, Attr.YourEventMask or StructureNotifyMask);
    FTarget.WatchSource := True;
  end;
  Types := [TXID(Event.Data[2]), TXID(Event.Data[3]), TXID(Event.Data[4])];
  if Event.Data[1] and 1 <> 0 then
  begin
    Bytes := ReadXProperty(FDisplay, FTarget.Source, FTypeList, Typ, Format, 256);
    if (Typ = XAAtom) and (Format = 32) then
    begin
      Count := Length(Bytes) div SizeOf(TXID);
      SetLength(Types, Count);
      if Count > 0 then
        System.Move(Bytes[0], Types[0], Length(Bytes));
    end;
  end;
  Preferred := [FUri, FText, FUtf8, FPlain];
  for Mime in FireLinuxDragMimePreferences do
  begin
    Candidate := XInternAtom(FDisplay, PAnsiChar(UTF8String(Mime)), 1);
    if Candidate = 0 then
      Continue;
    for Offered in Types do
      if Candidate = Offered then
      begin
        if (Candidate <> FUri) and (Candidate <> FText) and (Candidate <> FUtf8) and (Candidate <> FPlain) then
          FTarget.Mime := Mime;
        FTarget.TargetType := Candidate;
        Exit;
      end;
  end;
  for Candidate in Preferred do
    for Offered in Types do
      if Offered = Candidate then
      begin
        FTarget.TargetType := Candidate;
        Exit;
      end;
  for Offered in Types do
    if (Offered <> 0) and (Offered <> FInternal) then
    begin
      AtomName := XGetAtomName(FDisplay, Offered);
      if AtomName = nil then
        Continue;
      try
        Mime := UTF8ToString(AtomName);
      finally
        XFree(AtomName);
      end;
      if IsDragMimeType(Mime) then
      begin
        FTarget.Mime := Mime;
        FTarget.TargetType := Offered;
        Exit;
      end;
    end;
end;

procedure TXDragDrop.PositionTarget(const Event: TXClientEvent);
var
  XY: Cardinal;
begin
  XY := Cardinal(Event.Data[2]);
  FTarget.Position := Point(SmallInt(XY shr 16), SmallInt(XY and $FFFF));
  FTarget.Action := TXID(Event.Data[4]);
  if FTarget.Ready or (FTarget.TargetType = 0) then
    ReplyPosition
  else if FTarget.Requestor = 0 then
  begin
    FTarget.Requestor := XCreateSimpleWindow(FDisplay, FRoot, 0, 0, 1, 1, 0, 0, 0);
    XSelectInput(FDisplay, FTarget.Requestor, PropertyChangeMask);
    FTarget.Deadline := MonotonicMs + TransferTimeout;
    XConvertSelection(FDisplay, FSelection, FTarget.TargetType, FProperty, FTarget.Requestor, TXID(Event.Data[3]));
  end;
end;

function TXDragDrop.AcceptAction(Operation: TFmuxDragOperation): TXID;
begin
  Result := 0;
  if (Operation <> TFmuxDragOperation.None) and (FTarget.Source = FSource.Window) then
    Exit(FTarget.Action); // A local target can choose its own logical operation.
  case Operation of
    TFmuxDragOperation.Copy:
      Result := FCopy;
    TFmuxDragOperation.Move:
      if FTarget.Action = FMove then
        Result := FMove;
    TFmuxDragOperation.Link:
      if FTarget.Action = FLink then
        Result := FLink;
  end;
  if (Result = FCopy) and (FTarget.Action = FPrivate) then
    Result := FPrivate;
end;

procedure TXDragDrop.ReplyPosition;
var
  Operation: TFmuxDragOperation;
  Action: TXID;
  Flags: Integer;
  Serial: Cardinal;
  Drag: TDragObject;
begin
  Serial := FTargetSerial;
  Operation := TFmuxDragOperation.None;
  if FTarget.Ready then
  begin
    if FTarget.Source = FSource.Window then
      Drag := FSource.Drag
    else
      Drag := FTarget.Drag;
    FTarget.Hovering := True;
    Operation := FHandler(FTarget.Window, Drag, FTarget.Position, TFmuxDragAction.Over);
  end;
  if Serial <> FTargetSerial then
    Exit;
  Action := AcceptAction(Operation);
  Flags := 2; // request further positions
  if Action <> 0 then
    Flags := Flags or 1
  else
    Operation := TFmuxDragOperation.None;
  FTarget.Operation := Operation;
  Send(FTarget.Source, FTarget.Source, FStatus, FTarget.Window, Flags, 0, 0, Action);
end;

procedure TXDragDrop.SetTargetData(const Bytes: TBytes; Valid: Boolean);
var
  Value: string;
  Index, Count: Integer;
  TargetType: TXID;
  Payload: TFireLinuxDragMime;
begin
  FTarget.Deadline := 0;
  FreeAndNil(FTarget.Transfer);
  TargetType := FTarget.TargetType;
  FTarget.TargetType := 0;
  if not Valid then
  begin
    ReplyPosition;
    Exit;
  end;
  if FTarget.Mime <> '' then
  begin
    Payload.MimeType := FTarget.Mime;
    Payload.Bytes := Bytes;
    FTarget.Drag.Data := TValue.From<TFireLinuxDragMime>(Payload);
    FTarget.Ready := True;
    ReplyPosition;
    Exit;
  end;
  Count := Length(Bytes);
  while (Count > 0) and (Bytes[Count - 1] = 0) do
    Dec(Count);
  if Count > 0 then
  begin
    Value := TEncoding.UTF8.GetString(Bytes, 0, Count);
    if (TargetType = FPlain) and (TEncoding.UTF8.GetByteCount(Value) <> Count) then
    begin
      SetLength(Value, Count);
      for Index := 0 to Count - 1 do
        Value[Index + 1] := Char(Bytes[Index]); // unqualified text/plain can be ISO-8859-1
    end;
    if Pos(#0, Value) = 0 then
      if TargetType = FUri then
      begin
        FTarget.Drag.Files := DragUriListToFiles(Value);
        FTarget.Ready := Length(FTarget.Drag.Files) > 0;
      end
      else
      begin
        FTarget.Drag.Data := Value;
        FTarget.Ready := True;
      end;
  end;
  ReplyPosition;
end;

procedure TXDragDrop.ReadTarget(const Event: TXSelectionEvent);
var
  Bytes: TBytes;
  Typ: TXID;
  Format: Integer;
begin
  if FTarget.Ready or (FTarget.TargetType = 0) or (Event.Target <> FTarget.TargetType) then
    Exit;
  if Event.Prop <> FProperty then
  begin
    SetTargetData(nil, False);
    Exit;
  end;
  Bytes := ReadXProperty(FDisplay, FTarget.Requestor, FProperty, Typ, Format);
  XDeleteProperty(FDisplay, FTarget.Requestor, FProperty);
  if (Typ = FIncr) and (Format = 32) and (Length(Bytes) = SizeOf(TXID)) and
    (PXID(Pointer(Bytes))^ <= MaxTransfer) then
  begin
    FTarget.Transfer := TMemoryStream.Create;
    Exit;
  end;
  SetTargetData(Bytes, (Typ = FTarget.TargetType) and (Format = 8) and (Length(Bytes) <= MaxTransfer));
end;

procedure TXDragDrop.ReadIncrement(const Event: TXPropertyEvent);
var
  Bytes: TBytes;
  Typ: TXID;
  Format: Integer;
begin
  if (FTarget.Transfer = nil) or (Event.Atom <> FProperty) or (Event.State <> 0) then
    Exit;
  Bytes := ReadXProperty(FDisplay, FTarget.Requestor, FProperty, Typ, Format);
  XDeleteProperty(FDisplay, FTarget.Requestor, FProperty);
  if (Typ <> FTarget.TargetType) or (Format <> 8) or (FTarget.Transfer.Size + Length(Bytes) > MaxTransfer) then
    SetTargetData(nil, False)
  else if Length(Bytes) = 0 then
  begin
    SetLength(Bytes, FTarget.Transfer.Size);
    if Length(Bytes) > 0 then
      System.Move(FTarget.Transfer.Memory^, Bytes[0], Length(Bytes));
    SetTargetData(Bytes, True);
  end
  else
    FTarget.Transfer.WriteBuffer(Bytes[0], Length(Bytes));
end;

procedure TXDragDrop.DropTarget;
var
  Operation: TFmuxDragOperation;
  Action, Source, Window: TXID;
  Drag: TDragObject;
  Serial, Version: Cardinal;
begin
  Serial := FTargetSerial;
  Version := FTarget.Version;
  Source := FTarget.Source;
  Window := FTarget.Window;
  Action := AcceptAction(FTarget.Operation);
  if Action <> 0 then
  begin
    if Source = FSource.Window then
      Drag := FSource.Drag
    else
      Drag := FTarget.Drag;
    Operation := FHandler(Window, Drag, FTarget.Position, TFmuxDragAction.Drop);
    if Operation = TFmuxDragOperation.None then
      Action := 0;
  end;
  if Version < 5 then
    Send(Source, Source, FFinished, Window, 0, 0, 0, 0)
  else
    Send(Source, Source, FFinished, Window, Ord(Action <> 0), Action, 0, 0);
  if Serial = FTargetSerial then
    ResetTarget(Action = 0);
end;

function TXDragDrop.HandleClient(const Event: TXClientEvent): Boolean;
var
  Message, Action: TXID;
  Operation: TFireLinuxDragAction;
begin
  Message := Event.MessageType;
  Result := False;
  if Event.Format <> 32 then
    Exit;
  if (FSource.Window <> 0) and (Event.Header.Window = FSource.Window) and
    (TXID(Event.Data[0]) = FSource.Target) then
  begin
    if (Message = FStatus) and FSource.Waiting and not FSource.Dropped then
    begin
      FSource.Waiting := False;
      FSource.AcceptedAction := TXID(Event.Data[4]);
      FSource.Accepted := (Event.Data[1] and 1 <> 0) and (FSource.SentAction <> 0) and
        AllowsAction(FSource.AcceptedAction) and ((FSource.Version >= 5) or
        (FSource.AcceptedAction = FCopy) or (FSource.AcceptedAction = FPrivate));
      if (FSource.Point <> FSource.SentPoint) or (FSource.Action <> FSource.SentAction) then
        SendPosition
      else if FSource.Released then
        DropSource;
      Exit(True);
    end;
    if (Message = FFinished) and FSource.Dropped then
    begin
      Operation := TFireLinuxDragAction.None;
      Action := FSource.AcceptedAction;
      if (FSource.Version < 5) or ((Event.Data[1] and 1 <> 0) and (TXID(Event.Data[2]) = Action)) then
      begin
        if (Action = FCopy) or (Action = FPrivate) then
          Operation := TFireLinuxDragAction.Copy
        else if Action = FMove then
          Operation := TFireLinuxDragAction.Move
        else if Action = FLink then
          Operation := TFireLinuxDragAction.Link;
      end;
      EndSource(True, Operation);
      Exit(True);
    end;
  end;
  if Message = FEnter then
  begin
    EnterTarget(Event);
    Exit(True);
  end;
  if (FTarget.Source = 0) or (Event.Header.Window <> FTarget.Window) or
    (TXID(Event.Data[0]) <> FTarget.Source) then
    Exit;
  if Message = FPosition then
    PositionTarget(Event)
  else if Message = FDrop then
    DropTarget
  else if Message = FLeave then
    ResetTarget(True)
  else
    Exit;
  Result := True;
end;

function TXDragDrop.HandleEvent(const Event: TXEvent): Boolean;
begin
  Result := False;
  case Event.Any.Kind of
    17: // DestroyNotify
      if Event.Destroy.Window = FTarget.Source then
      begin
        FTarget.WatchSource := False;
        ResetTarget(True);
      end;
    28:
      if (FTarget.Requestor <> 0) and (Event.Any.Window = FTarget.Requestor) then
      begin
        ReadIncrement(Event.Prop);
        Result := True;
      end;
    29:
      if (FSource.Window <> 0) and (Event.Any.Window = FSource.Window) and
        (Event.Selection.Selection = FSelection) and (XGetSelectionOwner(FDisplay, FSelection) <> FSource.Window) then
      begin
        Cancel;
        Result := True;
      end;
    31:
      if (FTarget.Requestor <> 0) and (Event.Any.Window = FTarget.Requestor) and
        (Event.Selection.Selection = FSelection) then
      begin
        ReadTarget(Event.Selection);
        Result := True;
      end;
    33:
      Result := HandleClient(Event.Client);
  end;
end;

function TXDragDrop.GetDragging: Boolean;
begin
  Result := (FSource.Window <> 0) and not FSource.Released;
end;

function TXDragDrop.HandlePointer(const Event: TXEvent): Boolean;
var
  Sym: TXID;
begin
  Result := False;
  if not Dragging then
    Exit;
  case Event.Any.Kind of
    2:
      begin
        Sym := 0;
        XLookupString(@Event.Key, nil, 0, @Sym, nil);
        Result := Sym = $FF1B; // Escape
        if Result then
          Cancel;
      end;
    4, 5, 6:
      begin
        Result := True;
        if Event.Any.Kind = 6 then
          MoveSource(Point(Event.Key.RootX, Event.Key.RootY), Event.Key.Time, Event.Key.State)
        else if (Event.Any.Kind = 5) and (Event.Key.KeyCode = 1) then
        begin
          MoveSource(Point(Event.Key.RootX, Event.Key.RootY), Event.Key.Time, Event.Key.State);
          FSource.Released := True;
          XUngrabPointer(FDisplay, Event.Key.Time);
          if FSource.Waiting then
            FSource.Deadline := MonotonicMs + StatusTimeout
          else
            DropSource;
        end;
      end;
  end;
end;

function TXDragDrop.SelectionData(const Request: TXSelectionRequest; out Types: TArray<TXID>; out Data: TBytes): Boolean;
var
  I: Integer;
begin
  Types := nil;
  Data := nil;
  Result := False;
  if (FSource.Window = 0) or (Request.Header.Window <> FSource.Window) or
    (Request.Selection <> FSelection) or
    ((Request.Time <> 0) and
    ((Int64(Request.Time) - Int64(FSource.StartedAt)) and $80000000 <> 0)) then
    Exit;
  for I := 0 to High(FSource.CustomTypes) do
    if FSource.CustomTypes[I] = Request.Target then
    begin
      Data := FSource.CustomBytes[I];
      Exit(True);
    end;
  if Request.Target = FTargets then
    Types := [FTargets] + FSource.Types
  else if Request.Target = FUri then
    Data := FSource.UriList
  else if (Request.Target = FText) or (Request.Target = FUtf8) or (Request.Target = FPlain) then
    Data := FSource.Text;
  Result := (Length(Types) > 0) or (Length(Data) > 0);
end;

procedure TXDragDrop.WindowGone(Window: TXID);
begin
  if FTarget.Window = Window then
    ResetTarget(False)
  else if FTarget.Source = Window then
    ResetTarget(True);
  if FSource.Window = Window then
    EndSource(False)
  else if FSource.Target = Window then
    Cancel;
end;

procedure TXDragDrop.Cancel;
begin
  if (FSource.Target <> 0) and not FSource.Dropped then
    Send(FSource.Proxy, FSource.Target, FLeave, FSource.Window, 0, 0, 0, 0);
  EndSource(True);
end;

procedure TXDragDrop.Tick(Now: Int64);
begin
  if (FTarget.Deadline <> 0) and (Now >= FTarget.Deadline) then
    SetTargetData(nil, False);
  if (FSource.Deadline <> 0) and (Now >= FSource.Deadline) then
    Cancel;
end;

end.

