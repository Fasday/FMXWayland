{ FireLinux: TMainMenu rendered by the client on Wayland and X11. MIT license. }
unit FireLinux.Menus;

interface

uses
  System.SysUtils, System.Classes, System.Types, System.UITypes,
  System.Generics.Collections, FMX.Types, FMX.Controls, FMX.Forms, FMX.Layouts,
  FMX.Menus;

type
  // The static view is streamed; menu items are dynamic projections of the application's TMainMenu.
  TFireLinuxMainMenuView = class(TFrame)
    Content: TLayout;
    MenuBar: TMenuBar;
    RefreshTimer: TTimer;
    procedure RefreshTimerTimer(Sender: TObject);
  private
    FModel: TFmxObject;
    FForm: TCommonCustomForm;
    FItems: TDictionary<Pointer, TMenuItem>;
    FRebuild, FUpdating, FDestroying: Boolean;
    procedure Bind(Form: TCommonCustomForm; Model: TFmxObject);
    procedure Rebuild;
    procedure Sync;
    procedure Unbind(ResetHandles: Boolean);
    procedure SourceRemoved(Source: TMenuItem);
    procedure RequestRebuild;
  protected
    procedure Notification(AComponent: TComponent; Operation: TOperation); override;
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;
  end;

procedure InstallWaylandMenuService;
// The actual client-side bar, useful to inspect or test the platform view. Do not free it.

function WaylandMainMenuBar(Model: TMainMenu): TMenuBar;

function HandleMainMenuKey(Form: TCommonCustomForm; Key: Word; KeyChar: Char; Shift: TShiftState): Boolean;

function HandlePopupMenuPress(const ScreenPos: TPointF): Boolean;
// Compatibility entry point for callers of the original Wayland adapter.

function HandleWaylandMenuKey(Form: TCommonCustomForm; Key: Word; KeyChar: Char; Shift: TShiftState): Boolean;

procedure RefreshLegacyMenu(Form: TCommonCustomForm; Model: TPopupMenu; Rebuild: Boolean);

procedure RemoveLegacyMenu(Model: TPopupMenu);

implementation

uses
  FMX.platform, FMX.Helpers.Linux, FMX.ActnList;

{$R *.fmx}

type
  TMenuItemAccess = class(TMenuItem);

  TWaylandMenuItem = class(TMenuItem)
  private
    FSource: TMenuItem;
    FView: TFireLinuxMainMenuView;
    procedure InvokeSource(Sender: TObject);
    procedure Sync;
  protected
    procedure Notification(AComponent: TComponent; Operation: TOperation); override;
    procedure MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Single); override;
    procedure Click; override;
  public
    destructor Destroy; override;
  end;

  TWaylandMenuService = class(TInterfacedObject, IFMXMenuService)
  private
    FOriginal: IFMXMenuService;
    FViews: TDictionary<Pointer, TFireLinuxMainMenuView>;
    FRetired: TList<TFireLinuxMainMenuView>;
    FLoops: TList<IMenuView>;
    FUpdating: Integer;
    FCleanupQueued: Boolean;
    FNextPopup: TMenuItem;
    FKeyboardParent: IMenuView;
    procedure OpenFromKeyboard(Item: TMenuItem);
    function SelectItem(const View: IMenuView; Direction: Integer; Edge: Boolean = False): TMenuItem;
    procedure Retire(View: TFireLinuxMainMenuView; ResetHandles: Boolean);
    procedure Forget(View: TFireLinuxMainMenuView);
    procedure QueueCleanup;
    procedure Cleanup;
    function ViewOf(Item: TFmxObject): TFireLinuxMainMenuView;
    function LiveProxy(Item: TMenuItem): Boolean;
    function KeyDown(Form: TCommonCustomForm; Key: Word; KeyChar: Char; Shift: TShiftState): Boolean;
  public
    constructor Create(const Original: IFMXMenuService);
    destructor Destroy; override;
    procedure StartMenuLoop(const AView: IMenuView);
    function ShortCutToText(ShortCut: TShortCut): string;
    procedure ShortCutToKey(ShortCut: TShortCut; var Key: Word; var Shift: TShiftState);
    function TextToShortCut(Text: string): Integer;
    procedure CreateOSMenu(AForm: TCommonCustomForm; const AMenu: IItemsContainer);
    procedure UpdateMenuItem(const AItem: IItemsContainer; AChange: TMenuItemChanges);
    procedure DestroyMenuItem(const AItem: IItemsContainer);
    function IsMenuBarOnWindowBorder: Boolean;
    procedure UpdateMenuBar;
  end;

var
  GService: IFMXMenuService;
  GServiceObject: TWaylandMenuService;
  GPreviousInit: TProcedure;

procedure SetBackendHandle(Object_: TFmxObject; Handle: TFmxHandle);
var
  Native: INativeControl;
begin
  if Supports(Object_, INativeControl, Native) then
    Native.Handle := Handle;
end;

procedure TWaylandMenuItem.InvokeSource(Sender: TObject);
var
  Source: TMenuItem;
begin
  Source := FSource;
  if (Source = nil) or not Source.Enabled or not Source.Visible or Source.IsSeparator then
    Exit;
  // Only the source executes Action/OnClick and AutoCheck. The visual clone never duplicates an action link.
  TMenuItemAccess(Source).Click;
end;

procedure TWaylandMenuItem.Click;
begin
  // Queue the model's click, not a disposable clone's click. Structural rebuilds cannot lose the command.
  InvokeSource(Self);
end;

procedure TWaylandMenuItem.Sync;
var
  Source: TMenuItem;
begin
  Source := FSource;
  if Source = nil then
    Exit;
  Text := Source.Text;
  Enabled := Source.Enabled;
  Visible := Source.Visible;
  ShortCut := Source.ShortCut;
  AutoCheck := False;
  RadioItem := Source.RadioItem;
  GroupIndex := Source.GroupIndex;
  IsChecked := Source.IsChecked;
  ImageIndex := Source.ImageIndex;
  IGlyph(Self).Images := Source.Images;
  if not Bitmap.EqualsBitmap(Source.Bitmap) then
    Bitmap.Assign(Source.Bitmap);
end;

procedure TWaylandMenuItem.MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Single);
begin
  if FView <> nil then
    FView.Sync;
  inherited;
end;

procedure TWaylandMenuItem.Notification(AComponent: TComponent; Operation: TOperation);
var
  Source: TMenuItem;
begin
  inherited;
  if (Operation = opRemove) and (AComponent = FSource) then
  begin
    Source := FSource;
    FSource := nil;
    Enabled := False;
    Visible := False;
    if FView <> nil then
      FView.SourceRemoved(Source);
  end;
end;

destructor TWaylandMenuItem.Destroy;
begin
  if (GServiceObject <> nil) and (GServiceObject.FNextPopup = Self) then
    GServiceObject.FNextPopup := nil;
  if FSource <> nil then
    FSource.RemoveFreeNotification(Self);
  FSource := nil;
  FView := nil;
  inherited;
end;

constructor TFireLinuxMainMenuView.Create(AOwner: TComponent);
begin
  inherited;
  FItems := TDictionary<Pointer, TMenuItem>.Create;
end;

procedure TFireLinuxMainMenuView.Bind(Form: TCommonCustomForm; Model: TFmxObject);
begin
  FForm := Form;
  FModel := Model;
  Model.FreeNotification(Self);
  Form.FreeNotification(Self);
  Parent := Form;
  // Loaded runs before this standalone frame has a form; TMenuBar then hides itself.
  // Restore visibility after attaching the scene so Align can size and paint the bar.
  MenuBar.Visible := True;
  SetBackendHandle(Model, TFmxHandle(Self));
  FRebuild := True;
  Sync;
end;

procedure TFireLinuxMainMenuView.RequestRebuild;
begin
  if FDestroying then
    Exit;
  FRebuild := True;
end;

procedure TFireLinuxMainMenuView.SourceRemoved(Source: TMenuItem);
begin
  FItems.Remove(Source);
  RequestRebuild;
end;

// Only FireLinux installs handlers on these proxies. Retire the entire
// subtree before detaching it, including any descendant holding capture.
procedure DisconnectProxy(Item: TWaylandMenuItem);
var
  I: Integer;
begin
  if (Item.Root <> nil) and (Item.Root.Captured <> nil) and
    Item.IsChild(Item.Root.Captured.GetObject) then
    Item.Root.Captured := nil;
  Item.OnClick := nil;
  Item.TagObject := nil;
  if Item.FSource <> nil then
    Item.FSource.RemoveFreeNotification(Item);
  Item.FSource := nil;
  Item.FView := nil;
  if (GServiceObject <> nil) and (GServiceObject.FNextPopup = Item) then
    GServiceObject.FNextPopup := nil;
  for I := 0 to Item.ItemsCount - 1 do
    DisconnectProxy(TWaylandMenuItem(Item.Items[I]));
end;

procedure TFireLinuxMainMenuView.Rebuild;

  procedure AddItems(const Source: IItemsContainer; Parent_: TFmxObject);
  var
    I: Integer;
    Item: TMenuItem;
    Clone: TWaylandMenuItem;
  begin
    for I := 0 to Source.GetItemsCount - 1 do
      if Source.GetItem(I) is TMenuItem then
      begin
        Item := TMenuItem(Source.GetItem(I));
        Clone := TWaylandMenuItem.Create(Self);
        Clone.FSource := Item;
        Clone.FView := Self;
        Item.FreeNotification(Clone);
        Clone.OnClick := Clone.InvokeSource;
        Clone.Parent := Parent_;
        FItems.Add(Item, Clone);
        SetBackendHandle(Item, TFmxHandle(Clone));
        Clone.Sync;
        AddItems(Item, Clone);
      end;
  end;

var
  Source: Pointer;
  Clone: TMenuItem;
begin
  FRebuild := False;
  for Source in FItems.Keys do
    SetBackendHandle(TMenuItem(Source), 0);
  FItems.Clear;
  while MenuBar.ItemsCount > 0 do
  begin
    Clone := MenuBar.Items[0];
    DisconnectProxy(TWaylandMenuItem(Clone));
    Clone.Release;
  end;
  if FModel is TMainMenu then
    MenuBar.Images := TMainMenu(FModel).Images;
  AddItems(FModel as IItemsContainer, MenuBar);
end;

procedure TFireLinuxMainMenuView.Sync;
var
  Clone: TMenuItem;
  I: Integer;
  AnyVisible: Boolean;
begin
  if FUpdating or FDestroying or (FModel = nil) or (GServiceObject = nil) or
    (csDestroying in FModel.ComponentState) then
    Exit;
  FUpdating := True;
  Inc(GServiceObject.FUpdating);
  try
    // FMX popups temporarily reparent visual children; never replace them inside a menu loop.
    if FRebuild and (GServiceObject.FLoops.Count = 0) then
      Rebuild;
    for Clone in FItems.Values.ToArray do
      TWaylandMenuItem(Clone).Sync;
    AnyVisible := False;
    for I := 0 to MenuBar.ItemsCount - 1 do
      if MenuBar.Items[I].Visible then
      begin
        AnyVisible := True;
        Break;
      end;
    Visible := AnyVisible;
  finally
    Dec(GServiceObject.FUpdating);
    FUpdating := False;
  end;
end;

procedure TFireLinuxMainMenuView.Unbind(ResetHandles: Boolean);
var
  Source: Pointer;
  Model: TFmxObject;
  Clone: TMenuItem;
begin
  RefreshTimer.Enabled := False;
  Model := FModel;
  FModel := nil;
  if Model <> nil then
    Model.RemoveFreeNotification(Self);
  if FForm <> nil then
    FForm.RemoveFreeNotification(Self);
  FForm := nil;
  Inc(GServiceObject.FUpdating);
  try
    if ResetHandles and (Model <> nil) then
      SetBackendHandle(Model, 0);
    for Source in FItems.Keys do
    begin
      if ResetHandles then
        SetBackendHandle(TMenuItem(Source), 0);
      Clone := FItems[Source];
      TMenuItem(Source).RemoveFreeNotification(Clone);
      TWaylandMenuItem(Clone).FSource := nil;
      TWaylandMenuItem(Clone).FView := nil;
      Clone.OnClick := nil;
      Clone.TagObject := nil;
    end;
    FItems.Clear;
  finally
    Dec(GServiceObject.FUpdating);
  end;
end;

procedure TFireLinuxMainMenuView.Notification(AComponent: TComponent; Operation: TOperation);
begin
  inherited;
  if (Operation = opRemove) and ((AComponent = FModel) or (AComponent = FForm)) and (GServiceObject <> nil) then
    GServiceObject.Retire(Self, AComponent <> FModel);
end;

destructor TFireLinuxMainMenuView.Destroy;
begin
  FDestroying := True;
  if GServiceObject <> nil then
  begin
    GServiceObject.Forget(Self);
    Unbind(True);
  end;
  FItems.Free;
  inherited;
end;

procedure TFireLinuxMainMenuView.RefreshTimerTimer(Sender: TObject);
begin
  Sync;
end;

constructor TWaylandMenuService.Create(const Original: IFMXMenuService);
begin
  inherited Create;
  FOriginal := Original;
  FViews := TDictionary<Pointer, TFireLinuxMainMenuView>.Create;
  FRetired := TList<TFireLinuxMainMenuView>.Create;
  FLoops := TList<IMenuView>.Create;
end;

destructor TWaylandMenuService.Destroy;
var
  View: TFireLinuxMainMenuView;
begin
  for View in FViews.Values.ToArray do
    View.Free;
  for View in FRetired.ToArray do
    View.Free;
  FViews.Free;
  FRetired.Free;
  FLoops.Free;
  inherited;
end;

procedure TWaylandMenuService.Forget(View: TFireLinuxMainMenuView);
begin
  if View.FModel <> nil then
    FViews.Remove(View.FModel);
  FRetired.Remove(View);
end;

procedure TWaylandMenuService.Retire(View: TFireLinuxMainMenuView; ResetHandles: Boolean);
var
  Loop: IMenuView;
begin
  Forget(View);
  if (View.Root <> nil) and (View.Root.Captured <> nil) and View.IsChild(View.Root.Captured.GetObject) then
    View.Root.Captured := nil;
  View.RefreshTimer.OnTimer := nil;
  View.Visible := False;
  View.Unbind(ResetHandles);
  if FLoops.Count = 0 then
    View.Release
  else
  begin
    // End the nested native/FMХ menu loop first; Popup's finally block still owns the clones.
    for Loop in FLoops do
      Loop.Loop := False;
    View.Parent := nil; // A closing form must not free this frame before Popup unwinds.
    FRetired.Add(View);
    QueueCleanup;
  end;
end;

procedure TWaylandMenuService.QueueCleanup;
var
  Task: TThreadProcedure;
begin
  if FCleanupQueued then
    Exit;
  FCleanupQueued := True;
  Task :=
    procedure
    begin
      if GServiceObject <> Self then
        Exit;
      FCleanupQueued := False;
      Cleanup;
    end;
  TThread.ForceQueue(nil, Task);
end;

procedure TWaylandMenuService.Cleanup;
var
  View: TFireLinuxMainMenuView;
begin
  if FLoops.Count <> 0 then
    Exit;
  for View in FRetired.ToArray do
  begin
    FRetired.Remove(View);
    View.Release;
  end;
  for View in FViews.Values.ToArray do
    View.Sync;
  // A queued task can run during the same event pump as the arrow key.
  // Switch top-level menus only after the previous popup loop has returned.
  var Item := FNextPopup;
  FNextPopup := nil;
  if (Item <> nil) and LiveProxy(Item) and Item.Visible and Item.Enabled then
    OpenFromKeyboard(Item);
end;

function TWaylandMenuService.ViewOf(Item: TFmxObject): TFireLinuxMainMenuView;
begin
  Result := nil;
  if Item is TMainMenu then
    FViews.TryGetValue(TMainMenu(Item), Result)
  else if Item is TMenuItem then
    FViews.TryGetValue(TMenuItem(Item).MainMenu, Result);
end;

procedure TWaylandMenuService.OpenFromKeyboard(Item: TMenuItem);
begin
  // Popup enters a nested event loop. Consume the request only for this
  // child, so a later mouse-opened menu cannot inherit keyboard selection.
  FKeyboardParent := Item.View;
  try
    Item.Popup;
  finally
    FKeyboardParent := nil;
  end;
end;

procedure TWaylandMenuService.StartMenuLoop(const AView: IMenuView);
begin
  if AView = nil then
    Exit;
  FLoops.Add(AView);
  try
    if (FKeyboardParent <> nil) and (AView.ParentView = FKeyboardParent) then
    begin
      FKeyboardParent := nil;
      if AView.Selected = nil then
        SelectItem(AView, 1, True);
    end;
    // Keep TPlatformLinux's menu stack: it routes keyboard input to nested FMX menus.
    if FOriginal <> nil then
      FOriginal.StartMenuLoop(AView)
    else
    begin
      AView.Loop := True;
      while AView.Loop and not Application.Terminated do
        Application.HandleMessage;
    end;
  finally
    FLoops.Remove(AView);
    // FMX reuses the items when it builds the next popup view.
    AView.Selected := nil;
    QueueCleanup;
  end;
end;

function TWaylandMenuService.LiveProxy(Item: TMenuItem): Boolean;
var
  View: TFireLinuxMainMenuView;
  Clone: TMenuItem;
begin
  Result := False;
  for View in FViews.Values do
    for Clone in View.FItems.Values do
      if Pointer(Clone) = Pointer(Item) then
        Exit(True);
end;

function TWaylandMenuService.SelectItem(const View: IMenuView; Direction: Integer; Edge: Boolean): TMenuItem;
var
  I, Start, Count, Index: Integer;
  Item: TMenuItem;
begin
  Result := nil;
  Count := View.GetItemsCount;
  Start := -1;
  if not Edge then
    for I := 0 to Count - 1 do
      if View.GetItem(I) = View.Selected then
      begin
        Start := I;
        Break;
      end;
  if Edge or (Start < 0) then
    if Direction > 0 then
      Start := -1
    else
      Start := Count;
  for I := 1 to Count do
  begin
    Index := (Start + I * Direction + Count * 2) mod Count;
    if not (View.GetItem(Index) is TMenuItem) then
      Continue;
    Item := TMenuItem(View.GetItem(Index));
    if Item.Visible and Item.Enabled and not Item.IsSeparator then
    begin
      View.Selected := Item;
      Exit(Item);
    end;
  end;
end;

procedure ClickMenuCommand(Item: TMenuItem);
var
  Handler: TNotifyEvent;
begin
  // A command embedded in another item's style can disappear during its
  // own modal OnClick. TControl.Click reads Action again in its finally
  // block. Dispatch only plain, actionless style buttons directly.
  if (Item.ClassType = TMenuItem) and (Item.StyleName <> '') and
    (Item.ParentMenuItem <> nil) and not Item.AutoCheck and (Item.Action = nil) and
    Assigned(Item.OnClick) then
  begin
    Handler := Item.OnClick;
    if (Item.View <> nil) and (Item.View.Selected = Item) then
      Item.View.Selected := nil;
    Handler(Item);
  end
  else
    TMenuItemAccess(Item).Click;
end;

function TWaylandMenuService.KeyDown(Form: TCommonCustomForm; Key: Word; KeyChar: Char; Shift: TShiftState): Boolean;

  procedure Open(Item: TMenuItem);
  begin
    if Item = nil then
      Exit;
    if Item.ItemsCount > 0 then
    begin
      OpenFromKeyboard(Item);
      // TMenuItem.Popup clears the parent selection as it unwinds. Restore
      // keyboard focus only if the parent loop and its projected item survived.
      if (FLoops.Count > 0) and FLoops.Last.Loop and LiveProxy(Item) and
        (Item.View = FLoops.Last) and Item.Visible and Item.Enabled then
        FLoops.Last.Selected := Item;
    end
    else
    begin
      ClickMenuCommand(Item);
      for var Loop in FLoops do
        Loop.Loop := False;
    end;
  end;

var
  View, Parent: IMenuView;
  Item: TMenuItem;
  Frame: TFireLinuxMainMenuView;
  I, P, Direction: Integer;
  CommandKey: Word;
  Text: string;
  BareF10: Boolean;
begin
  Result := False;
  BareF10 := (Key = vkF10) and (Shift = []);
  if FLoops.Count = 0 then
  begin
    // A legacy model is not a form's TMainMenu, so FMX cannot dispatch its shortcuts.
    if not BareF10 then
      for Frame in FViews.Values do
        if (Frame.FForm = Form) and Frame.Visible and (Frame.FModel is TPopupMenu) then
        begin
          CommandKey := Key;
          TPopupMenu(Frame.FModel).DialogKey(CommandKey, Shift);
          if (Key <> 0) and (CommandKey = 0) then
            Exit(True);
        end;
    if not BareF10 and not ((Shift = [ssAlt]) and (KeyChar <> #0)) then
      Exit;
    for Frame in FViews.Values do
      if (Frame.FForm = Form) and Frame.Visible then
      begin
        Frame.Sync;
        View := Frame.MenuBar;
        Item := nil;
        if BareF10 then
          Item := SelectItem(View, 1, True)
        else
          for I := 0 to View.GetItemsCount - 1 do
          begin
            Text := TMenuItem(View.GetItem(I)).Text;
            P := 1;
            while P < Length(Text) do
            begin
              if Text[P] = '&' then
              begin
                if Text[P + 1] = '&' then
                  Inc(P)
                else if SameText(Text[P + 1], string(KeyChar)) then
                begin
                  Item := TMenuItem(View.GetItem(I));
                  Break;
                end;
              end;
              Inc(P);
            end;
            if Item <> nil then
              Break;
          end;
        if (Item <> nil) and Item.Enabled and Item.Visible then
        begin
          View.Selected := Item;
          Open(Item);
          Exit(True);
        end;
      end;
    Exit;
  end;
  View := FLoops.Last;
  if BareF10 then
  begin
    for View in FLoops do
      View.Loop := False;
    Exit(True);
  end;
  if Shift * [ssCtrl, ssAlt, ssCommand] <> [] then
  begin
    // A mouse-opened popup can have no selected child yet.
    Item := View.Selected;
    if (Item = nil) and (View.ParentView <> nil) then
      Item := View.ParentView.Selected;
    if Item is TWaylandMenuItem then
    begin
      Frame := TWaylandMenuItem(Item).FView;
      if (Frame <> nil) and (Frame.FModel <> nil) then
      begin
        CommandKey := Key;
        if Frame.FModel is TMainMenu then
          TMainMenu(Frame.FModel).DialogKey(CommandKey, Shift)
        else
          TPopupMenu(Frame.FModel).DialogKey(CommandKey, Shift);
        if CommandKey = 0 then
        begin
          for View in FLoops do
            View.Loop := False;
          Exit(True);
        end;
      end;
    end;
    Exit;
  end;
  Result := True;
  case Key of
    vkEscape:
      View.Loop := False;
    vkUp:
      SelectItem(View, -1);
    vkDown:
      SelectItem(View, 1);
    vkHome:
      SelectItem(View, 1, True);
    vkEnd:
      SelectItem(View, -1, True);
    vkReturn, vkSpace:
      Open(View.Selected);
    vkLeft, vkRight:
      begin
        Item := View.Selected;
        if (Key = vkRight) and (Item <> nil) and (Item.ItemsCount > 0) then
          Open(Item)
        else
        begin
          Parent := View.ParentView;
          if (Parent <> nil) and Parent.IsMenuBar then
          begin
            Direction := 1;
            if Key = vkLeft then
              Direction := -1;
            FNextPopup := SelectItem(Parent, Direction);
            View.Loop := False;
          end
          else if Key = vkLeft then
            View.Loop := False;
        end;
      end;
  else
    Result := False;
  end;
end;

function TWaylandMenuService.ShortCutToText(ShortCut: TShortCut): string;
begin
  Result := FMX.Helpers.Linux.ShortCutToText(ShortCut);
end;

procedure TWaylandMenuService.ShortCutToKey(ShortCut: TShortCut; var Key: Word; var Shift: TShiftState);
begin
  FMX.Helpers.Linux.ShortCutToKey(ShortCut, Key, Shift);
end;

function TWaylandMenuService.TextToShortCut(Text: string): Integer;
begin
  Result := FMX.Helpers.Linux.TextToShortCut(Text);
end;

procedure TWaylandMenuService.CreateOSMenu(AForm: TCommonCustomForm; const AMenu: IItemsContainer);
var
  Model: TFmxObject;
  View: TFireLinuxMainMenuView;
begin
  if (FUpdating > 0) or (AMenu = nil) or (AForm = nil) then
    Exit;
  Model := AMenu.GetObject;
  if not ((Model is TMainMenu) or (Model is TPopupMenu)) then
    Exit;
  if [csLoading, csDestroying, csDesigning] * AForm.ComponentState <> [] then
    Exit;
  if csDestroying in Model.ComponentState then
    Exit;
  if FViews.TryGetValue(Model, View) then
  begin
    if View.FForm = AForm then
    begin
      View.RequestRebuild;
      View.Sync;
      Exit;
    end;
    Retire(View, True);
  end;
  View := TFireLinuxMainMenuView.Create(nil);
  FViews.Add(Model, View);
  try
    View.Bind(AForm, Model);
  except
    View.Free;
    raise;
  end;
end;

procedure TWaylandMenuService.UpdateMenuItem(const AItem: IItemsContainer; AChange: TMenuItemChanges);
var
  View: TFireLinuxMainMenuView;
begin
  if (FUpdating > 0) or (AItem = nil) then
    Exit;
  View := ViewOf(AItem.GetObject);
  if View <> nil then
    View.Sync;
end;

procedure TWaylandMenuService.DestroyMenuItem(const AItem: IItemsContainer);
var
  View: TFireLinuxMainMenuView;
begin
  if (FUpdating > 0) or (AItem = nil) then
    Exit;
  View := ViewOf(AItem.GetObject);
  if View = nil then
    Exit;
  if AItem.GetObject is TMainMenu then
    Retire(View, False)
  else
    View.RequestRebuild;
end;

function TWaylandMenuService.IsMenuBarOnWindowBorder: Boolean;
begin
  Result := False;
end;

procedure TWaylandMenuService.UpdateMenuBar;
begin
  Cleanup;
end;

procedure InstallWaylandMenuService;
var
  Original: IFMXMenuService;
begin
  if GService <> nil then
    Exit;
  if not TPlatformServices.Current.SupportsPlatformService(IFMXMenuService, Original) then
    Exit;
  GServiceObject := TWaylandMenuService.Create(Original);
  GService := GServiceObject;
  TPlatformServices.Current.RemovePlatformService(IFMXMenuService);
  TPlatformServices.Current.AddPlatformService(IFMXMenuService, GService);
end;

procedure RefreshLegacyMenu(Form: TCommonCustomForm; Model: TPopupMenu; Rebuild: Boolean);
var
  View: TFireLinuxMainMenuView;
begin
  if (GServiceObject = nil) or (Model = nil) then
    Exit;
  if not GServiceObject.FViews.TryGetValue(Model, View) then
    GServiceObject.CreateOSMenu(Form, Model)
  else if Rebuild then
    View.RequestRebuild
  else
    View.Sync;
end;

procedure RemoveLegacyMenu(Model: TPopupMenu);
var
  View: TFireLinuxMainMenuView;
begin
  if (GServiceObject <> nil) and GServiceObject.FViews.TryGetValue(Model, View) then
    GServiceObject.Retire(View, False);
end;

procedure InitializeMenus;
begin
  if Assigned(GPreviousInit) then
    GPreviousInit;
  // Core platform services are registered after this unit's initialization in the FMUX dependency cycle.
  // Install before forms read their TMainMenu/TMenuItem fields and cache IFMXMenuService.
  InstallWaylandMenuService;
end;

function WaylandMainMenuBar(Model: TMainMenu): TMenuBar;
var
  View: TFireLinuxMainMenuView;
begin
  Result := nil;
  if (GServiceObject <> nil) and GServiceObject.FViews.TryGetValue(Model, View) then
    Result := View.MenuBar;
end;

// FMXLinux's FmuxMotion calls CheckMenuClick and then MouseDown on the
// same popup. A synchronous Click can run ShowModal and free that form
// before MouseDown. Consume menu commands here, just like keyboard activation.
function HandlePopupMenuPress(const ScreenPos: TPointF): Boolean;
var
  View: IMenuView;
  Hit: IControl;
  Item: TMenuItemAccess;
begin
  Result := False;
  if (GServiceObject = nil) or (GServiceObject.FLoops.Count = 0) then
    Exit;
  try
    View := GServiceObject.FLoops.Last;
    Hit := View.ObjectAtPoint(ScreenPos);
    if (Hit = nil) or not (Hit.GetObject is TMenuItem) then
      Exit;
    Item := TMenuItemAccess(Hit.GetObject);
    Hit := nil;
    // Leave submenu tracking and other popup controls to FMX.
    if Item.ItemsCount > 0 then
      Exit;
    Result := True;
    if not Item.Enabled or Item.IsSeparator then
      Exit;
    ClickMenuCommand(Item);
    // The menu loops own their views until StartMenuLoop returns.
    // The popup form and the clicked style object may already be gone.
    while View <> nil do
    begin
      View.Loop := False;
      View.Selected := nil;
      View := View.ParentView;
    end;
  except
    Result := True;
    Application.HandleException(nil);
  end;
end;

function HandleWaylandMenuKey(Form: TCommonCustomForm; Key: Word; KeyChar: Char; Shift: TShiftState): Boolean;
begin
  Result := HandleMainMenuKey(Form, Key, KeyChar, Shift);
end;

function HandleMainMenuKey(Form: TCommonCustomForm; Key: Word; KeyChar: Char; Shift: TShiftState): Boolean;
begin
  Result := (GServiceObject <> nil) and GServiceObject.KeyDown(Form, Key, KeyChar, Shift);
end;

initialization
  GPreviousInit := TProcedure(InitProc);
  InitProc := @InitializeMenus;

finalization
  if InitProc = @InitializeMenus then
    InitProc := @GPreviousInit;
  if TPlatformServices.Current <> nil then
    TPlatformServices.Current.RemovePlatformService(IFMXMenuService);
  GService := nil;
  GServiceObject := nil;

end.

