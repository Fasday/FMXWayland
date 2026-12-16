unit FireLinux.X11.Fmux;

interface

/// <summary>Replaces the display-dependent FMUX functions; bitmap, canvas and dialog functions are shared.
/// Safe during FMUX.Api.LoadLib: does not connect or register FMX services.</summary>
procedure AssignX11Api;

implementation

uses
  System.SysUtils, System.Types, System.Classes, System.Math, System.UITypes,
  System.Generics.Collections, Posix.Stdlib, Posix.Unistd, FMUX.Api, FMX.Types,
  FMX.Graphics, FMX.Forms, FMX.Platform, FMX.Platform.Linux, FireLinux.X11.Xlib,
  FireLinux.Posix, FireLinux.RasterFrame, FireLinux.Cairo, FireLinux.Keys,
  FireLinux.Xkb, FireLinux.Log, FireLinux.Dialogs, FireLinux.SystemFont,
  FireLinux.Frame, FireLinux.OpenGL, FMX.Controls, FMX.Text,
  FireLinux.X11.DragDrop, FireLinux.X11.InputMethod, FireLinux.Clipboard,
  FireLinux.Ime, FireLinux.X11.RandR, FireLinux.X11.Touch, FireLinux.Input,
  System.Messaging, FireLinux.Desktop, FireLinux.X11.Desktop;

type
  TXDragService = class(TInterfacedObject, IFMXDragDropService)
    procedure BeginDragDrop(AForm: TCommonCustomForm; const Data: TDragObject; ABitmap: TBitmap);
  end;

  TXDragFormAccess = class(TCommonCustomForm);

  PXDragObject = ^TDragObject;

  TXWindow = class
    ID: TXID;
    Parent: TXWindow;
    PopupSerial: UInt64;
    NativeAncestors: TArray<TXID>;
    OriginDirty: Boolean;
    CreateInfo: TFmuxCreateStruct;
    Input: IWindowInput;
    Bounds: TRectF;
    Visible, Dirty, Painting, FullScreen: Boolean;
    State: TFmuxWindowState;
    Pixels: TArray<Cardinal>;
    PixelWidth, PixelHeight, DeviceWidth, DeviceHeight: Integer;
    GC: Pointer;
    Visual: Pointer;
    Depth: Integer;
    Colormap: TXID;
    Transparent, HasAlpha, UseShape: Boolean;
    Decorated, ManualMaximized: Boolean;
    RestoreBounds: TRectF;
    FrameHandle: TWindowHandle;
    FrameListener: IFireLinuxWindowFrameListener;
    Shape: TXRectangles;
    function FrameStates: Cardinal;
    procedure NotifyFrame;
    procedure UpdateShape(const Data: TArray<Cardinal>; Width, Height: Integer);
    procedure Paint;
    destructor Destroy; override;
  end;

  TXWindowRef = record
    Window: TXWindow;
    ID: TXID;
  end;

  TXTimer = record
    Interval: Integer;
    Due: Int64;
    Proc: TFmuxTimerProc;
    Data, Code: Pointer;
  end;

  TXTransfer = record
    Requestor, Prop, Target: TXID;
    Text: TBytes;
    Offset: Integer;
    Deadline: Int64;
  end;

  TXFrameService = class(TInterfacedObject, IFireLinuxWindowFrame)
  private
    function WindowOf(const Handle: TWindowHandle): TXWindow;
    function StartDrag(const Handle: TWindowHandle; Edges: Cardinal): Boolean;
  public
    procedure SetDecorated(const AHandle: TWindowHandle; const AValue: Boolean);
    function GetDecorated(const AHandle: TWindowHandle): Boolean;
    function BeginMove(const AHandle: TWindowHandle): Boolean;
    function BeginResize(const AHandle: TWindowHandle; const AEdges: Cardinal): Boolean;
    function ShowWindowMenu(const AHandle: TWindowHandle; const AClientPoint: TPointF): Boolean;
    procedure Minimize(const AHandle: TWindowHandle);
    procedure SetMaximized(const AHandle: TWindowHandle; const AValue: Boolean);
    function GetStates(const AHandle: TWindowHandle): Cardinal;
    function GetCapabilities(const AHandle: TWindowHandle): Cardinal;
    procedure SetFrameListener(const AHandle: TWindowHandle; const AListener: IFireLinuxWindowFrameListener);
  end;

  TXFrameDrag = record
    Window: TXWindow;
    Edges: Cardinal;
    StartPoint: TPointF;
    Bounds: TRectF;
    Started, Native: Boolean;
  end;

const
  CEventMask = ( 1 shl 0) or (1 shl 1) or (1 shl 2) or (1 shl 3) or (1 shl 5) or
    (1 shl 6) or (1 shl 15) or (1 shl 17) or (1 shl 21) or (1 shl 22);
  CRootMask = ( 1 shl 19) or (1 shl 20);

var
  GDisplay: Pointer;
  GScreen: Integer;
  GRandR: TXRandR;
  GTouch: TXTouch;
  GMonitors: TXMonitors;
  GScale: Single = 1;
  GLayoutDirty: Boolean;
  GResources, GWorkAreaAtom, GDesktopAtom: TXID;
  GScreenWidth, GScreenHeight: Cardinal;
  GRoot, GSelectionWindow, GCursor, GDefaultCursor: TXID;
  GCursorShape: Cardinal;
  GWindows: TList<TXWindow>;
  GModal: TList<TXWindow>;
  GTimers: TDictionary<NativeInt, TXTimer>;
  GNextTimer: NativeInt;
  GMain, GFocus, GActive, GPopup: TXWindow;
  GFocusDirty: Boolean;
  GOriginsDirty: Boolean;
  GGrabWindow: TXWindow;
  GGrabIsPopup: Boolean;
  GQuit: Boolean;
  GWakeFd: Integer = -1;
  GWakeProc: TFmuxWakeMainThreadProc;
  GIdle: TFmuxIdleProc;
  GClipboard: TClipboardItems;
  GSelectionDone, GSelectionBusy: Boolean;
  GSelectionIncr: Boolean;
  GSelectionProperty, GSelectionTarget, GSelectionType: TXID;
  GSelectionFormat, GSelectionLength: Integer;
  GReadWindow: TXID;
  GSelectionBytes: TBytes;
  GTransfers: TList<TXTransfer>;
  GPreviousErrorHandler: Pointer;
  GContext: PXkbContext;
  GComposeTable: PXkbComposeTable;
  GCompose: PXkbComposeState;
  GLastClickTime: NativeUInt;
  GLastClickWindow: TXID;
  GLastClickButton: Cardinal;
  GLastClickPos: TPoint;
  GInputState: Integer;
  GLeftPressed: Boolean;
  GPressWindow: TXWindow;
  GPressPoint: TPointF;
  GPressTime: TXID;
  GDnd: TXDragDrop;
  GDragServiceRegistered: Boolean;
  GIme: TXInputMethod;
  GImeSpotDirty: Boolean;
  GImeRect: TRect;
  GFrameDrag: TXFrameDrag;
  GWMAtoms: TArray<TXID>;
  GWMAtomsLoaded: Boolean;
  GPopupSerial: UInt64;

procedure EndFrameDrag(Notify: Boolean = True); forward;

function HandleFrameDrag(const E: TXEvent): Boolean; forward;

procedure ForwardImeKey(Window, Sym: TXID; Code, State: Cardinal); forward;

procedure XDestroyWindowFmux(Wnd: Pointer); cdecl; forward;

procedure Disconnect; forward;

function XDropHandler(Window: TXID; const Drag: TDragObject; const Point: TPoint; Action: TFmuxDragAction): TFmuxDragOperation; forward;

function XMousePos: TPointF; cdecl; forward;

function Atom(const Name: UTF8String): TXID;
begin
  Result := XInternAtom(GDisplay, PAnsiChar(Name), 0);
end;

function Alive(W: TXWindow): Boolean;
begin
  Result := (W <> nil) and (GWindows <> nil) and GWindows.Contains(W);
end;

function SameWindow(W: TXWindow; ID: TXID): Boolean;
begin
  // A callback can free a window and allocate its replacement at exactly the same Pascal address.
  Result := Alive(W) and (W.ID = ID);
end;

function WindowSnapshot: TArray<TXWindowRef>;
var
  I: Integer;
begin
  SetLength(Result, GWindows.Count);
  for I := 0 to GWindows.Count - 1 do
  begin
    Result[I].Window := GWindows[I];
    Result[I].ID := GWindows[I].ID;
  end;
end;

function FindWindow(ID: TXID): TXWindow;
var
  W: TXWindow;
begin
  for W in GWindows do
    if W.ID = ID then
      Exit(W);
  Result := nil;
end;

function HasAncestor(W: TXWindow; ID: TXID): Boolean;
var
  Ancestor: TXID;
begin
  for Ancestor in W.NativeAncestors do
    if Ancestor = ID then
      Exit(True);
  Result := False;
end;

procedure WatchAncestors(W: TXWindow);
var
  Node, Root, Parent: TXID;
  Children: Pointer;
  Count: Cardinal;
begin
  W.NativeAncestors := nil;
  Node := W.ID;
  while True do
  begin
    Children := nil;
    if XQueryTree(GDisplay, Node, @Root, @Parent, @Children, @Count) = 0 then
      Break;
    if Children <> nil then
      XFree(Children);
    if (Parent = 0) or (Parent = GRoot) then
      Break;
    W.NativeAncestors := W.NativeAncestors + [Parent];
    // Moving a WM frame changes our root origin even if the WM sends no synthetic client ConfigureNotify.
    // StructureNotify can be selected by multiple clients; never request the WM's exclusive redirect mask.
    if FindWindow(Parent) <> nil then
      XSelectInput(GDisplay, Parent, CEventMask)
    else
      XSelectInput(GDisplay, Parent, 1 shl 17);
    Node := Parent;
  end;
  W.OriginDirty := True;
  GOriginsDirty := True;
end;

function Device(Value: Single): Integer; inline;
begin
  Result := Round(Value * GScale);
end;

function Logical(Value: Integer): Integer; inline;
begin
  Result := Round(Value / GScale);
end;

function LogicalRect(const R: TRect): TRect;
begin
  Result := Rect(Logical(R.Left), Logical(R.Top), Logical(R.Right), Logical(R.Bottom));
end;

procedure SetClientOrigin(W: TXWindow; X, Y: Integer);
var
  R: TRectF;
begin
  W.OriginDirty := False;
  X := Logical(X);
  Y := Logical(Y);
  if (W.Bounds.Left = X) and (W.Bounds.Top = Y) then
    Exit;
  R := W.Bounds;
  R.Offset(X - R.Left, Y - R.Top);
  WlLog(TWlLogLevel.Trace, 'X11 origin $%x: %d,%d', [W.ID, X, Y]);
  W.Bounds := R;
  if Assigned(W.CreateInfo.BoundsChanged) then
    W.CreateInfo.BoundsChanged(W.CreateInfo.Data, R);
end;

procedure RefreshOrigins;
var
  W: TXWindow;
  Ref: TXWindowRef;
  X, Y: Integer;
  Child: TXID;
begin
  if not GOriginsDirty then
    Exit;
  GOriginsDirty := False;
  for Ref in WindowSnapshot do
  begin
    W := Ref.Window;
    if SameWindow(W, Ref.ID) and W.OriginDirty then
      if XTranslateCoordinates(GDisplay, W.ID, GRoot, 0, 0, @X, @Y, @Child) <> 0 then
        SetClientOrigin(W, X, Y);
  end;
end;

function HasWindowAncestor(W, Ancestor: TXWindow): Boolean;
var
  Steps: Integer;
begin
  for Steps := 0 to GWindows.Count do
  begin
    if (W <> nil) and (W = Ancestor) then
      Exit(True);
    if not Alive(W) then
      Break;
    W := W.Parent;
  end;
  Result := False;
end;

function ActivationWindow(W: TXWindow): TXWindow;
var
  Steps: Integer;
begin
  Result := nil;
  for Steps := 0 to GWindows.Count do
  begin
    if not Alive(W) then
      Exit;
    if not W.CreateInfo.Popup then
      Exit(W);
    W := W.Parent;
  end;
end;

function InputAllowed(W: TXWindow): Boolean;
begin
  Result := (GModal.Count = 0) or
    ((GModal.Last <> nil) and (ActivationWindow(W) = GModal.Last));
end;

procedure RefreshImeFocus;
begin
  if GIme = nil then
    Exit;
  if Alive(GFocus) and InputAllowed(GFocus) then
    GIme.Focus(GFocus.ID)
  else
    GIme.Focus(0);
end;

procedure RefreshFocus;
var
  Focus: TXID;
  RevertTo: Integer;
  OldActive, NewActive: TXWindow;
  OldID, NewID: TXID;
begin
  if not GFocusDirty then
    Exit;
  GFocusDirty := False;
  // Consume a FocusOut/FocusIn sequence as one transition. In particular, Weston/WSLg gives real X keyboard
  // focus to an override-redirect popup. Telling FMX that its owner deactivated closes that very popup.
  // Query only on focus changes, never in the mouse-motion/hit-testing path.
  XGetInputFocus(GDisplay, @Focus, @RevertTo);
  GFocus := FindWindow(Focus);
  RefreshImeFocus;
  NewActive := ActivationWindow(GFocus);
  OldActive := GActive;
  if OldActive = NewActive then
    Exit;
  OldID := 0;
  NewID := 0;
  if Alive(OldActive) then
    OldID := OldActive.ID;
  if Alive(NewActive) then
    NewID := NewActive.ID;
  GActive := nil;
  if Alive(OldActive) then
  begin
    OldActive.Input.Cancel;
    if SameWindow(OldActive, OldID) then
      OldActive.NotifyFrame;
  end;
  if GCompose <> nil then
    xkb_compose_state_reset(GCompose);
  if SameWindow(OldActive, OldID) and InputAllowed(OldActive) and Assigned(OldActive.CreateInfo.Activate) then
    OldActive.CreateInfo.Activate(OldActive.CreateInfo.Data, False);
  // The deactivation callback may close popups or destroy forms.
  if SameWindow(NewActive, NewID) and InputAllowed(NewActive) then
  begin
    GActive := NewActive;
    NewActive.NotifyFrame;
    if SameWindow(NewActive, NewID) and Assigned(NewActive.CreateInfo.Activate) then
      NewActive.CreateInfo.Activate(NewActive.CreateInfo.Data, True);
  end;
end;

procedure GrabPointer(W: TXWindow; Popup: Boolean);
begin
  if not Alive(W) or not W.Visible or not InputAllowed(W) or
    ((GDnd <> nil) and GDnd.Dragging) then
    Exit;
  if XGrabPointer(GDisplay, W.ID, Ord(Popup), (1 shl 2) or (1 shl 3) or (1 shl 6),
    1, 1, 0, 0, 0) = 0 then
  begin
    GGrabWindow := W;
    GGrabIsPopup := Popup;
  end;
end;

procedure UngrabPointer(W: TXWindow = nil);
begin
  if (W <> nil) and (GGrabWindow <> W) then
    Exit;
  // nil releases even an implicit X11 button grab, e.g. when a dialog opens from a MouseDown handler.
  if GDisplay <> nil then
    XUngrabPointer(GDisplay, 0);
  GGrabWindow := nil;
  GGrabIsPopup := False;
end;

procedure RestorePopupGrab;
var
  W: TXWindow;
begin
  GPopup := nil;
  for W in GWindows do
    if W.Visible and W.CreateInfo.Popup and InputAllowed(W) and
      ((GPopup = nil) or (W.PopupSerial > GPopup.PopupSerial)) then
      GPopup := W;
  if (GGrabWindow <> nil) and not GGrabIsPopup then
    Exit;
  if GPopup <> nil then
  begin
    if (GGrabWindow <> GPopup) or not GGrabIsPopup then
      GrabPointer(GPopup, True);
  end
  else if GGrabIsPopup then
    UngrabPointer;
end;

procedure HideOwnedPopups(Owner: TXWindow);
var
  W: TXWindow;
  Children: TArray<TXWindow>;
begin
  Children := nil;
  for W in GWindows do
    if W.CreateInfo.Popup and HasWindowAncestor(W.Parent, Owner) then
      Children := Children + [W];
  // No FMX callbacks during owner destruction: its controls may already be partially torn down.
  for W in Children do
  begin
    W.Parent := nil;
    W.Visible := False;
    W.Input.Leave;
    UngrabPointer(W);
    XUnmapWindow(GDisplay, W.ID);
  end;
end;

function HandleXError(Display: Pointer; Error: PXErrorEvent): Integer; cdecl;
begin
  // A foreign selection requestor may disappear between requests. Do not let Xlib's default handler exit().
  WlLog(TWlLogLevel.Warning, 'X11 error %d, request %d.%d, resource $%x',
    [Error.ErrorCode, Error.RequestCode, Error.MinorCode, Error.ResourceID]);
  Result := 0;
end;

procedure LoadLayout;
var
  Bytes: TBytes;
  Typ: TXID;
  Format, I: Integer;
begin
  GLayoutDirty := False;
  Bytes := ReadXProperty(GDisplay, GRoot, GResources, Typ, Format);
  GScale := DesktopScale(TEncoding.ASCII.GetString(Bytes));
  GMonitors := GRandR.Monitors(GDisplay, GRoot);
  if Length(GMonitors) = 0 then
    GMonitors := [Rect(0, 0, GScreenWidth, GScreenHeight)];
  for I := 0 to High(GMonitors) do
    GMonitors[I] := LogicalRect(GMonitors[I]);
end;

procedure RefreshLayout;
var
  OldScale: Single;
  Ref: TXWindowRef;
  Form: TCommonCustomForm;
  W: TXWindow;
  R: TRectF;
begin
  OldScale := GScale;
  LoadLayout;
  Screen.UpdateDisplayInformation;
  if OldScale = GScale then
    Exit;
  GImeSpotDirty := True;
  for Ref in WindowSnapshot do
  begin
    W := Ref.Window;
    if not SameWindow(W, Ref.ID) then
      Continue;
    // Keep WM geometry in device pixels when desktop DPI changes.
    R := W.Bounds;
    R.SetLocation(Round(R.Left * OldScale / GScale), Round(R.Top * OldScale / GScale));
    R.Width := Max(1, Logical(W.DeviceWidth));
    R.Height := Max(1, Logical(W.DeviceHeight));
    W.Bounds := R;
    W.Dirty := True;
    if Assigned(W.CreateInfo.BoundsChanged) then
      W.CreateInfo.BoundsChanged(W.CreateInfo.Data, R);
    if not SameWindow(W, Ref.ID) then
      Continue;
    Form := TCommonCustomForm(W.CreateInfo.Data);
    if (Form <> nil) and (Form.Handle <> nil) then
    try
      Form.RecreateResources;
      if SameWindow(W, Ref.ID) then
        TMessageManager.DefaultManager.SendMessage(nil, TScaleChangedMessage.Create(Form));
    except
      Application.HandleException(Form);
    end;
  end;
end;

procedure Connect;
var
  Error, Locale: string;
  Root: TXID;
  X, Y: Integer;
  Border, Depth: Cardinal;
begin
  if GDisplay <> nil then
    Exit;
  LoadXlib;
  IgnoreSigPipe; // match the Wayland backend: a disconnected peer (including portal D-Bus) is not SIGPIPE-fatal
  GDisplay := XOpenDisplay(nil);
  if GDisplay = nil then
    raise Exception.CreateFmt('FireLinux: cannot connect to X11 (DISPLAY="%s")', [GetEnvironmentVariable('DISPLAY')]);
  try
    GScreen := XDefaultScreen(GDisplay);
    GPreviousErrorHandler := XSetErrorHandler(@HandleXError);
    GRoot := XRootWindow(GDisplay, GScreen);
    // Xlib's Screen fields can retain WSLg's initial 640x480 after the desktop grows. Observe root geometry
    // directly and keep it current, otherwise FMX clamps popup placement to obsolete screen/work-area bounds.
    XSelectInput(GDisplay, GRoot, (1 shl 17) or (1 shl 22));
    if (XGetGeometry(GDisplay, GRoot, @Root, @X, @Y, @GScreenWidth, @GScreenHeight, @Border, @Depth) = 0) or
      (GScreenWidth = 0) or (GScreenHeight = 0) then
      raise Exception.Create('FireLinux: cannot read X11 screen geometry');
    GResources := Atom('RESOURCE_MANAGER');
    GDesktopAtom := Atom('_NET_CURRENT_DESKTOP');
    GWorkAreaAtom := Atom('_NET_WORKAREA');
    InitDesktop(GDisplay, GRoot);
    GRandR.Initialize(GDisplay, GRoot);
    GTouch.Initialize(GDisplay);
    LoadLayout;
    GDnd := TXDragDrop.Create(GDisplay, GRoot, XDropHandler);
    GIme := TXInputMethod.Create(GDisplay, ForwardImeKey);
    GWindows := TList<TXWindow>.Create;
    GModal := TList<TXWindow>.Create;
    GTimers := TDictionary<NativeInt, TXTimer>.Create;
    GTransfers := TList<TXTransfer>.Create;
    GWakeFd := eventfd(0, EFD_CLOEXEC or EFD_NONBLOCK);
    if GWakeFd < 0 then
      raise Exception.Create('FireLinux: cannot create X11 wake eventfd');
    GSelectionWindow := XCreateSimpleWindow(GDisplay, GRoot, 0, 0, 1, 1, 0, 0, 0);
    XSelectInput(GDisplay, GSelectionWindow, 1 shl 22);
    if LoadXkbCommon(Error) then
    begin
      GContext := xkb_context_new(0);
      if (GContext <> nil) and XkbComposeAvailable then
      begin
        Locale := GetEnvironmentVariable('LC_ALL');
        if Locale = '' then
          Locale := GetEnvironmentVariable('LC_CTYPE');
        if Locale = '' then
          Locale := GetEnvironmentVariable('LANG');
        if Locale = '' then
          Locale := 'C.UTF-8';
        GComposeTable := xkb_compose_table_new_from_locale(GContext, PAnsiChar(UTF8String(Locale)), 0);
        if GComposeTable <> nil then
          GCompose := xkb_compose_state_new(GComposeTable, 0);
      end;
    end;
    WlLog(TWlLogLevel.Debug, 'backend: X11 (DISPLAY="%s")', [GetEnvironmentVariable('DISPLAY')]);
  except
    Disconnect;
    raise;
  end;
end;

destructor TXWindow.Destroy;
begin
  if GDisplay <> nil then
  begin
    if GC <> nil then
      XFreeGC(GDisplay, GC);
    if ID <> 0 then
      XDestroyWindow(GDisplay, ID);
    if Colormap <> 0 then
      XFreeColormap(GDisplay, Colormap);
  end;
  inherited;
end;

function IsCairoCanvas: Boolean;
var
  C: TClass;
begin
  C := TCanvasManager.DefaultCanvas;
  while C <> nil do
  begin
    if C.ClassName = 'TLinuxCanvas' then
      Exit(True);
    C := C.ClassParent;
  end;
  Result := False;
end;

procedure TXWindow.UpdateShape(const Data: TArray<Cardinal>; Width, Height: Integer);
var
  Rects: TXRectangles;
  Count, X, Y, Start: Integer;
begin
  if not UseShape then
    Exit;
  Count := 0;
  SetLength(Rects, Height);
  for Y := 0 to Height - 1 do
  begin
    X := 0;
    while X < Width do
    begin
      while (X < Width) and (Data[Y * Width + X] shr 24 < 128) do
        Inc(X);
      Start := X;
      while (X < Width) and (Data[Y * Width + X] shr 24 >= 128) do
        Inc(X);
      if Start = X then
        Break;
      if (Count > 0) and (Rects[Count - 1].X = Start) and (Rects[Count - 1].Width = X - Start) and
        (Rects[Count - 1].Y + Rects[Count - 1].Height = Y) then
        Inc(Rects[Count - 1].Height)
      else
      begin
        if Count = Length(Rects) then
          SetLength(Rects, Max(16, Count * 2));
        Rects[Count].X := Start;
        Rects[Count].Y := Y;
        Rects[Count].Width := X - Start;
        Rects[Count].Height := 1;
        Inc(Count);
      end;
    end;
  end;
  SetLength(Rects, Count);
  if (Length(Shape) = Count) and ((Count = 0) or CompareMem(@Shape[0], @Rects[0], Count * SizeOf(TXRectangle))) then
    Exit;
  SetXShape(GDisplay, ID, Rects);
  Shape := Rects;
end;

procedure TXWindow.Paint;
var
  WindowID: TXID;
  Frame: TRasterFrame;
  R: TRectF;
  Context: Pointer;
  Image: PXImage;
  Data: TArray<Cardinal>;
  X, Y: Integer;
  Pixel: Cardinal;
  NativePixel: NativeUInt;

  function Component(Value: Cardinal; Mask: NativeUInt): NativeUInt;
  var
    Shift: Integer;
  begin
    Shift := 0;
    if Mask = 0 then
      Exit(0);
    while (Mask and 1) = 0 do
    begin
      Inc(Shift);
      Mask := Mask shr 1;
    end;
    Result := ((Value * Mask + 127) div 255) shl Shift;
  end;

begin
  if not Visible or not Dirty or Painting or not Assigned(CreateInfo.PaintCallback) then
    Exit;
  Dirty := False;
  WindowID := ID;
  Painting := True;
  try
    Frame := Default(TRasterFrame);
    Frame.Width := DeviceWidth;
    Frame.Height := DeviceHeight;
    Frame.Stride := Frame.Width * 4;
    Frame.Scale := GScale;
    if (PixelWidth <> Frame.Width) or (PixelHeight <> Frame.Height) then
    begin
      Pixels := nil;
      SetLength(Pixels, NativeInt(Frame.Width) * Frame.Height);
      PixelWidth := Frame.Width;
      PixelHeight := Frame.Height;
    end;
    Data := Pixels; // A callback may destroy the window: keep its frame alive until it returns.
    // This backend paints a whole frame. Do not accumulate premultiplied shadows over the preceding frame.
    if Transparent then
      FillChar(Data[0], Length(Data) * SizeOf(Cardinal), 0);
    Frame.Bits := @Data[0];
    R := RectF(0, 0, Bounds.Width, Bounds.Height);
    if not PaintOpenGLForm(Self, CreateInfo, @Frame, R) then
    begin
      if IsCairoCanvas then
      begin
        Context := CreateCairoFrame(Frame.Bits, Frame.Width, Frame.Height, Frame.Stride, Frame.Scale);
        try
          CreateInfo.PaintCallback(CreateInfo.Data, Context, PRectFArray(@R), 1);
          Frame.Drawn := True;
        finally
          DestroyCairoFrame(Context);
        end;
      end
      else
        CreateInfo.PaintCallback(CreateInfo.Data, @Frame, PRectFArray(@R), 1);
    end;
    if not SameWindow(Self, WindowID) or not Frame.Drawn then
      Exit;
    Input.DrawHint(@Frame);
    Image := XCreateImage(GDisplay, Visual, Depth,
      2, 0, nil, Frame.Width, Frame.Height, 32, 0);
    if Image = nil then
      raise Exception.Create('XCreateImage failed');
    try
      Image.Data := malloc(NativeUInt(Image.BytesPerLine) * NativeUInt(Frame.Height));
      if Image.Data = nil then
        raise EOutOfMemory.Create('X11 frame allocation failed');
      if (Image.BitsPerPixel = 32) and (Image.ByteOrder = 0) and
        (Image.RedMask = $FF0000) and (Image.GreenMask = $FF00) and (Image.BlueMask = $FF) then
        for Y := 0 to Frame.Height - 1 do
          Move(Data[Y * Frame.Width], (PByte(Image.Data) + NativeInt(Y) * Image.BytesPerLine)^, Frame.Stride)
      else
        for Y := 0 to Frame.Height - 1 do
          for X := 0 to Frame.Width - 1 do
          begin
            Pixel := Data[Y * Frame.Width + X];
            NativePixel := Component((Pixel shr 16) and 255, Image.RedMask) or
              Component((Pixel shr 8) and 255, Image.GreenMask) or Component(Pixel and 255, Image.BlueMask);
            if HasAlpha then
              NativePixel := NativePixel or (Pixel and $FF000000);
            XPutPixel(Image, X, Y, NativePixel);
          end;
      XPutImage(GDisplay, ID, GC, Image, 0, 0, 0, 0, Frame.Width, Frame.Height);
      UpdateShape(Data, Frame.Width, Frame.Height);
    finally
      XDestroyImage(Image); // Xlib owns the malloc-allocated data, never Delphi's frame.
    end;
  finally
    if SameWindow(Self, WindowID) then
      Painting := False;
  end;
end;

function Modifiers(State: Cardinal): Integer;
begin
  Result := 0;
  if State and 1 <> 0 then
    Result := Result or FMUX_STATE_SHIFT;
  if State and 4 <> 0 then
    Result := Result or FMUX_STATE_CTRL;
  if State and 8 <> 0 then
    Result := Result or FMUX_STATE_ALT;
  if State and 64 <> 0 then
    Result := Result or FMUX_STATE_SUPER;
  if State and 256 <> 0 then
    Result := Result or FMUX_STATE_LEFT;
  if State and 512 <> 0 then
    Result := Result or FMUX_STATE_MIDDLE;
  if State and 1024 <> 0 then
    Result := Result or FMUX_STATE_RIGHT;
end;

procedure SendWM(W: TXWindow; const Message: UTF8String; A, B, C: NativeInt; D: NativeInt = 0; F: NativeInt = 0);
var
  E: TXEvent;
begin
  E := Default(TXEvent);
  E.Client.Header.Kind := 33;
  E.Client.Header.Display := GDisplay;
  E.Client.Header.Window := W.ID;
  E.Client.MessageType := Atom(Message);
  E.Client.Format := 32;
  E.Client.Data[0] := A;
  E.Client.Data[1] := B;
  E.Client.Data[2] := C;
  E.Client.Data[3] := D;
  E.Client.Data[4] := F;
  XSendEvent(GDisplay, GRoot, 0, CRootMask, @E);
end;

function ReadProperty(W, Prop: TXID; out Typ: TXID; out Format: Integer): TBytes;
begin
  Result := ReadXProperty(GDisplay, W, Prop, Typ, Format);
end;

function WMHas(const Name: UTF8String): Boolean;
var
  Bytes: TBytes;
  Typ, Wanted, Value: TXID;
  Format: Integer;
begin
  if not GWMAtomsLoaded then
  begin
    Bytes := ReadProperty(GRoot, Atom('_NET_SUPPORTED'), Typ, Format);
    GWMAtoms := nil;
    if (Typ = 4) and (Format = 32) then
    begin
      SetLength(GWMAtoms, Length(Bytes) div SizeOf(TXID));
      if Length(GWMAtoms) > 0 then
        Move(Bytes[0], GWMAtoms[0], Length(GWMAtoms) * SizeOf(TXID));
    end;
    GWMAtomsLoaded := True;
  end;
  Wanted := Atom(Name);
  for Value in GWMAtoms do
    if Value = Wanted then
      Exit(True);
  Result := False;
end;

function FrameCapabilities: Cardinal;
begin
  // Move/resize and maximize have client-side fallbacks for legacy WMs, including Xming's multiwindow WM.
  Result := FmxwCapMinimize or FmxwCapMaximize;
  if WMHas('_NET_WM_STATE_FULLSCREEN') then
    Result := Result or FmxwCapFullscreen;
  if WMHas('_GTK_SHOW_WINDOW_MENU') then
    Result := Result or FmxwCapWindowMenu;
end;

function ScreenWorkArea(Index: Integer): TRectF;
var
  Bytes, Desktop: TBytes;
  Typ: TXID;
  Format, Desk: Integer;
  Values: PXID;
  R: TRectF;
begin
  Result := TRectF.Create(GMonitors[Index]);
  Desk := 0;
  Desktop := ReadProperty(GRoot, GDesktopAtom, Typ, Format);
  if (Typ = 6) and (Format = 32) and (Length(Desktop) >= SizeOf(TXID)) then
    Desk := Integer(PXID(@Desktop[0])^);
  Bytes := ReadProperty(GRoot, GWorkAreaAtom, Typ, Format);
  if (Typ <> 6) or (Format <> 32) or (Desk < 0) or
    (Desk >= Length(Bytes) div (4 * SizeOf(TXID))) then
    Exit;
  Values := PXID(@Bytes[Desk * 4 * SizeOf(TXID)]);
  R.Left := Integer(Values^);
  Inc(Values);
  R.Top := Integer(Values^);
  Inc(Values);
  R.Right := R.Left + Cardinal(Values^);
  Inc(Values);
  R.Bottom := R.Top + Cardinal(Values^);
  R := TRectF.Create(LogicalRect(R.Round));
  R.Intersect(Result);
  if not R.IsEmpty then
    Result := R;
end;

procedure SendSelectionBytes(Requestor, Prop, Target: TXID; const Bytes: TBytes);
var
  Transfer: TXTransfer;
  Size: NativeUInt;
begin
  if Length(Bytes) <= 65536 then
    XChangeProperty(GDisplay, Requestor, Prop, Target, 8, 0, Pointer(Bytes), Length(Bytes))
  else
  begin
    Transfer.Requestor := Requestor;
    Transfer.Prop := Prop;
    Transfer.Target := Target;
    Transfer.Text := Bytes;
    Transfer.Offset := 0;
    Transfer.Deadline := MonotonicMs + 5000;
    GTransfers.Add(Transfer);
    AddXEventMask(GDisplay, Requestor, 1 shl 22);
    Size := Length(Bytes);
    XChangeProperty(GDisplay, Requestor, Prop, Atom('INCR'), 32, 0, @Size, 1);
  end;
end;

procedure SelectionRequest(const Request: TXSelectionRequest);
var
  E: TXEvent;
  Prop: TXID;
  Targets: TArray<TXID>;
  Bytes: TBytes;
  I: Integer;
begin
  WlLog(TWlLogLevel.Debug, 'X11 selection request: selection %d target %d property %d',
    [Request.Selection, Request.Target, Request.Prop]);
  E := Default(TXEvent);
  E.Selection.Header.Kind := 31;
  E.Selection.Header.Display := GDisplay;
  E.Selection.Header.Window := Request.Requestor;
  E.Selection.Selection := Request.Selection;
  E.Selection.Target := Request.Target;
  E.Selection.Time := Request.Time;
  Prop := Request.Prop;
  if Prop = 0 then
    Prop := Request.Target;
  if Request.Selection = Atom('CLIPBOARD') then
  begin
    if Request.Target = Atom('TARGETS') then
    begin
      SetLength(Targets, Length(GClipboard) + 1);
      Targets[0] := Atom('TARGETS');
      for I := 0 to High(GClipboard) do
        Targets[I + 1] := Atom(UTF8String(GClipboard[I].Mime));
      XChangeProperty(GDisplay, Request.Requestor, Prop, 4, 32, 0, Pointer(Targets), Length(Targets));
      E.Selection.Prop := Prop;
    end
    else
      for I := 0 to High(GClipboard) do
        if Request.Target = Atom(UTF8String(GClipboard[I].Mime)) then
        begin
          SendSelectionBytes(Request.Requestor, Prop, Request.Target, GClipboard[I].Bytes);
          E.Selection.Prop := Prop;
          Break;
        end;
  end
  else if GDnd.SelectionData(Request, Targets, Bytes) then
  begin
    if Length(Targets) > 0 then
      XChangeProperty(GDisplay, Request.Requestor, Prop, 4, 32, 0, Pointer(Targets), Length(Targets))
    else
      SendSelectionBytes(Request.Requestor, Prop, Request.Target, Bytes);
    E.Selection.Prop := Prop;
  end;
  XSendEvent(GDisplay, Request.Requestor, 0, 0, @E);
end;

procedure PropertyChanged(const E: TXPropertyEvent);
var
  I, N, Format: Integer;
  Transfer: TXTransfer;
  Bytes: TBytes;
  Typ: TXID;
begin
  if E.State = 1 then // PropertyDelete acknowledges the previous INCR chunk.
    for I := GTransfers.Count - 1 downto 0 do
    begin
      Transfer := GTransfers[I];
      if (Transfer.Requestor <> E.Header.Window) or (Transfer.Prop <> E.Atom) then
        Continue;
      N := Min(65536, Length(Transfer.Text) - Transfer.Offset);
      XChangeProperty(GDisplay, Transfer.Requestor, Transfer.Prop, Transfer.Target, 8, 0,
        PByte(Transfer.Text) + Transfer.Offset, N);
      if N = 0 then
        GTransfers.Delete(I)
      else
      begin
        Inc(Transfer.Offset, N);
        Transfer.Deadline := MonotonicMs + 5000;
        GTransfers[I] := Transfer;
      end;
    end;
  if GSelectionBusy and GSelectionIncr and (E.State = 0) and
    (E.Header.Window = GReadWindow) and (E.Atom = GSelectionProperty) then
  begin
    Bytes := ReadProperty(GReadWindow, E.Atom, Typ, Format);
    XDeleteProperty(GDisplay, GReadWindow, E.Atom);
    if (Typ = 0) or not (Format in [8, 32]) or
      ((GSelectionType <> 0) and ((Typ <> GSelectionType) or (Format <> GSelectionFormat))) or
      (GSelectionLength + Length(Bytes) > ClipboardMaxBytes) then
    begin
      GSelectionType := 0;
      GSelectionDone := True;
      GSelectionIncr := False;
      Exit;
    end;
    GSelectionType := Typ;
    GSelectionFormat := Format;
    if Length(Bytes) = 0 then
    begin
      SetLength(GSelectionBytes, GSelectionLength);
      GSelectionDone := True;
      GSelectionIncr := False;
    end
    else
    begin
      if GSelectionLength + Length(Bytes) > Length(GSelectionBytes) then
        SetLength(GSelectionBytes, Min(ClipboardMaxBytes,
            Max(GSelectionLength + Length(Bytes), Length(GSelectionBytes) * 2)));
      Move(Bytes[0], GSelectionBytes[GSelectionLength], Length(Bytes));
      Inc(GSelectionLength, Length(Bytes));
    end;
  end;
end;

function XDropHandler(Window: TXID; const Drag: TDragObject; const Point: TPoint; Action: TFmuxDragAction): TFmuxDragOperation;
var
  W: TXWindow;
  Form: TCommonCustomForm;
  ScreenPoint: TPointF;
  Operation: TDragOperation;
begin
  Result := TFmuxDragOperation.None;
  W := FindWindow(Window);
  if (W = nil) or (W.CreateInfo.Data = nil) or not Assigned(W.CreateInfo.Drag) then
    Exit;
  Form := TCommonCustomForm(W.CreateInfo.Data);
  try
    if Action = TFmuxDragAction.Cancel then
    begin
      Form.DragLeave;
      Exit;
    end;
    if not W.Visible or not InputAllowed(W) then
      Exit;
    ScreenPoint := PointF(Point.X / GScale, Point.Y / GScale);
    Operation := TDragOperation.None;
    Form.DragOver(Drag, ScreenPoint, Operation);
    if not SameWindow(W, Window) then
      Exit;
    if (Action = TFmuxDragAction.Drop) and (Operation <> TDragOperation.None) then
      Form.DragDrop(Drag, ScreenPoint);
    Result := TFmuxDragOperation(Operation);
  except
    Application.HandleException(nil);
  end;
end;

procedure XBeginDragDrop(Wnd, Data, Bitmap: Pointer); cdecl;
var
  W: TXWindow;
  Payload: TDragObject;
  ID: TXID;
begin
  W := Wnd;
  if not Alive(W) or not InputAllowed(W) or not GLeftPressed or (GPressWindow <> W) then
    Exit;
  ID := W.ID;
  if GDnd.Dragging then
    Exit;
  GDnd.Cancel;
  if not SameWindow(W, ID) or not GLeftPressed then
    Exit;
  Payload := Default(TDragObject);
  if Data <> nil then // The registered FMX service supplies a TDragObject for this synchronous call.
    Payload := PXDragObject(Data)^;
  try
    if GDnd.BeginDrag(W.ID, GPressTime, XMousePos.Round, Payload) then
      Exit;
  except
    Application.HandleException(nil);
  end;
  RestorePopupGrab;
end;

procedure TXDragService.BeginDragDrop(AForm: TCommonCustomForm; const Data: TDragObject; ABitmap: TBitmap);
var
  Payload: TDragObject;
  Wnd: Pointer;
begin
  if (AForm = nil) or not (AForm.Handle is TLinuxWindowHandle) then
    Exit;
  Wnd := TLinuxWindowHandle(AForm.Handle).Window;
  if not Alive(TXWindow(Wnd)) or not GLeftPressed or (GPressWindow <> Wnd) then
    Exit;
  Payload := Data;
  if Payload.Data.IsEmpty and (Payload.Source is TFmxObject) then
    Payload.Data := TFmxObject(Payload.Source).Data;
  TXDragFormAccess(AForm).SetCaptured(nil);
  XBeginDragDrop(Wnd, @Payload, nil);
end;

function ImeInput(W: TXWindow; out Control: TControl; out TextInput: ITextInput): Boolean;
var
  Focused: IControl;
begin
  Control := nil;
  TextInput := nil;
  if not Alive(W) or (W.CreateInfo.Data = nil) then
    Exit(False);
  Focused := TCommonCustomForm(W.CreateInfo.Data).Focused;
  if (Focused <> nil) and (Focused.GetObject is TControl) then
    Control := TControl(Focused.GetObject);
  Result := (Control <> nil) and Supports(Control, ITextInput, TextInput);
end;

procedure RefreshImeSpot;
var
  W: TXWindow;
  TextInput: ITextInput;
  Control, Parent: TControl;
  CaretOwner: ICaret;
  Flasher: IControl;
  Caret: TCustomCaret;
  Spot: TPointF;
begin
  if not GImeSpotDirty then
    Exit;
  GImeSpotDirty := False;
  W := FindWindow(GIme.Window);
  if not ImeInput(W, Control, TextInput) then
    Exit;
  Spot := TextInput.GetTargetClausePointF;
  if Supports(Control, ICaret, CaretOwner) then
  begin
    Caret := CaretOwner.GetObject;
    if (Caret <> nil) and Supports(Caret.Flasher, IControl, Flasher) then
    begin
      Parent := TControl(Flasher.GetObject).ParentControl;
      if Parent = nil then
        Parent := Control;
      Spot := Parent.LocalToAbsolute(Caret.Pos);
      Spot.Y := Spot.Y + Caret.Size.Height;
    end;
  end;
  if Spot.IsZero then
    Spot := PointF(GImeRect.Left, GImeRect.Bottom);
  GIme.SetSpot(Point(Device(Spot.X), Device(Spot.Y)));
end;

procedure ApplyImeFormat(Data: Pointer; Cursor: Integer; const Attributes: TArray<TMarkedTextAttribute>);
begin
  SetFireLinuxPreeditFormat(TTextService(Data), Cursor, Attributes);
end;

procedure XImeEnterControl(Wnd: Pointer; StartProc, ChangedProc, CommitProc: TFmuxImeCommitProc; Rect: TRect; Data: Pointer); cdecl;
var
  W: TXWindow;
  Control: TControl;
  TextInput: ITextInput;
  Keyboard: IVirtualKeyboardControl;
  ReadOnlyControl: IReadOnly;
  Service: TTextService;
  FormatProc: TXImeFormatProc;
begin
  W := Wnd;
  if not Alive(W) or (Data = nil) then
    Exit;
  GIme.Leave(GIme.Window);
  FormatProc := nil;
  if ImeInput(W, Control, TextInput) then
  begin
    Service := TextInput.GetTextService;
    if ((Service <> nil) and (Service.ImeMode = TImeMode.imDisable)) or
      (Supports(Control, IVirtualKeyboardControl, Keyboard) and Keyboard.IsPassword) or
      (Supports(Control, IReadOnly, ReadOnlyControl) and ReadOnlyControl.ReadOnly) then
      Exit;
    if Pointer(Service) = Data then
      FormatProc := ApplyImeFormat;
  end;
  GImeRect := Rect;
  GIme.Enter(W.ID, StartProc, ChangedProc, CommitProc, Data, Point(Device(Rect.Left), Device(Rect.Bottom)), FormatProc);
  GImeSpotDirty := True;
  RefreshImeSpot;
  RefreshImeFocus;
end;

procedure XImeExitControl(Wnd: Pointer); cdecl;
begin
  if Alive(TXWindow(Wnd)) then
    GIme.Leave(TXWindow(Wnd).ID);
end;

procedure XImeSetCaretPos(Value: TPoint); cdecl;
begin
  // Value is a text coordinate. FMX updates the caret before the next event-loop cycle.
  if (GIme <> nil) and (GIme.Window <> 0) then
    GImeSpotDirty := True;
end;

procedure Dispatch(var E: TXEvent; ForwardedSym: TXID = 0);
var
  WindowID: TXID;
  W, Changed: TXWindow;
  Info: TFmuxCreateStruct;
  R: TRectF;
  Child, Sym, Typ: TXID;
  X, Y, State, N, Format, Modifier: Integer;
  NewState: TFmuxWindowState;
  MaximizedH, MaximizedV, Hidden, ImeCommit, ImeLookup: Boolean;
  StateAtom: TXID;
  Kind: TFmuxMotionKind;
  Buffer: array[0..127] of AnsiChar;
  Text: string;
  C: Char;
  Key: Word;
  Codepoint: Cardinal;
  Bytes: TBytes;
  PointerPos: TPointF;
begin
  if ((E.Any.Kind <> 33) or (FindWindow(E.Any.Window) <> nil)) and GDnd.HandleEvent(E) then
    Exit;
  case E.Any.Kind of
    21:
      for Changed in GWindows.ToArray do
        if (Changed.ID = E.Reparent.Window) or HasAncestor(Changed, E.Reparent.Window) then
          WatchAncestors(Changed);
    22:
      begin
        if E.Configure.Window = GRoot then
        begin
          GScreenWidth := Max(1, E.Configure.Width);
          GScreenHeight := Max(1, E.Configure.Height);
          GLayoutDirty := True;
          WlLog(TWlLogLevel.Debug, 'X11 screen: %dx%d', [GScreenWidth, GScreenHeight]);
          Exit;
        end;
        for Changed in GWindows do
          if HasAncestor(Changed, E.Configure.Window) then
          begin
            Changed.OriginDirty := True;
            GOriginsDirty := True;
          end;
      end;
    28:
      begin
        PropertyChanged(E.Prop);
        if E.Any.Window = GRoot then
        begin
          if (E.Prop.Atom = GResources) or (E.Prop.Atom = GDesktopAtom) or (E.Prop.Atom = GWorkAreaAtom) then
            GLayoutDirty := True
          else if E.Prop.Atom = Atom('_NET_SUPPORTED') then
            GWMAtomsLoaded := False;
        end;
      end;
    29: // SelectionClear
      begin
        if (E.Any.Window = GSelectionWindow) and (E.Selection.Selection = Atom('CLIPBOARD')) and
          (XGetSelectionOwner(GDisplay, Atom('CLIPBOARD')) <> GSelectionWindow) then
          GClipboard := nil;
        Exit;
      end;
    30:
      begin
        SelectionRequest(E.Request);
        Exit
      end;
    31:
      begin
        if GSelectionBusy and (E.Selection.Header.Window = GReadWindow) and
          (E.Selection.Selection = Atom('CLIPBOARD')) and (E.Selection.Target = GSelectionTarget) and
          ((E.Selection.Prop = 0) or (E.Selection.Prop = GSelectionProperty)) then
        begin
          GSelectionDone := True;
          if E.Selection.Prop <> 0 then
          begin
            Bytes := ReadProperty(GReadWindow, E.Selection.Prop, Typ, Format);
            if Typ = Atom('INCR') then
            begin
              if (Format = 32) and (Length(Bytes) = SizeOf(TXID)) and
                (PNativeUInt(Bytes)^ <= ClipboardMaxBytes) then
              begin
                GSelectionDone := False;
                GSelectionIncr := True;
              end;
            end
            else if (Length(Bytes) <= ClipboardMaxBytes) and (Format in [8, 32]) then
            begin
              GSelectionType := Typ;
              GSelectionFormat := Format;
              GSelectionBytes := Bytes;
            end;
            XDeleteProperty(GDisplay, GReadWindow, E.Selection.Prop);
          end;
        end;
        Exit;
      end;
    34:
      begin
        XRefreshKeyboardMapping(@E);
        Exit
      end;
  end;
  W := FindWindow(E.Any.Window);
  if W = nil then
    Exit;
  if (E.Any.Kind in [2, 3, 4, 5, 6, 8]) and not W.Visible then
    Exit;
  WindowID := W.ID;
  // Input carries both root and client coordinates. Refresh before FMX hit-tests or positions a popup from
  // this event, including when a native frame move has not yet been drained from our event queue.
  if (E.Any.Kind in [2, 3, 4, 5, 6]) and (E.Key.SameScreen <> 0) then
  begin
    SetClientOrigin(W, E.Key.RootX - E.Key.X, E.Key.RootY - E.Key.Y);
    if not SameWindow(W, WindowID) then
      Exit;
  end;
  // FMX keeps the originating control's keyboard handling on its owner (e.g. ComboBox toggles its list on
  // Return). Use the same callback whether the WM focuses that owner or the override-redirect popup itself.
  if (E.Any.Kind in [2, 3]) and W.CreateInfo.Popup and Alive(ActivationWindow(W)) then
    W := ActivationWindow(W);
  WindowID := W.ID;
  if E.Any.Kind in [2, 4, 5, 8] then
    W.Input.Leave;
  if (E.Any.Kind = 4) and (E.Key.KeyCode = 1) then
  begin
    GLeftPressed := True;
    GPressWindow := W;
    GPressPoint := PointF(E.Key.RootX / GScale, E.Key.RootY / GScale);
    GPressTime := E.Key.Time;
  end;
  if (E.Any.Kind = 5) and (E.Key.KeyCode = 1) then
    GLeftPressed := False;
  if (E.Any.Kind = 6) and (E.Key.State and 256 = 0) then
  begin
    GLeftPressed := False;
    EndFrameDrag;
  end;
  if GDnd.HandlePointer(E) or HandleFrameDrag(E) then
    Exit;
  if not SameWindow(W, WindowID) then
    Exit;
  Info := W.CreateInfo;
  case E.Any.Kind of
    12:
      W.Dirty := True; // Expose
      19:
      begin
        W.Visible := True;
        W.Dirty := True;
        if Ord(W.State) = 1 then
        begin
          if W.ManualMaximized then
            W.State := TFmuxWindowState(2)
          else
            W.State := TFmuxWindowState(0);
          if Assigned(Info.StateChanged) then
            Info.StateChanged(Info.Data, W.State);
          if SameWindow(W, WindowID) then
            W.NotifyFrame;
        end;
      end;
    18:
      begin
        W.Visible := False;
        W.Input.Cancel;
      end;
    28:
      if E.Prop.Atom = Atom('_NET_WM_STATE') then
      begin
        Bytes := ReadProperty(W.ID, E.Prop.Atom, Typ, Format);
        if (Typ <> 4) or (Format <> 32) then
          Exit;
        MaximizedH := False;
        MaximizedV := False;
        Hidden := False;
        W.FullScreen := False;
        for N := 0 to Length(Bytes) div SizeOf(TXID) - 1 do
        begin
          StateAtom := PXID(@Bytes[N * SizeOf(TXID)])^;
          if StateAtom = Atom('_NET_WM_STATE_FULLSCREEN') then
            W.FullScreen := True;
          if StateAtom = Atom('_NET_WM_STATE_MAXIMIZED_HORZ') then
            MaximizedH := True;
          if StateAtom = Atom('_NET_WM_STATE_MAXIMIZED_VERT') then
            MaximizedV := True;
          if StateAtom = Atom('_NET_WM_STATE_HIDDEN') then
            Hidden := True;
        end;
        NewState := TFmuxWindowState(0);
        if Hidden then
          NewState := TFmuxWindowState(1)
        else if (MaximizedH and MaximizedV) or W.ManualMaximized then
          NewState := TFmuxWindowState(2);
        if W.State <> NewState then
        begin
          W.State := NewState;
          if Assigned(Info.StateChanged) then
            Info.StateChanged(Info.Data, NewState);
        end;
        if SameWindow(W, WindowID) then
          W.NotifyFrame;
      end
      else if E.Prop.Atom = Atom('WM_STATE') then
      begin
        Bytes := ReadProperty(W.ID, E.Prop.Atom, Typ, Format);
        if (Format <> 32) or (Length(Bytes) < SizeOf(TXID)) then
          Exit;
        NewState := W.State;
        if PXID(@Bytes[0])^ = 3 then
          NewState := TFmuxWindowState(1)
        else if (PXID(@Bytes[0])^ = 1) and (Ord(W.State) = 1) then
          if W.ManualMaximized then
            NewState := TFmuxWindowState(2)
          else
            NewState := TFmuxWindowState(0);
        if W.State <> NewState then
        begin
          W.State := NewState;
          if Assigned(Info.StateChanged) then
            Info.StateChanged(Info.Data, NewState);
          if SameWindow(W, WindowID) then
            W.NotifyFrame;
        end;
      end;
    22:
      begin
        // Synthetic ICCCM events already contain root coordinates. Do not subtract a queried tree position:
        // a round-trip can observe a *later* move than this queued event and invent a permanent false offset.
        if E.Any.SendEvent <> 0 then
        begin
          X := E.Configure.X;
          Y := E.Configure.Y;
        end
        else
          XTranslateCoordinates(GDisplay, W.ID, GRoot, 0, 0, @X, @Y, @Child);
        W.OriginDirty := False;
        WlLog(TWlLogLevel.Trace, 'X11 configure $%x: synthetic %d root %d,%d',
          [W.ID, E.Any.SendEvent, X, Y]);
        if (W.DeviceWidth <> E.Configure.Width) or (W.DeviceHeight <> E.Configure.Height) then
          W.Dirty := True;
        W.DeviceWidth := Max(1, E.Configure.Width);
        W.DeviceHeight := Max(1, E.Configure.Height);
        X := Logical(X);
        Y := Logical(Y);
        R := RectF(X, Y, X + Max(1, Logical(W.DeviceWidth)), Y + Max(1, Logical(W.DeviceHeight)));
        if R <> W.Bounds then
        begin
          W.Bounds := R;
          W.Dirty := True;
          if WindowID = GIme.Window then
            GImeSpotDirty := True;
          if Assigned(Info.BoundsChanged) then
            Info.BoundsChanged(Info.Data, R);
        end;
      end;
    9, 10:
      begin
        WlLog(TWlLogLevel.Trace, 'X11 focus: window $%x popup %s event %d mode %d detail %d',
          [W.ID, BoolToStr(W.CreateInfo.Popup, True), E.Any.Kind, E.Focus.Mode, E.Focus.Detail]);
        if E.Focus.Mode in [1, 2] then
          Exit; // temporary focus changes during a grab
        // Legacy Windows-backed WMs can restore native focus without publishing WM_STATE or remapping X.
        if (E.Any.Kind = 9) and (Ord(W.State) = 1) then
        begin
          if W.ManualMaximized then
            W.State := TFmuxWindowState(2)
          else
            W.State := TFmuxWindowState(0);
          if Assigned(Info.StateChanged) then
            Info.StateChanged(Info.Data, W.State);
          if SameWindow(W, WindowID) then
            W.NotifyFrame;
        end;
        GFocusDirty := True;
      end;
    33:
      if (E.Client.MessageType = Atom('WM_PROTOCOLS')) and
        (TXID(E.Client.Data[0]) = Atom('WM_DELETE_WINDOW')) and InputAllowed(W) and Assigned(Info.Close) then
        Info.Close(Info.Data);
    2, 3:
      if InputAllowed(W) and Assigned(Info.Key) then
      begin
        Sym := ForwardedSym;
        if ForwardedSym = 0 then
        begin
          if E.Key.KeyCode <> 0 then
            XLookupString(@E.Key, @Buffer[0], Length(Buffer), @Sym, nil);
          if GIme.HandleIBusKey(E.Key, Sym) then
          begin
            GImeSpotDirty := True;
            Exit;
          end;
        end;
        Text := '';
        ImeLookup := (ForwardedSym = 0) and (E.Any.Kind = 2) and (GIme.Window = WindowID) and
          GIme.Lookup(E, Sym, Text, ImeCommit);
        if not SameWindow(W, WindowID) then
          Exit;
        if ImeLookup and ImeCommit then
        begin
          GIme.CommitText(Text);
          Exit;
        end;
        if (E.Key.KeyCode = 0) or (ImeLookup and (Sym = 0)) then
          Exit;
        Key := KeyToVirtualKey(Sym, E.Key.KeyCode - 8);
        if (E.Any.Kind = 2) and not ImeLookup then
        begin
          Codepoint := 0;
          if Assigned(xkb_keysym_to_utf32) then
            Codepoint := xkb_keysym_to_utf32(Sym)
          else if Sym < 256 then
            Codepoint := Sym;
          if GCompose <> nil then
          begin
            xkb_compose_state_feed(GCompose, Sym);
            case xkb_compose_state_get_status(GCompose) of
              XKB_COMPOSE_COMPOSING:
                Codepoint := 0;
              XKB_COMPOSE_COMPOSED:
                begin
                  N := xkb_compose_state_get_utf8(GCompose, @Buffer[0], Length(Buffer));
                  if (N > 0) and (N < Length(Buffer)) then
                    Text := UTF8ToString(PAnsiChar(@Buffer[0]));
                  Codepoint := 0;
                  xkb_compose_state_reset(GCompose);
                end;
              XKB_COMPOSE_CANCELLED:
                begin
                  Codepoint := 0;
                  xkb_compose_state_reset(GCompose)
                end;
            end;
          end;
          if (Codepoint >= 32) and (Codepoint <> 127) and (Codepoint <= $10FFFF) then
            if Codepoint <= $FFFF then
              Text := Char(Codepoint)
            else
              Text := Char($D800 + ((Codepoint - $10000) shr 10)) + Char($DC00 + ((Codepoint - $10000) and $3FF));
        end;
        if (Text <> '') and ((Text[1] < #32) or (Text[1] = #127) or (E.Key.State and (4 or 8) <> 0)) then
          Text := '';
        State := Modifiers(E.Key.State);
        Modifier := 0;
        case Key of
          vkShift:
            Modifier := FMUX_STATE_SHIFT;
          vkControl:
            Modifier := FMUX_STATE_CTRL;
          vkMenu:
            Modifier := FMUX_STATE_ALT;
          vkLWin, vkRWin:
            Modifier := FMUX_STATE_SUPER;
        end;
        if E.Any.Kind = 2 then
          State := State or Modifier
        else
          State := State and not Modifier;
        GInputState := State;
        if Text = '' then
          Info.Key(Info.Data, TFmuxKeyKind(E.Any.Kind - 2), Key, #0, State)
        else
          for C in Text do
          begin
            if not SameWindow(W, WindowID) then
              Break;
            Info.Key(Info.Data, TFmuxKeyKind.Down, Key, C, State);
            Key := 0;
          end;
      end;
    4, 5, 6:
      if InputAllowed(W) and Assigned(Info.Motion) then
      begin
        PointerPos := W.Bounds.TopLeft + PointF(E.Key.X / GScale, E.Key.Y / GScale);
        if (E.Any.Kind = 4) and Alive(GPopup) and
          not GPopup.Bounds.Contains(PointerPos) then
        begin
          Info := GPopup.CreateInfo;
          if Assigned(Info.Close) then
            Info.Close(Info.Data);
          Exit;
        end;
        State := Modifiers(E.Key.State);
        GInputState := State;
        Kind := TFmuxMotionKind.Move;
        if E.Any.Kind <> 6 then
        begin
          if E.Key.KeyCode in [4, 5, 6, 7] then
          begin
            if E.Any.Kind = 4 then
              Info.Motion(Info.Data, TFmuxMotionKind.Scroll, 0, IfThen(E.Key.KeyCode in [4, 6], 120, -120), State);
            Exit;
          end;
          case E.Key.KeyCode of
            1:
              State := State or FMUX_STATE_LEFT;
            2:
              State := State or FMUX_STATE_MIDDLE;
            3:
              State := State or FMUX_STATE_RIGHT;
          end;
          if E.Any.Kind = 4 then
          begin
            Kind := TFmuxMotionKind.Down;
            if (GLastClickWindow = W.ID) and (GLastClickButton = E.Key.KeyCode) and
              (E.Key.Time - GLastClickTime < 400) and
              (Abs(PointerPos.X - GLastClickPos.X) <= 4) and (Abs(PointerPos.Y - GLastClickPos.Y) <= 4) then
            begin
              State := State or FMUX_STATE_DOUBLE;
              GLastClickWindow := 0;
            end
            else
            begin
              GLastClickWindow := W.ID;
              GLastClickButton := E.Key.KeyCode;
              GLastClickTime := E.Key.Time;
              GLastClickPos := PointerPos.Round;
            end;
          end
          else
            Kind := TFmuxMotionKind.Up;
        end;
        if (E.Any.Kind = 6) and (E.Key.State and $1F00 = 0) then
          W.Input.Hover(PointerPos - W.Bounds.TopLeft);
        Info.Motion(Info.Data, Kind, PointerPos.X, PointerPos.Y, State);
      end;
    8:
      if InputAllowed(W) and (Info.Data <> nil) then
        TCommonCustomForm(Info.Data).MouseLeave;
  end;
end;

procedure ForwardImeKey(Window, Sym: TXID; Code, State: Cardinal);
var
  E: TXEvent;
begin
  if Sym = 0 then
    Exit;
  E := Default(TXEvent);
  E.Any.Kind := 2;
  if State and (Cardinal(1) shl 30) <> 0 then
    E.Any.Kind := 3;
  E.Any.Window := Window;
  E.Key.KeyCode := Code + 8;
  E.Key.State := State and $FF;
  Dispatch(E, Sym);
end;

procedure DispatchTouch(const Contact: TXContact);
var
  W: TXWindow;
begin
  W := FindWindow(Contact.Window);
  if (W = nil) or not W.Visible then
    Exit;
  if not InputAllowed(W) then
    W.Input.Cancel
  else
    W.Input.Contact(TFmuxTouchKind(Contact.Phase), Contact.Seq,
      PointF(Contact.Position.X / GScale, Contact.Position.Y / GScale));
end;

function ProcessEvents(Timeout: Integer): Boolean;
var
  Contact: TXContact;
  Fds: array[0..2] of TPollFd;
  E: TXEvent;
  Value: UInt64;
  Proc: TFmuxWakeMainThreadProc;
  ID: NativeInt;
  Timer: TXTimer;
  Now: Int64;
  W: TXWindow;
  Ref: TXWindowRef;
  Budget, I: Integer;
begin
  Connect;
  Result := False;
  Now := MonotonicMs;
  for Timer in GTimers.Values do
    Timeout := Min(Timeout, Integer(EnsureRange(Timer.Due - Now, Int64(0), Int64(MaxInt))));
  for W in GWindows do
    if W.Visible and W.Dirty then
      Timeout := 0;
  if (XPending(GDisplay) > 0) or GIme.IBusPending then
    Timeout := 0;
  Fds[0].fd := XConnectionNumber(GDisplay);
  Fds[0].events := POLLIN;
  Fds[0].revents := 0;
  Fds[1].fd := GWakeFd;
  Fds[1].events := POLLIN;
  Fds[1].revents := 0;
  Fds[2].fd := GIme.IBusFd;
  Fds[2].events := POLLIN;
  Fds[2].revents := 0;
  XFlush(GDisplay);
  poll(@Fds[0], Length(Fds), Timeout);
  if Fds[0].revents and (POLLERR or POLLHUP or POLLNVAL) <> 0 then
    raise Exception.Create('FireLinux: X11 connection lost');
  if Fds[1].revents and POLLIN <> 0 then
  begin
    __read(GWakeFd, @Value, SizeOf(Value));
    Proc := GWakeProc;
    if Assigned(Proc) then
      Proc();
    Result := True;
  end;
  // Bound each batch so a busy server cannot starve timers or FMX's idle processing.
  Budget := 256;
  while (Budget > 0) and (XPending(GDisplay) > 0) do
  begin
    XNextEvent(GDisplay, @E);
    // Fetch cookies before another XNextEvent (including a nested FMX loop) can expire them.
    if GTouch.Read(GDisplay, E, Contact) then
    begin
      RefreshOrigins;
      RefreshFocus;
      DispatchTouch(Contact);
      Dec(Budget);
      Result := True;
      Continue;
    end;
    if E.Any.Kind in [2, 3, 4, 5, 6] then
    begin
      RefreshOrigins;
      RefreshFocus;
    end;
    if GRandR.Changed(E.Any.Kind) then
      GLayoutDirty := True
    else if (E.Any.Kind = 2) and GDnd.HandlePointer(E) then
    begin
      GLeftPressed := False;
      GPressWindow := nil;
    end
    else if not GIme.Filter(E) then
      Dispatch(E);
    Dec(Budget);
    Result := True;
  end;
  if GLayoutDirty then
    RefreshLayout;
  RefreshOrigins;
  RefreshFocus;
  if (GIme.IBusPending or (Fds[2].revents <> 0)) and GIme.PumpIBus then
  begin
    GImeSpotDirty := True;
    Result := True;
  end;
  RefreshImeSpot;
  Now := MonotonicMs;
  GDnd.Tick(Now);
  for I := GTransfers.Count - 1 downto 0 do
    if GTransfers[I].Deadline <= Now then
      GTransfers.Delete(I);
  for ID in GTimers.Keys.ToArray do
    if GTimers.TryGetValue(ID, Timer) and (Timer.Due <= Now) then
    begin
      Timer.Due := Now + Timer.Interval;
      GTimers[ID] := Timer;
      Timer.Proc(Timer.Data, Timer.Code);
      Result := True;
    end;
  for Ref in WindowSnapshot do
  begin
    W := Ref.Window;
    if SameWindow(W, Ref.ID) and W.Visible and W.Dirty and not W.Painting then
    begin
      W.Paint;
      Result := True;
    end;
  end;
  XFlush(GDisplay);
end;

procedure XInit(Flags: Integer); cdecl;
begin
  Connect;
  if not TPlatformServices.Current.SupportsPlatformService(IFMXSystemFontService) then
    TPlatformServices.Current.AddPlatformService(IFMXSystemFontService, TSystemFontService.Create);
  if not TPlatformServices.Current.SupportsPlatformService(IFireLinuxWindowFrame) then
    TPlatformServices.Current.AddPlatformService(IFireLinuxWindowFrame, TXFrameService.Create);
end;

procedure XRun(Idle: TFmuxIdleProc); cdecl;
begin
  GIdle := Idle;
  while not GQuit do
  begin
    ProcessEvents(0);
    if Assigned(GIdle) then
      GIdle();
    if not GQuit then
      ProcessEvents(10);
  end;
end;

procedure XTerminate; cdecl;
begin
  GQuit := True;
end;

function XHandleMessage: Boolean; cdecl;
begin
  Result := ProcessEvents(0);
end;

procedure XWakeMainThread(Proc: TFmuxWakeMainThreadProc); cdecl;
var
  Value: UInt64;
begin
  // No Xlib calls from worker threads. eventfd wakes the main-thread event pump.
  GWakeProc := Proc;
  Value := 1;
  if GWakeFd >= 0 then
    __write(GWakeFd, @Value, SizeOf(Value));
end;

function XCreateTimer(Interval: Integer; Proc: TFmuxTimerProc; Data, Code: Pointer): NativeInt; cdecl;
var
  Timer: TXTimer;
begin
  Connect;
  if not Assigned(Proc) then
    Exit(0);
  Inc(GNextTimer);
  Result := GNextTimer;
  Timer.Interval := Max(1, Interval);
  Timer.Due := MonotonicMs + Timer.Interval;
  Timer.Proc := Proc;
  Timer.Data := Data;
  Timer.Code := Code;
  GTimers.Add(Result, Timer);
end;

function XDestroyTimer(Timer: NativeInt): Boolean; cdecl;
begin
  Result := (GTimers <> nil) and GTimers.ContainsKey(Timer);
  if Result then
    GTimers.Remove(Timer);
end;

function XIsWayland: Boolean; cdecl;
begin
  Result := False;
end;

procedure XSetTitle(Wnd: Pointer; Title: PChar); cdecl;
var
  Text: UTF8String;
begin
  if not Alive(Wnd) then
    Exit;
  Text := UTF8String(string(Title));
  XStoreName(GDisplay, TXWindow(Wnd).ID, PAnsiChar(Text));
  XChangeProperty(GDisplay, TXWindow(Wnd).ID, Atom('_NET_WM_NAME'), Atom('UTF8_STRING'), 8, 0,
    PAnsiChar(Text), Length(Text));
end;

function IconPixel(Color: TAlphaColor): TXID;
var
  Alpha: Cardinal;
  Channels: TAlphaColorRec;
begin
  Channels := TAlphaColorRec(Color);
  Alpha := Channels.A;
  if Alpha = 0 then
    Exit(0);
  if Alpha = 255 then
    Exit(Color);
  Channels.R := Min(255, (Cardinal(Channels.R) * 255 + Alpha div 2) div Alpha);
  Channels.G := Min(255, (Cardinal(Channels.G) * 255 + Alpha div 2) div Alpha);
  Channels.B := Min(255, (Cardinal(Channels.B) * 255 + Alpha div 2) div Alpha);
  Result := TAlphaColor(Channels);
end;

procedure XSetWindowIcon(Wnd, Data: Pointer; Size: Integer); cdecl;
const
  MaxIconSize = 256;
var
  W: TXWindow;
  ID, Prop: TXID;
  Stream: TMemoryStream;
  Source, Scaled, Bitmap: TBitmap;
  Map: TBitmapData;
  Pixels: TArray<TXID>;
  Scale: Single;
  X, Y, Width, Height, Offset, Count, Mode, MaxCount: Integer;
begin
  W := Wnd;
  if not Alive(W) then
    Exit;
  ID := W.ID;
  Prop := Atom('_NET_WM_ICON');
  if (Data = nil) or (Size <= 0) then
  begin
    XDeleteProperty(GDisplay, ID, Prop);
    Exit;
  end;
  Stream := TMemoryStream.Create;
  Source := nil;
  Scaled := nil;
  try
    try
      Source := TBitmap.Create;
      Stream.WriteBuffer(Data^, Size);
      Stream.Position := 0;
      Source.LoadFromStream(Stream);
      if Source.IsEmpty then
        Exit;
      Bitmap := Source;
      Width := Source.Width;
      Height := Source.Height;
      if Max(Width, Height) > MaxIconSize then
      begin
        Scale := MaxIconSize / Max(Width, Height);
        Width := Max(1, Round(Width * Scale));
        Height := Max(1, Round(Height * Scale));
        Scaled := TBitmap.Create(Width, Height);
        Scaled.Clear(0);
        if not Scaled.Canvas.BeginScene then
          Exit;
        try
          Scaled.Canvas.DrawBitmap(Source, RectF(0, 0, Source.Width, Source.Height),
            RectF(0, 0, Width, Height), 1);
        finally
          Scaled.Canvas.EndScene;
        end;
        Bitmap := Scaled;
      end;
      if not Bitmap.Map(TMapAccess.Read, Map) then
        Exit;
      try
        // Xlib format 32 consumes native longs, and EWMH expects straight ARGB pixels.
        SetLength(Pixels, 2 + Width * Height);
        Pixels[0] := Width;
        Pixels[1] := Height;
        for Y := 0 to Height - 1 do
          for X := 0 to Width - 1 do
            Pixels[2 + Y * Width + X] := IconPixel(Map.GetPixel(X, Y));
      finally
        Bitmap.Unmap(Map);
      end;
      if not SameWindow(W, ID) then
        Exit;
      Offset := 0;
      Mode := 0; // PropModeReplace
      MaxCount := Max(1, XMaxRequestSize(GDisplay) - 6);
      while Offset < Length(Pixels) do
      begin
        Count := Min(Length(Pixels) - Offset, MaxCount);
        XChangeProperty(GDisplay, ID, Prop, 6, 32, Mode, @Pixels[Offset], Count); // XA_CARDINAL
        Inc(Offset, Count);
        Mode := 2; // PropModeAppend
      end;
    except
      on E: Exception do
        WlLogOnce('x11-window-icon', 'cannot decode window icon: ' + E.Message);
    end;
  finally
    Scaled.Free;
    Source.Free;
    Stream.Free;
  end;
end;

function XCreateWindow(var Info: TFmuxCreateStruct): Pointer; cdecl;
var
  W: TXWindow;
  Protocol: TXID;
  Attr: TXSetWindowAttributes;
  Hints: array[0..4] of NativeUInt;
  Name: UTF8String;
  Mask: NativeUInt;
  AlphaVisual: Pointer;
begin
  Connect;
  // TPlatformLinux registers its default service after FmuxInit.
  if not GDragServiceRegistered then
  begin
    TPlatformServices.Current.RemovePlatformService(IFMXDragDropService);
    TPlatformServices.Current.AddPlatformService(IFMXDragDropService, TXDragService.Create);
    GDragServiceRegistered := True;
  end;
  W := TXWindow.Create;
  try
    W.CreateInfo := Info;
    W.CreateInfo.Title := nil;
    W.Decorated := not Info.Popup and (Info.BorderStyle <> TFmuxBorderStyle.None);
    W.Transparent := Info.Transparent or Info.Popup;
    W.Visual := XDefaultVisual(GDisplay, GScreen);
    W.Depth := XDefaultDepth(GDisplay, GScreen);
    if W.Transparent then
    begin
      if XGetSelectionOwner(GDisplay, Atom(UTF8String('_NET_WM_CM_S' + GScreen.ToString))) <> 0 then
      begin
        AlphaVisual := FindARGBVisual(GDisplay, GScreen);
        if AlphaVisual <> nil then
        begin
          W.Visual := AlphaVisual;
          W.Depth := 32;
          W.Colormap := XCreateColormap(GDisplay, GRoot, W.Visual, 0);
          if W.Colormap = 0 then
            raise Exception.Create('XCreateColormap failed');
          W.HasAlpha := True;
        end;
      end;
      W.UseShape := not W.HasAlpha and HasXShape(GDisplay);
    end;
    W.Bounds := RectF(Round(Info.X), Round(Info.Y), Round(Info.X) + Max(1, Round(Info.Width)),
      Round(Info.Y) + Max(1, Round(Info.Height)));
    WlLog(TWlLogLevel.Trace, 'X11 create: popup %s at %.0f,%.0f %.0fx%.0f',
      [BoolToStr(Info.Popup, True), W.Bounds.Left, W.Bounds.Top, W.Bounds.Width, W.Bounds.Height]);
    // The WM observes override_redirect in CreateNotify. Changing it after XCreateSimpleWindow is too late
    // for Weston/WSLg: it caches a managed toplevel role and can place the popup at an unrelated screen position.
    Attr := Default(TXSetWindowAttributes);
    Attr.OverrideRedirect := Ord(Info.Popup);
    Attr.EventMask := CEventMask;
    Mask := (1 shl 1) or (1 shl 3) or (1 shl 9) or (1 shl 11); // background/border pixel, override, events
    if W.Colormap <> 0 then
    begin
      Attr.Colormap := W.Colormap;
      Mask := Mask or (1 shl 13);
    end;
    W.DeviceWidth := Device(W.Bounds.Width);
    W.DeviceHeight := Device(W.Bounds.Height);
    W.ID := XCreateWindowNative(GDisplay, GRoot, Device(W.Bounds.Left), Device(W.Bounds.Top),
      W.DeviceWidth, W.DeviceHeight, 0, W.Depth, 1, W.Visual, Mask, @Attr);
    if W.ID = 0 then
      raise Exception.Create('XCreateWindow failed');
    W.GC := XCreateGC(GDisplay, W.ID, 0, nil);
    if W.GC = nil then
      raise Exception.Create('XCreateGC failed');
    if W.UseShape then
      SetXShape(GDisplay, W.ID, nil); // no opaque flash before the first transparent frame
    if W.Transparent then
      WlLog(TWlLogLevel.Debug, 'X11 transparency: depth %d, alpha %s, shape %s',
        [W.Depth, BoolToStr(W.HasAlpha, True), BoolToStr(W.UseShape, True)]);
    if Info.Popup then
    begin
      Protocol := Atom('_NET_WM_WINDOW_TYPE_POPUP_MENU');
      XChangeProperty(GDisplay, W.ID, Atom('_NET_WM_WINDOW_TYPE'), 4, 32, 0, @Protocol, 1);
    end;
    if Info.Popup or (Info.BorderStyle = TFmuxBorderStyle.None) then
    begin
      FillChar(Hints, SizeOf(Hints), 0);
      Hints[0] := 2; // MWM_HINTS_DECORATIONS
      XChangeProperty(GDisplay, W.ID, Atom('_MOTIF_WM_HINTS'), Atom('_MOTIF_WM_HINTS'), 32, 0, @Hints[0], 5);
    end;
    Protocol := Atom('WM_DELETE_WINDOW');
    XSetWMProtocols(GDisplay, W.ID, @Protocol, 1);
    Name := UTF8String(ChangeFileExt(ExtractFileName(ParamStr(0)), ''));
    Name := Name + #0 + Name + #0;
    XChangeProperty(GDisplay, W.ID, Atom('WM_CLASS'), 31, 8, 0, PAnsiChar(Name), Length(Name));
    if GCursor <> 0 then
      XDefineCursor(GDisplay, W.ID, GCursor);
    GWindows.Add(W);
    W.Input := AttachInput(W, Info);
    GTouch.SelectWindow(GDisplay, W.ID);
    if not Info.Popup and Assigned(Info.Drag) then
      GDnd.Advertise(W.ID);
    XSetTitle(W, Info.Title);
    Result := W;
  except
    if Alive(W) then
      XDestroyWindowFmux(W)
    else
      W.Free;
    raise;
  end;
end;

procedure XDestroyWindowFmux(Wnd: Pointer); cdecl;
var
  W, Child: TXWindow;
  I: Integer;
begin
  W := Wnd;
  if not Alive(W) then
    Exit;
  if W.Input <> nil then
    W.Input.Detach;
  GWindows.Remove(W); // detach before releasing listener interfaces, which can call platform services
  GDnd.WindowGone(W.ID);
  GIme.Leave(W.ID);
  HideOwnedPopups(W);
  if GMain = W then
    GMain := nil;
  if GFocus = W then
    GFocus := nil;
  if GActive = W then
    GActive := nil;
  W.FrameListener := nil;
  W.FrameHandle := nil;
  if GPressWindow = W then
  begin
    GPressWindow := nil;
    GLeftPressed := False;
  end;
  if GFrameDrag.Window = W then
    EndFrameDrag(False);
  if GPopup = W then
    GPopup := nil;
  UngrabPointer(W);
  for Child in GWindows do
    if Child.Parent = W then
      Child.Parent := nil;
  for I := 0 to GModal.Count - 1 do
    if GModal[I] = W then
      GModal[I] := nil;
  W.Free;
  RestorePopupGrab;
end;

procedure XSetMainWindow(Wnd: Pointer); cdecl;
begin
  GMain := Wnd;
end;

procedure XShowWindow(Wnd: Pointer; Show: Boolean); cdecl;
var
  W, Parent: TXWindow;
  WindowID: TXID;
begin
  W := Wnd;
  if not Alive(W) then
    Exit;
  WindowID := W.ID;
  WlLog(TWlLogLevel.Trace, 'X11 show: window $%x popup %s visible %s',
    [W.ID, BoolToStr(W.CreateInfo.Popup, True), BoolToStr(Show, True)]);
  W.Visible := Show;
  if not Show then
  begin
    W.Input.Cancel;
    if not SameWindow(W, WindowID) then
      Exit;
  end;
  if Show then
  begin
    Parent := GFocus;
    if (Parent = nil) and (GModal.Count > 0) then
      Parent := GModal.Last;
    if Parent = nil then
      Parent := GMain;
    if HasWindowAncestor(Parent, W) then
      Parent := nil;
    if (Parent <> W) and Alive(Parent) and W.CreateInfo.Popup then
    begin
      W.Parent := Parent;
      XSetTransientForHint(GDisplay, W.ID, Parent.ID);
    end;
    XMapRaised(GDisplay, W.ID);
    W.Dirty := True;
    if W.CreateInfo.Popup then
    begin
      GPopup := W;
      Inc(GPopupSerial);
      W.PopupSerial := GPopupSerial;
      GrabPointer(W, True);
    end;
  end
  else
  begin
    if GFrameDrag.Window = W then
      EndFrameDrag;
    if not SameWindow(W, WindowID) then
      Exit;
    HideOwnedPopups(W);
    if GPopup = W then
      GPopup := nil;
    UngrabPointer(W);
    XUnmapWindow(GDisplay, W.ID);
    RestorePopupGrab;
  end;
  XFlush(GDisplay);
end;

procedure XGetWindowRect(Wnd: Pointer; var R: TRectF); cdecl;
begin
  if Alive(Wnd) then
    R := TXWindow(Wnd).Bounds
  else
    R := TRectF.Empty;
end;

procedure XSetWindowRect(Wnd: Pointer; R: TRectF); cdecl;
var
  W: TXWindow;
begin
  W := Wnd;
  if not Alive(W) then
    Exit;
  R := RectF(Round(R.Left), Round(R.Top), Round(R.Left) + Max(1, Round(R.Width)),
    Round(R.Top) + Max(1, Round(R.Height)));
  // BoundsChanged is an acknowledgement of server geometry, not a request to move the window again.
  if R = W.Bounds then
    Exit;
  WlLog(TWlLogLevel.Trace, 'X11 set bounds $%x: %.0f,%.0f %.0fx%.0f',
    [W.ID, R.Left, R.Top, R.Width, R.Height]);
  W.Bounds := R;
  W.Dirty := True;
  W.DeviceWidth := Device(R.Width);
  W.DeviceHeight := Device(R.Height);
  XMoveResizeWindow(GDisplay, W.ID, Device(R.Left), Device(R.Top), W.DeviceWidth, W.DeviceHeight);
  if Assigned(W.CreateInfo.BoundsChanged) then
    W.CreateInfo.BoundsChanged(W.CreateInfo.Data, R);
end;

procedure XGetClientSize(Wnd: Pointer; var R: TPointF); cdecl;
begin
  if Alive(Wnd) then
    R := PointF(TXWindow(Wnd).Bounds.Width, TXWindow(Wnd).Bounds.Height)
  else
    R := PointF(0, 0);
end;

procedure XSetClientSize(Wnd: Pointer; R: TPointF); cdecl;
var
  B: TRectF;
begin
  if not Alive(Wnd) then
    Exit;
  B := TXWindow(Wnd).Bounds;
  XSetWindowRect(Wnd, RectF(B.Left, B.Top, B.Left + R.X, B.Top + R.Y));
end;

procedure XInvalidateRect(Wnd: Pointer; R: TRectF); cdecl;
begin
  if Alive(Wnd) then
    TXWindow(Wnd).Dirty := True;
end;

procedure XProcessUpdates(Wnd: Pointer); cdecl;
begin
  if Alive(Wnd) then
    TXWindow(Wnd).Paint;
end;

function XClientToScreen(Wnd: Pointer; Point: TPointF): TPointF; cdecl;
begin
  Result := Point;
  // FMX calls this for every control it hit-tests during mouse motion. A synchronous XTranslateCoordinates
  // here multiplied one event into dozens of server round-trips (especially expensive with XWayland/WSLg).
  // Client/frame configure and reparent events refresh the origin; input supplies a current origin too.
  if Alive(Wnd) then
    Result := Point + TXWindow(Wnd).Bounds.TopLeft;
end;

function XScreenToClient(Wnd: Pointer; Point: TPointF): TPointF; cdecl;
begin
  Result := Point - XClientToScreen(Wnd, PointF(0, 0));
end;

function XWindowScale(Wnd: Pointer): Single; cdecl;
begin
  Result := GScale;
end;

function XScreenScale: Single; cdecl;
begin
  Connect;
  Result := GScale;
end;

procedure XActivateWindow(Wnd: Pointer); cdecl;
begin
  if not Alive(Wnd) then
    Exit;
  WlLog(TWlLogLevel.Trace, 'X11 activate: window $%x popup %s',
    [TXWindow(Wnd).ID, BoolToStr(TXWindow(Wnd).CreateInfo.Popup, True)]);
  if TXWindow(Wnd).CreateInfo.Popup then
    Exit;
  if (GFocus = TXWindow(Wnd)) or (GActive = TXWindow(Wnd)) then
    Exit;
  XRaiseWindow(GDisplay, TXWindow(Wnd).ID);
  SendWM(Wnd, '_NET_ACTIVE_WINDOW', 1, 0, 0);
end;

procedure XSendToBack(Wnd: Pointer); cdecl;
begin
  if Alive(Wnd) then
    XLowerWindow(GDisplay, TXWindow(Wnd).ID);
end;

procedure XSetWindowState(Wnd: Pointer; State: TFmuxWindowState); cdecl;
var
  W: TXWindow;
  Restore: TRectF;
  WindowID: TXID;
begin
  W := Wnd;
  if not Alive(W) then
    Exit;
  WindowID := W.ID;
  if W.State = State then
    Exit;
  if GFrameDrag.Window = W then
    EndFrameDrag;
  if not SameWindow(W, WindowID) then
    Exit;
  if Ord(State) = 1 then
    XIconifyWindow(GDisplay, W.ID, GScreen)
  else
  begin
    XMapRaised(GDisplay, W.ID);
    if (Ord(State) = 0) and W.ManualMaximized then
    begin
      Restore := W.RestoreBounds;
      W.ManualMaximized := False;
      W.State := State;
      XSetWindowRect(W, Restore);
    end
    else if (Ord(State) = 2) and not (WMHas('_NET_WM_STATE_MAXIMIZED_VERT') and
      WMHas('_NET_WM_STATE_MAXIMIZED_HORZ')) then
    begin
      W.RestoreBounds := W.Bounds;
      W.ManualMaximized := True;
      W.State := State;
      XSetWindowRect(W, ScreenWorkArea(MonitorForRect(GMonitors, W.Bounds.Round)));
    end
    else
      SendWM(W, '_NET_WM_STATE', Ord(Ord(State) = 2), Atom('_NET_WM_STATE_MAXIMIZED_VERT'),
        Atom('_NET_WM_STATE_MAXIMIZED_HORZ'));
  end;
  if not SameWindow(W, WindowID) then
    Exit;
  W.State := State;
  if Assigned(W.CreateInfo.StateChanged) then
    W.CreateInfo.StateChanged(W.CreateInfo.Data, State);
  if SameWindow(W, WindowID) then
    W.NotifyFrame;
end;

function XGetFullScreen(Wnd: Pointer): Boolean; cdecl;
begin
  Result := Alive(Wnd) and TXWindow(Wnd).FullScreen;
end;

procedure XSetFullScreen(Wnd: Pointer; Value: Boolean); cdecl;
begin
  if not Alive(Wnd) then
    Exit;
  TXWindow(Wnd).FullScreen := Value;
  SendWM(Wnd, '_NET_WM_STATE', Ord(Value), Atom('_NET_WM_STATE_FULLSCREEN'), 0);
  TXWindow(Wnd).NotifyFrame;
end;

procedure XSetCapture(Wnd: Pointer); cdecl;
begin
  GrabPointer(Wnd, False);
end;

procedure XReleaseCapture(Wnd: Pointer); cdecl;
begin
  // A parent MouseUp can return after a nested popup/modal loop: it must not release another window's grab.
  if (GGrabWindow <> TXWindow(Wnd)) or GGrabIsPopup then
    Exit;
  UngrabPointer(Wnd);
  RestorePopupGrab;
end;

function XNativeHandle(Wnd: Pointer): Pointer; cdecl;
begin
  if Alive(Wnd) then
    Result := Pointer(TXWindow(Wnd).ID)
  else
    Result := nil;
end;

function XShowModal(Wnd: Pointer; Proc: TFmuxModal): Integer; cdecl;
var
  W, Parent: TXWindow;
  Level: Integer;
  WindowID: TXID;
begin
  Result := 0;
  W := Wnd;
  if not Alive(W) then
    Exit;
  WindowID := W.ID;
  Parent := GMain;
  if GModal.Count > 0 then
    Parent := GModal.Last;
  if Alive(Parent) and (Parent <> W) then
    XSetTransientForHint(GDisplay, W.ID, Parent.ID);
  // FMX invokes OnClick before the parent's MouseUp has released capture. A synchronous modal loop entered
  // from that callback would otherwise keep routing every click to the now-blocked parent indefinitely.
  EndFrameDrag;
  if not SameWindow(W, WindowID) then
    Exit;
  UngrabPointer;
  Level := GModal.Count;
  GModal.Add(W);
  RefreshImeFocus;
  try
    while not GQuit and SameWindow(W, WindowID) do
    begin
      Proc(W.CreateInfo.Data, Result);
      if (Result <> 0) or not SameWindow(W, WindowID) then
        Break;
      ProcessEvents(0);
      if Assigned(GIdle) then
        GIdle();
      if not GQuit then
        ProcessEvents(10);
    end;
  finally
    UngrabPointer(W);
    GModal.Delete(Level);
    RefreshImeFocus;
    RestorePopupGrab;
  end;
end;

function XScreenSize: TPointF; cdecl;
begin
  Connect;
  Result := PointF(GMonitors[0].Width, GMonitors[0].Height);
end;

function XDisplayInfo(Info: PFmuxDisplayInfo; Index: Integer): Integer; cdecl;
begin
  Connect;
  Result := Length(GMonitors);
  if (Info = nil) or (Index < 0) or (Index >= Result) then
    Exit;
  Info.Primary := Index = 0;
  Info.BoundsRect := GMonitors[Index];
  Info.WorkareaRect := ScreenWorkArea(Index).Round;
end;

function XDisplayFromPoint(Point: TPoint): Integer; cdecl;
begin
  Connect;
  Result := MonitorForRect(GMonitors, Rect(Point.X, Point.Y, Point.X + 1, Point.Y + 1));
end;

function XDisplayFromWindow(Wnd: Pointer): Integer; cdecl;
begin
  if Alive(Wnd) then
    Result := MonitorForRect(GMonitors, TXWindow(Wnd).Bounds.Round)
  else
    Result := 0;
end;

function XMousePos: TPointF; cdecl;
var
  Root, Child: TXID;
  RX, RY, X, Y: Integer;
  Mask: Cardinal;
begin
  Connect;
  RX := 0;
  RY := 0;
  XQueryPointer(GDisplay, GRoot, @Root, @Child, @RX, @RY, @X, @Y, @Mask);
  Result := PointF(RX / GScale, RY / GScale);
end;

function XKeyState: Integer; cdecl;
begin
  // FMX asks while handling a queued key event. Querying the server here would observe later key releases.
  Result := GInputState;
end;

function XFrame(Wnd: Pointer): Pointer;
var
  W: TXWindow;
begin
  Result := nil;
  if not Alive(Wnd) then
    Exit;
  W := TXWindow(Wnd);
  if not W.Painting and (Length(W.Pixels) > 0) then
    Result := CopyFrame(W.PixelWidth, W.PixelHeight, @W.Pixels[0]);
end;

function XTakeScreenshot: Pointer; cdecl;
begin
  Connect;
  Result := ScreenImage;
end;

function XGetDefaultCursor: Pointer; cdecl;
begin
  Connect;
  if GDefaultCursor = 0 then
    GDefaultCursor := XCreateFontCursor(GDisplay, 68);
  Result := Pointer(GDefaultCursor);
end;

function XGetCursor: Pointer; cdecl;
var
  Root, Child: TXID;
  RX, RY, X, Y: Integer;
  Mask: Cardinal;
  W: TXWindow;
begin
  Connect;
  // Over our client return its configured cursor. Outside, XFIXES identifies the
  // currently displayed image by serial. Both kinds of handles are borrowed.
  if (GWindows <> nil) and
    (XQueryPointer(GDisplay, GRoot, @Root, @Child, @RX, @RY, @X, @Y, @Mask) <> 0) then
    for W in GWindows do
      if (W.ID = Child) or (W.NativeAncestors <> nil) and
        (TArray.IndexOf<TXID>(W.NativeAncestors, Child) >= 0) then
      begin
        if (GCursor = 0) or (GCursorShape = 68) then
          Exit(XGetDefaultCursor);
        if GCursorShape = High(Cardinal) then
          Exit(nil);
        Exit(Pointer(GCursor));
      end;
  Result := CursorSerial;
end;

function XGetCursorBitmap(var HotX, HotY: Integer): Pointer; cdecl;
begin
  Connect;
  if (GCursorShape = High(Cardinal)) and (XGetCursor = nil) then
  begin
    HotX := 0;
    HotY := 0;
    Exit(nil);
  end;
  Result := CursorImage(HotX, HotY);
end;

function XGenMouseMove(X, Y: Single): Boolean; cdecl;
begin
  Connect;
  Result := InRange(X, 0, 32767) and InRange(Y, 0, 32767) and
    SendMotion(Round(X * GScale), Round(Y * GScale));
end;

function XGenMouseDown(Button: Integer): Boolean; cdecl;
begin
  Connect;
  Result := SendButton(Button, True);
end;

function XGenMouseUp(Button: Integer): Boolean; cdecl;
begin
  Connect;
  Result := SendButton(Button, False);
end;

function XGenMouseWheel(DX, DY: Single): Boolean; cdecl;
begin
  Connect;
  Result := SendWheel(DX, DY);
end;

function XGenKeyDown(Key: Cardinal; Ch: Char; State: Integer): Boolean; cdecl;
begin
  Connect;
  Result := SendKey(Key, Ch, State, True);
end;

function XGenKeyUp(Key: Cardinal; Ch: Char; State: Integer): Boolean; cdecl;
begin
  Connect;
  Result := SendKey(Key, Ch, State, False);
end;

procedure XSetCursor(Cursor: Integer); cdecl;
var
  Shape: Cardinal;
  NewCursor: TXID;
  W: TXWindow;
begin
  Connect;
  case Cursor of
    crNone:
      Shape := High(Cardinal);
    crCross:
      Shape := 34;
    crIBeam:
      Shape := 152;
    crSizeNS:
      Shape := 116;
    crSizeWE:
      Shape := 108;
    crSizeNWSE:
      Shape := 134;
    crSizeNESW:
      Shape := 136;
    crSizeAll:
      Shape := 52;
    crHourGlass, crAppStart:
      Shape := 150;
    crHandPoint:
      Shape := 60;
    crNo:
      Shape := 0;
  else
    Shape := 68;
  end;
  // FMX repeatedly requests the same cursor during hit-testing. Recreating and redefining it for every motion
  // causes cursor-image churn/flicker in XWayland/WSLg and floods X11 with needless resource requests.
  if (GCursor <> 0) and (GCursorShape = Shape) then
    Exit;
  if Cursor = crNone then
    NewCursor := EmptyCursor
  else
    NewCursor := XCreateFontCursor(GDisplay, Shape);
  if NewCursor = 0 then
    Exit;
  for W in GWindows do
    XDefineCursor(GDisplay, W.ID, NewCursor);
  if GCursor <> 0 then
    XFreeCursor(GDisplay, GCursor);
  GCursor := NewCursor;
  GCursorShape := Shape;
end;

procedure XClipboardWriteFormats(const Items: TClipboardItems);
begin
  Connect;
  GClipboard := Items;
  XSetSelectionOwner(GDisplay, Atom('CLIPBOARD'), GSelectionWindow, 0);
  XFlush(GDisplay);
end;

function ReadClipboardSelection(Target: TXID; out Bytes: TBytes; out Typ: TXID; out Format: Integer): Boolean;
var
  Deadline: Int64;
begin
  Result := False;
  Bytes := nil;
  Typ := 0;
  Format := 0;
  if GSelectionBusy or (XGetSelectionOwner(GDisplay, Atom('CLIPBOARD')) = 0) then
    Exit;
  GSelectionBusy := True;
  try
    GSelectionDone := False;
    GSelectionIncr := False;
    GSelectionType := 0;
    GSelectionFormat := 0;
    GSelectionLength := 0;
    GSelectionBytes := nil;
    // A fresh requestor isolates late replies after a timeout.
    GReadWindow := XCreateSimpleWindow(GDisplay, GRoot, 0, 0, 1, 1, 0, 0, 0);
    XSelectInput(GDisplay, GReadWindow, 1 shl 22);
    GSelectionProperty := Atom('_FMX_SELECTION');
    GSelectionTarget := Target;
    XConvertSelection(GDisplay, Atom('CLIPBOARD'), Target, GSelectionProperty, GReadWindow, 0);
    Deadline := MonotonicMs + 5000;
    while not GSelectionDone and not GQuit and (MonotonicMs < Deadline) do
      ProcessEvents(10);
    Result := GSelectionDone and (GSelectionType <> 0);
    if Result then
    begin
      Bytes := GSelectionBytes;
      Typ := GSelectionType;
      Format := GSelectionFormat;
    end;
  finally
    GSelectionBusy := False;
    GSelectionIncr := False;
    GSelectionBytes := nil;
    XDestroyWindow(GDisplay, GReadWindow);
    GReadWindow := 0;
  end;
end;

function XClipboardFormats(const Candidates: array of string): TArray<string>;
var
  Mime: string;
  Count: Integer;
  Buffer: TBytes;
  Targets: TArray<TXID>;
  Typ, Owner, Target, Wanted: TXID;
  Format: Integer;
begin
  Connect;
  Result := nil;
  Owner := XGetSelectionOwner(GDisplay, Atom('CLIPBOARD'));
  if Owner = 0 then
    Exit;
  Count := 0;
  SetLength(Result, Length(Candidates));
  if Owner = GSelectionWindow then
  begin
    for Mime in Candidates do
      if FindClipboardItem(GClipboard, Mime) >= 0 then
      begin
        Result[Count] := Mime;
        Inc(Count);
      end;
  end
  else if ReadClipboardSelection(Atom('TARGETS'), Buffer, Typ, Format) and (Typ = 4) and (Format = 32) then
  begin
    SetLength(Targets, Length(Buffer) div SizeOf(TXID));
    if Length(Targets) > 0 then
      Move(Buffer[0], Targets[0], Length(Targets) * SizeOf(TXID));
    for Mime in Candidates do
    begin
      Wanted := Atom(UTF8String(Mime));
      for Target in Targets do
        if Target = Wanted then
        begin
          Result[Count] := Mime;
          Inc(Count);
          Break;
        end;
    end;
  end;
  SetLength(Result, Count);
end;

function XClipboardReadFormat(const Mime: string; out Bytes: TBytes): Boolean;
var
  Index, Format: Integer;
  Typ: TXID;
begin
  Connect;
  Bytes := nil;
  if XGetSelectionOwner(GDisplay, Atom('CLIPBOARD')) = GSelectionWindow then
  begin
    Index := FindClipboardItem(GClipboard, Mime);
    if Index < 0 then
      Exit(False);
    Bytes := GClipboard[Index].Bytes;
    Exit(True);
  end;
  Result := ReadClipboardSelection(Atom(UTF8String(Mime)), Bytes, Typ, Format) and (Format = 8);
  if not Result then
    Bytes := nil;
end;

function DialogPump(const Fd, Timeout: Integer): Boolean;
var
  PollFd: TPollFd;
  Deadline: Int64;
begin
  Deadline := MonotonicMs + Timeout;
  PollFd.fd := Fd;
  PollFd.events := POLLIN;
  repeat
    PollFd.revents := 0;
    if poll(@PollFd, 1, 0) > 0 then
      Break;
    ProcessEvents(Integer(EnsureRange(Deadline - MonotonicMs, Int64(0), Int64(10))));
    if Assigned(GIdle) then
      GIdle();
  until GQuit or (MonotonicMs >= Deadline);
  Result := not GQuit;
end;

function DialogBeginModal: string;
var
  W: TXWindow;
begin
  Connect;
  EndFrameDrag;
  UngrabPointer;
  W := GFocus;
  if GModal.Count > 0 then
    W := GModal.Last;
  if W = nil then
    W := GMain;
  Result := '';
  if Alive(W) then
    Result := 'x11:' + IntToHex(W.ID, 1);
  GDnd.Cancel;
  GModal.Add(nil);
  RefreshImeFocus;
end;

procedure DialogEndModal;
begin
  if (GModal <> nil) and (GModal.Count > 0) then
    GModal.Delete(GModal.Count - 1);
  RefreshImeFocus;
  if GWindows <> nil then
    RestorePopupGrab;
end;

function TXWindow.FrameStates: Cardinal;
begin
  Result := 0;
  if GActive = Self then
    Result := Result or FmxwStateActivated;
  if Ord(State) = 2 then
    Result := Result or FmxwStateMaximized;
  if Ord(State) = 1 then
    Result := Result or FmxwStateSuspended;
  if FullScreen then
    Result := Result or FmxwStateFullscreen;
  if (GFrameDrag.Window = Self) and GFrameDrag.Started and (GFrameDrag.Edges <> 0) then
    Result := Result or FmxwStateResizing;
end;

procedure TXWindow.NotifyFrame;
var
  Listener: IFireLinuxWindowFrameListener;
  Handle: TWindowHandle;
begin
  Listener := FrameListener;
  Handle := FrameHandle;
  if (Listener = nil) or (Handle = nil) then
    Exit;
  try
    Listener.WindowFrameChanged(Handle, FrameStates, FrameCapabilities);
  except
    Application.HandleException(nil);
  end;
end;

procedure EndFrameDrag(Notify: Boolean);
var
  W: TXWindow;
begin
  W := GFrameDrag.Window;
  if W = nil then
    Exit;
  GFrameDrag := Default(TXFrameDrag);
  UngrabPointer(W);
  if Notify and Alive(W) then
    W.NotifyFrame;
end;

function ResizeDirection(Edges: Cardinal): Integer;
begin
  case Edges of
    FmxwEdgeTopLeft:
      Result := 0;
    FmxwEdgeTop:
      Result := 1;
    FmxwEdgeTopRight:
      Result := 2;
    FmxwEdgeRight:
      Result := 3;
    FmxwEdgeBottomRight:
      Result := 4;
    FmxwEdgeBottom:
      Result := 5;
    FmxwEdgeBottomLeft:
      Result := 6;
    FmxwEdgeLeft:
      Result := 7;
  else
    Result := 8; // move
  end;
end;

function HandleFrameDrag(const E: TXEvent): Boolean;
var
  W: TXWindow;
  Drag: TXFrameDrag;
  R: TRectF;
  Delta: TPointF;
  MinW, MinH, MaxW, MaxH, Width, Height, Fraction: Single;
  Form: TCommonCustomForm;
  WindowID: TXID;
begin
  Result := False;
  W := GFrameDrag.Window;
  if W = nil then
    Exit;
  if not Alive(W) or not GLeftPressed then
  begin
    EndFrameDrag;
    Exit; // FMX must receive MouseUp too, to clear the originating control's pressed/capture state.
  end;
  if E.Any.Kind <> 6 then
    Exit;
  WindowID := W.ID;
  Delta := PointF(E.Key.RootX / GScale, E.Key.RootY / GScale) - GFrameDrag.StartPoint;
  WlLog(TWlLogLevel.Trace, 'X11 frame motion: root %d,%d start %.0f,%.0f delta %.0f,%.0f bounds %.0f,%.0f',
    [E.Key.RootX, E.Key.RootY, GFrameDrag.StartPoint.X, GFrameDrag.StartPoint.Y, Delta.X, Delta.Y,
      GFrameDrag.Bounds.Left, GFrameDrag.Bounds.Top]);
  if not GFrameDrag.Started then
  begin
    if (Abs(Delta.X) < 4) and (Abs(Delta.Y) < 4) then
      Exit;
    GFrameDrag.Started := True;
  end;
  Result := True;
  if GFrameDrag.Native then
  begin
    Drag := GFrameDrag;
    EndFrameDrag(False);
    SendWM(W, '_NET_WM_MOVERESIZE', Device(Drag.StartPoint.X), Device(Drag.StartPoint.Y),
      ResizeDirection(Drag.Edges), 1, 1);
    XFlush(GDisplay);
    Exit;
  end;
  if (GFrameDrag.Edges = 0) and W.ManualMaximized then
  begin
    Drag := GFrameDrag;
    GFrameDrag := Default(TXFrameDrag);
    XSetWindowState(W, TFmuxWindowState(0));
    if not SameWindow(W, WindowID) then
      Exit;
    Fraction := EnsureRange((Drag.StartPoint.X - Drag.Bounds.Left) / Max(1.0, Drag.Bounds.Width), 0.0, 1.0);
    R := W.Bounds;
    R.Offset(E.Key.RootX / GScale - R.Left - R.Width * Fraction,
      E.Key.RootY / GScale - R.Top - Min(40.0, Drag.StartPoint.Y - Drag.Bounds.Top));
    XSetWindowRect(W, R);
    if not SameWindow(W, WindowID) then
      Exit;
    Drag.Bounds := R;
    Drag.StartPoint := PointF(E.Key.RootX / GScale, E.Key.RootY / GScale);
    GFrameDrag := Drag;
    GrabPointer(W, False);
    Exit;
  end;
  R := GFrameDrag.Bounds;
  if GFrameDrag.Edges = 0 then
    R.Offset(Delta)
  else
  begin
    if GFrameDrag.Edges and FmxwEdgeLeft <> 0 then
      R.Left := R.Left + Delta.X;
    if GFrameDrag.Edges and FmxwEdgeRight <> 0 then
      R.Right := R.Right + Delta.X;
    if GFrameDrag.Edges and FmxwEdgeTop <> 0 then
      R.Top := R.Top + Delta.Y;
    if GFrameDrag.Edges and FmxwEdgeBottom <> 0 then
      R.Bottom := R.Bottom + Delta.Y;
    MinW := 64;
    MinH := 48;
    MaxW := MaxSingle;
    MaxH := MaxSingle;
    Form := TCommonCustomForm(W.CreateInfo.Data);
    if Form <> nil then
    begin
      MinW := Max(MinW, Form.Constraints.MinWidth);
      MinH := Max(MinH, Form.Constraints.MinHeight);
      if Form.Constraints.MaxWidth > 0 then
        MaxW := Max(MinW, Form.Constraints.MaxWidth);
      if Form.Constraints.MaxHeight > 0 then
        MaxH := Max(MinH, Form.Constraints.MaxHeight);
    end;
    Width := EnsureRange(R.Width, MinW, MaxW);
    Height := EnsureRange(R.Height, MinH, MaxH);
    if GFrameDrag.Edges and FmxwEdgeLeft <> 0 then
      R.Left := R.Right - Width
    else
      R.Right := R.Left + Width;
    if GFrameDrag.Edges and FmxwEdgeTop <> 0 then
      R.Top := R.Bottom - Height
    else
      R.Bottom := R.Top + Height;
  end;
  XSetWindowRect(W, R);
end;

function TXFrameService.WindowOf(const Handle: TWindowHandle): TXWindow;
var
  W: TXWindow;
begin
  Result := nil;
  if not (Handle is TLinuxWindowHandle) then
    Exit;
  W := TXWindow(TLinuxWindowHandle(Handle).Window);
  if Alive(W) and not W.CreateInfo.Popup then
    Result := W;
end;

procedure TXFrameService.SetDecorated(const AHandle: TWindowHandle; const AValue: Boolean);
var
  W: TXWindow;
  Hints: array[0..4] of NativeUInt;
begin
  W := WindowOf(AHandle);
  if (W = nil) or (W.Decorated = AValue) then
    Exit;
  W.Decorated := AValue;
  FillChar(Hints, SizeOf(Hints), 0);
  Hints[0] := 2; // MWM_HINTS_DECORATIONS
  Hints[2] := Ord(AValue); // MWM_DECOR_ALL or no decorations
  XChangeProperty(GDisplay, W.ID, Atom('_MOTIF_WM_HINTS'), Atom('_MOTIF_WM_HINTS'), 32, 0, @Hints[0], 5);
  XFlush(GDisplay);
  WlLog(TWlLogLevel.Debug, 'X11 custom frame: window $%x decorated %s', [W.ID, BoolToStr(AValue, True)]);
end;

function TXFrameService.GetDecorated(const AHandle: TWindowHandle): Boolean;
var
  W: TXWindow;
begin
  W := WindowOf(AHandle);
  Result := (W <> nil) and W.Decorated;
end;

function TXFrameService.StartDrag(const Handle: TWindowHandle; Edges: Cardinal): Boolean;
var
  W: TXWindow;
  WindowID: TXID;
begin
  W := WindowOf(Handle);
  Result := (W <> nil) and W.Visible and InputAllowed(W) and GLeftPressed and (GPressWindow = W) and
    not W.FullScreen and ((Edges = 0) or (Ord(W.State) <> 2));
  if not Result then
    Exit;
  WindowID := W.ID;
  EndFrameDrag;
  if not SameWindow(W, WindowID) then
    Exit(False);
  GFrameDrag.Window := W;
  GFrameDrag.StartPoint := GPressPoint;
  GFrameDrag.Bounds := W.Bounds;
  GFrameDrag.Edges := Edges;
  GFrameDrag.Started := Edges <> 0;
  GFrameDrag.Native := WMHas('_NET_WM_MOVERESIZE');
  WlLog(TWlLogLevel.Trace, 'X11 frame drag: root %.0f,%.0f bounds %.0f,%.0f edges %d native %s',
    [GPressPoint.X, GPressPoint.Y, W.Bounds.Left, W.Bounds.Top, Edges, BoolToStr(GFrameDrag.Native, True)]);
  GrabPointer(W, False);
  Result := GGrabWindow = W;
  if not Result then
    GFrameDrag := Default(TXFrameDrag)
  else
    W.NotifyFrame;
end;

function TXFrameService.BeginMove(const AHandle: TWindowHandle): Boolean;
begin
  Result := StartDrag(AHandle, 0);
end;

function TXFrameService.BeginResize(const AHandle: TWindowHandle; const AEdges: Cardinal): Boolean;
begin
  Result := (AEdges in [FmxwEdgeTop, FmxwEdgeBottom, FmxwEdgeLeft, FmxwEdgeRight, FmxwEdgeTopLeft,
      FmxwEdgeTopRight, FmxwEdgeBottomLeft, FmxwEdgeBottomRight]) and StartDrag(AHandle, AEdges);
end;

function TXFrameService.ShowWindowMenu(const AHandle: TWindowHandle; const AClientPoint: TPointF): Boolean;
var
  W: TXWindow;
begin
  W := WindowOf(AHandle);
  Result := (W <> nil) and WMHas('_GTK_SHOW_WINDOW_MENU');
  if Result then
    SendWM(W, '_GTK_SHOW_WINDOW_MENU', 0, Device(W.Bounds.Left + AClientPoint.X), Device(W.Bounds.Top + AClientPoint.Y));
end;

procedure TXFrameService.Minimize(const AHandle: TWindowHandle);
var
  W: TXWindow;
begin
  W := WindowOf(AHandle);
  if W <> nil then
    XSetWindowState(W, TFmuxWindowState(1));
end;

procedure TXFrameService.SetMaximized(const AHandle: TWindowHandle; const AValue: Boolean);
var
  W: TXWindow;
begin
  W := WindowOf(AHandle);
  if W <> nil then
    XSetWindowState(W, TFmuxWindowState(Ord(AValue) * 2));
end;

function TXFrameService.GetStates(const AHandle: TWindowHandle): Cardinal;
var
  W: TXWindow;
begin
  W := WindowOf(AHandle);
  if W <> nil then
    Result := W.FrameStates
  else
    Result := 0;
end;

function TXFrameService.GetCapabilities(const AHandle: TWindowHandle): Cardinal;
begin
  if WindowOf(AHandle) <> nil then
    Result := FrameCapabilities
  else
    Result := 0;
end;

procedure TXFrameService.SetFrameListener(const AHandle: TWindowHandle; const AListener: IFireLinuxWindowFrameListener);
var
  W: TXWindow;
begin
  W := WindowOf(AHandle);
  if W = nil then
    Exit;
  W.FrameHandle := AHandle;
  W.FrameListener := AListener;
  if AListener = nil then
    W.FrameHandle := nil
  else
    W.NotifyFrame;
end;

procedure AssignX11Api;
begin
  WlLogOnce('Backend', 'X11');
  FMUX.Api.FmuxInit := XInit;
  FMUX.Api.FmuxRun := XRun;
  FMUX.Api.FmuxTerminate := XTerminate;
  FMUX.Api.FmuxHandleMessage := XHandleMessage;
  FMUX.Api.FmuxWakeMainThread := XWakeMainThread;
  FMUX.Api.FmuxCreateTimer := XCreateTimer;
  FMUX.Api.FmuxDestroyTimer := XDestroyTimer;
  FMUX.Api.FmuxGetKeyState := XKeyState;
  FMUX.Api.IsWayland := XIsWayland;
  FMUX.Api.FmuxCreateWindow := XCreateWindow;
  FMUX.Api.FmuxDestroyWindow := XDestroyWindowFmux;
  FMUX.Api.FmuxSetMainWindow := XSetMainWindow;
  FMUX.Api.FmuxShowWindow := XShowWindow;
  FMUX.Api.FmuxSetWindowState := XSetWindowState;
  FMUX.Api.FmuxSetWindowTitle := XSetTitle;
  FMUX.Api.FmuxSetWindowIcon := XSetWindowIcon;
  FMUX.Api.FmuxActivateWindow := XActivateWindow;
  FMUX.Api.FmuxWindowBringToFront := XActivateWindow;
  FMUX.Api.FmuxWindowSendToBack := XSendToBack;
  FMUX.Api.FmuxGetClientSize := XGetClientSize;
  FMUX.Api.FmuxSetClientSize := XSetClientSize;
  FMUX.Api.FmuxGetWindowRect := XGetWindowRect;
  FMUX.Api.FmuxSetWindowRect := XSetWindowRect;
  FMUX.Api.FmuxInvalidateRect := XInvalidateRect;
  FMUX.Api.FmuxProcessUpdates := XProcessUpdates;
  FMUX.Api.FmuxClientToScreen := XClientToScreen;
  FMUX.Api.FmuxScreenToClient := XScreenToClient;
  FMUX.Api.FmuxGetWindowScale := XWindowScale;
  FMUX.Api.FmuxGetWindowFullScreen := XGetFullScreen;
  FMUX.Api.FmuxSetWindowFullScreen := XSetFullScreen;
  FMUX.Api.FmuxSetCapture := XSetCapture;
  FMUX.Api.FmuxReleaseCapture := XReleaseCapture;
  FMUX.Api.FmuxGetWindowNativeHandle := XNativeHandle;
  FMUX.Api.FmuxGetWindowNativeDrawingHandle := XNativeHandle;
  FMUX.Api.FmuxShowModal := XShowModal;
  FMUX.Api.FmuxGetScreenSize := XScreenSize;
  FMUX.Api.FmuxGetScreenScale := XScreenScale;
  FMUX.Api.FmuxGetDisplayInfo := XDisplayInfo;
  FMUX.Api.FmuxGetDisplayFromWindow := XDisplayFromWindow;
  FMUX.Api.FmuxGetDisplayFromPoint := XDisplayFromPoint;
  FMUX.Api.FmuxGetMousePos := XMousePos;
  FMUX.Api.FmuxSetCursor := XSetCursor;
  ConfigureDesktop(XFrame, nil, nil);
  FMUX.Api.FmuxTakeScreenshot := XTakeScreenshot;
  FMUX.Api.FmuxGetDefaultCursor := XGetDefaultCursor;
  FMUX.Api.FmuxGetCursor := XGetCursor;
  FMUX.Api.FmuxGetCursorBitmap := XGetCursorBitmap;
  FMUX.Api.FmuxGenMouseMove := XGenMouseMove;
  FMUX.Api.FmuxGenMouseDown := XGenMouseDown;
  FMUX.Api.FmuxGenMouseUp := XGenMouseUp;
  FMUX.Api.FmuxGenMouseWheel := XGenMouseWheel;
  FMUX.Api.FmuxGenKeyDown := XGenKeyDown;
  FMUX.Api.FmuxGenKeyUp := XGenKeyUp;
  AssignClipboardApi(XClipboardFormats, XClipboardReadFormat, XClipboardWriteFormats);
  FMUX.Api.FmuxBeginDragDrop := XBeginDragDrop;
  FMUX.Api.FmuxImeEnterControl := XImeEnterControl;
  FMUX.Api.FmuxImeExitControl := XImeExitControl;
  FMUX.Api.FmuxImeSetCaretPos := XImeSetCaretPos;
  ConfigureDialogHooks(DialogPump, DialogBeginModal, DialogEndModal);
  ConfigureOpenGL(TEglPlatform.X11, nil);
end;

procedure Disconnect;
var
  W: TXWindow;
begin
  if GDisplay = nil then
    Exit;
  if GWindows <> nil then
    for W in GWindows.ToArray do
      XDestroyWindowFmux(W);
  if GCompose <> nil then
    xkb_compose_state_unref(GCompose);
  if GComposeTable <> nil then
    xkb_compose_table_unref(GComposeTable);
  if GContext <> nil then
    xkb_context_unref(GContext);
  if GCursor <> 0 then
    XFreeCursor(GDisplay, GCursor);
  if GDefaultCursor <> 0 then
    XFreeCursor(GDisplay, GDefaultCursor);
  GDefaultCursor := 0;
  CloseDesktop;
  FreeAndNil(GDnd);
  FreeAndNil(GIme);
  XCloseDisplay(GDisplay);
  XSetErrorHandler(GPreviousErrorHandler);
  GDisplay := nil;
  GCompose := nil;
  GComposeTable := nil;
  GContext := nil;
  GCursor := 0;
  GSelectionWindow := 0;
  GClipboard := nil;
  GWMAtoms := nil;
  GWMAtomsLoaded := False;
  CloseFd(GWakeFd);
  FreeAndNil(GTimers);
  FreeAndNil(GTransfers);
  FreeAndNil(GModal);
  FreeAndNil(GWindows);
end;

initialization

finalization
  Disconnect;

end.

