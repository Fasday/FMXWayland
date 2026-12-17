{ FMUX menu ABI for both Linux backends. All calls run on the FMX thread. }
unit FireLinux.LegacyMenus;

interface

uses
  FMUX.Api;

procedure AssignLegacyMenuApi;

procedure RegisterMenuWindow(Wnd: Pointer; const Info: TFmuxCreateStruct);

procedure UnregisterMenuWindow(Wnd: Pointer);

implementation

uses
  System.Classes, System.SysUtils, System.Generics.Collections, System.UITypes,
  FMX.Types, FMX.Forms, FMX.Menus, FireLinux.Menus;

type
  TLegacyWindow = class;

  TLegacyItem = class;

  // TMainMenu is a process singleton in FMX. A private TPopupMenu supplies
  // the same IItemsContainer without replacing the application's menu.
  TLegacyMenu = class(TPopupMenu)
    Window: TLegacyWindow;
    Host: TLegacyItem;
  end;

  TLegacyItem = class(TMenuItem)
  private
    Container, Submenu: TLegacyMenu;
    Callback: TFmuxMenuClick;
    UserData: Pointer;
    procedure Apply(const Info: TFmuxMenuItem);
    procedure Invoke(Sender: TObject);
  public
    procedure DialogKey(var Key: Word; Shift: TShiftState); override;
  end;

  TLegacyWindow = class
    Data: Pointer;
    MenuAdded: TFmuxMenuAdded;
    Main: TLegacyMenu;
    Handles: TList<Pointer>;
    procedure Refresh(Structural: Boolean);
    procedure Clear;
    destructor Destroy; override;
  end;

var
  Windows: TObjectDictionary<Pointer, TLegacyWindow>;
  Objects: TDictionary<Pointer, TFmxObject>;
  Serial: NativeUInt;

function NewHandle(Obj: TFmxObject): Pointer;
begin
  // Never dereference a caller-provided pointer or reuse a freed object's address.
  Inc(Serial);
  Result := Pointer(Serial);
  Objects.Add(Result, Obj);
end;

function Lookup(Handle: Pointer): TFmxObject;
begin
  if (Objects = nil) or not Objects.TryGetValue(Handle, Result) then
    Result := nil;
end;

procedure TLegacyItem.Apply(const Info: TFmuxMenuItem);
begin
  Callback := Info.Click;
  UserData := Info.Data;
  Text := string(Info.Text);
  ShortCut := TShortCut(Info.ShortCut);
  Visible := Info.Visible;
  Enabled := Info.Visible;
  RadioItem := Info.Radio;
  IsChecked := Info.Checked;
  OnClick := Invoke;
end;

procedure TLegacyItem.DialogKey(var Key: Word; Shift: TShiftState);
begin
  // FMX traverses children of a disabled menu item for shortcuts.
  if Visible and Enabled then
    inherited;
end;

procedure TLegacyItem.Invoke(Sender: TObject);
begin
  if Visible and Enabled and not IsSeparator and Assigned(Callback) then
    Callback(UserData);
end;

procedure TLegacyWindow.Refresh(Structural: Boolean);
var
  I: Integer;
begin
  if Main = nil then
    Exit;
  for I := 0 to Screen.FormCount - 1 do
    if Pointer(Screen.Forms[I]) = Data then
    begin
      RefreshLegacyMenu(Screen.Forms[I], Main, Structural);
      Break;
    end;
end;

procedure TLegacyWindow.Clear;
var
  Handle: Pointer;
  Obj: TFmxObject;
begin
  if Main <> nil then
    RemoveLegacyMenu(Main);
  Main := nil;
  // The ABI has no individual destroy operation. Menus own attached
  // children through FMX parenting, including the children moved to a host.
  for Handle in Handles do
  begin
    Obj := Lookup(Handle);
    if Obj is TLegacyItem then
    begin
      TLegacyItem(Obj).Callback := nil;
      TLegacyItem(Obj).UserData := nil;
      TLegacyItem(Obj).OnClick := nil;
      TLegacyItem(Obj).TagObject := nil;
    end;
  end;
  for Handle in Handles do
  begin
    Obj := Lookup(Handle);
    Objects.Remove(Handle);
    if Obj is TLegacyMenu then
      Obj.Release;
  end;
  Handles.Clear;
end;

destructor TLegacyWindow.Destroy;
begin
  Clear;
  Handles.Free;
  inherited;
end;

procedure RegisterMenuWindow(Wnd: Pointer; const Info: TFmuxCreateStruct);
var
  Window: TLegacyWindow;
begin
  if Info.Popup then
    Exit;
  Window := TLegacyWindow.Create;
  Window.Handles := TList<Pointer>.Create;
  Window.Data := Info.Data;
  Window.MenuAdded := Info.MenuAdded;
  Windows.Add(Wnd, Window);
end;

procedure UnregisterMenuWindow(Wnd: Pointer);
begin
  if Windows <> nil then
    Windows.Remove(Wnd);
end;

function CreateMenu(Wnd: Pointer): Pointer; cdecl;
var
  Window: TLegacyWindow;
  Menu: TLegacyMenu;
begin
  if not Windows.TryGetValue(Wnd, Window) then
    Exit(nil);
  Menu := TLegacyMenu.Create(nil);
  Menu.Window := Window;
  Result := NewHandle(Menu);
  Window.Handles.Add(Result);
end;

function CreateMainMenu(Wnd: Pointer): Pointer; cdecl;
var
  Window: TLegacyWindow;
begin
  if not Windows.TryGetValue(Wnd, Window) then
    Exit(nil);
  if Window.Main <> nil then
    Window.Clear;
  Result := CreateMenu(Wnd);
  Window.Main := TLegacyMenu(Lookup(Result));
  Window.Refresh(True);
  if Assigned(Window.MenuAdded) then
    Window.MenuAdded(Window.Data);
end;

function CreateMenuItem(Info: PFmuxMenuItem): Pointer; cdecl;
var
  Item: TLegacyItem;
begin
  if Info = nil then
    Exit(nil);
  Item := TLegacyItem.Create(nil);
  try
    Item.Apply(Info^);
    Result := NewHandle(Item);
  except
    Item.Free;
    raise;
  end;
end;

function UpdateMenuItem(Handle: Pointer; Info: PFmuxMenuItem): Pointer; cdecl;
var
  Item: TLegacyItem;
begin
  if (Info = nil) or not (Lookup(Handle) is TLegacyItem) then
    Exit(nil);
  Item := TLegacyItem(Lookup(Handle));
  Item.Apply(Info^);
  if Item.Container <> nil then
    Item.Container.Window.Refresh(False);
  Result := Handle;
end;

procedure MenuAddItem(MenuHandle, ItemHandle: Pointer); cdecl;
var
  Menu: TLegacyMenu;
  Item: TLegacyItem;
begin
  if not (Lookup(MenuHandle) is TLegacyMenu) or not (Lookup(ItemHandle) is TLegacyItem) then
    Exit;
  Menu := TLegacyMenu(Lookup(MenuHandle));
  Item := TLegacyItem(Lookup(ItemHandle));
  if Item.Container <> nil then
    Exit;
  Item.Container := Menu;
  Menu.Window.Handles.Add(ItemHandle);
  if Menu.Host = nil then
    Menu.AddObject(Item)
  else
    Menu.Host.AddObject(Item);
  Menu.Window.Refresh(True);
end;

procedure SetSubmenu(ItemHandle, MenuHandle: Pointer); cdecl;
var
  Menu, Ancestor: TLegacyMenu;
  Item: TLegacyItem;
begin
  if not (Lookup(ItemHandle) is TLegacyItem) then
    Exit;
  Item := TLegacyItem(Lookup(ItemHandle));
  if Item.Container = nil then
    Exit;
  Menu := nil;
  if MenuHandle <> nil then
  begin
    if not (Lookup(MenuHandle) is TLegacyMenu) then
      Exit;
    Menu := TLegacyMenu(Lookup(MenuHandle));
    if (Menu.Window <> Item.Container.Window) or (Menu.Host <> nil) or (Menu.Window.Main = Menu) then
      Exit;
    Ancestor := Item.Container;
    while Ancestor <> nil do
    begin
      if Ancestor = Menu then
        Exit;
      if Ancestor.Host = nil then
        Break;
      Ancestor := Ancestor.Host.Container;
    end;
  end;
  if Item.Submenu <> nil then
  begin
    while Item.ItemsCount > 0 do
      Item.Submenu.AddObject(Item.Items[0]);
    Item.Submenu.Host := nil;
  end;
  Item.Submenu := Menu;
  if Menu <> nil then
  begin
    Menu.Host := Item;
    while Menu.ItemsCount > 0 do
      Item.AddObject(Menu.Items[0]);
  end;
  Item.Container.Window.Refresh(True);
end;

procedure AssignLegacyMenuApi;
begin
  FMUX.Api.FmuxCreateMainMenu := CreateMainMenu;
  FMUX.Api.FmuxCreateMenu := CreateMenu;
  FMUX.Api.FmuxCreateMenuItem := CreateMenuItem;
  FMUX.Api.FmuxMenuAddItem := MenuAddItem;
  FMUX.Api.FmuxSetSubmenu := SetSubmenu;
  FMUX.Api.FmuxUpdateMenuItem := UpdateMenuItem;
end;

initialization
  Windows := TObjectDictionary<Pointer, TLegacyWindow>.Create([doOwnsValues]);
  Objects := TDictionary<Pointer, TFmxObject>.Create;

finalization
  FreeAndNil(Windows);
  // Only items never handed to a menu can remain here.
  for var Obj in Objects.Values do
    Obj.Free;
  FreeAndNil(Objects);

end.

