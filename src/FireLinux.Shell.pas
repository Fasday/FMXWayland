{ Desktop integration shared by the Wayland and X11 FMUX adapters. }
unit FireLinux.Shell;

interface

procedure AssignShellApi;

implementation

uses
  System.SysUtils, System.Classes, System.Types, System.IOUtils, System.Math,
  System.IniFiles, System.Generics.Collections, System.SyncObjs, FMUX.Api,
  FireLinux.Cairo, FireLinux.CairoApi, FireLinux.Mime, FireLinux.Log;

const
  MaxIconSize = 1024;

type
  TIconDirectory = record
    Path: string;
    Theme, MinSize, MaxSize: Integer;
  end;

  TIconThemes = class
  private
    FRoots, FVisited: TStringList;
    FDirectories: TList<TIconDirectory>;
    FCache: TDictionary<string, string>;
    procedure AddTheme(const Name: string);
  public
    constructor Create(const DataDirs: TStrings);
    destructor Destroy; override;
    function FindIcon(const Name: string; Size: Integer): string;
  end;

var
  Lock: TCriticalSection;
  Types: TFileTypes;
  Themes: TIconThemes;
  MimeStrings: TStringList;

function Spawn(const ProgramName, Target: UTF8String; UseOpen: Boolean): Boolean;
const
  GSpawnSearchPath = 4;
var
  Args: array[0..3] of PAnsiChar;
  Error: Pointer;
begin
  Args[0] := PAnsiChar(ProgramName);
  Args[1] := PAnsiChar(Target);
  Args[2] := nil;
  if UseOpen then
  begin
    Args[1] := 'open';
    Args[2] := PAnsiChar(Target);
  end;
  Args[3] := nil;
  Error := nil;
  // No shell, no synchronous wait for the viewer, GLib reaps the child.
  Result := g_spawn_async(nil, @Args[0], nil, GSpawnSearchPath, nil, nil, nil, @Error) <> 0;
  if Error <> nil then
    g_error_free(Error);
end;

procedure Launch(const Target: string);
var
  Arg: UTF8String;
begin
  LoadGLib;
  Arg := UTF8String(Target);
  if not Spawn('gio', Arg, True) and not Spawn('xdg-open', Arg, False) then
    WlLogOnce('shell-open', 'Cannot start gio open or xdg-open');
end;

procedure OpenFile(FileName: PChar); cdecl;
var
  Path: string;
begin
  try
    if (FileName = nil) or (FileName^ = #0) then
      Exit;
    Path := ExpandFileName(string(FileName));
    if FileExists(Path) or DirectoryExists(Path) then
      Launch(Path);
  except
    on E: Exception do
      WlLogOnce('shell-file', E.Message);
  end;
end;

function HasScheme(const Url: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  if (Url = '') or not CharInSet(Url[1], ['a'..'z', 'A'..'Z']) then
    Exit;
  for I := 2 to Length(Url) do
    if Url[I] = ':' then
      Exit(I < Length(Url))
    else if not CharInSet(Url[I], ['a'..'z', 'A'..'Z', '0'..'9', '+', '-', '.']) then
      Exit;
end;

procedure OpenUrl(Url: PChar); cdecl;
var
  S: string;
  C: Char;
begin
  try
    S := string(Url);
    if not HasScheme(S) then
      Exit;
    for C in S do
      if (Ord(C) < 32) or (Ord(C) = 127) then
        Exit;
    Launch(S);
  except
    on E: Exception do
      WlLogOnce('shell-url', E.Message);
  end;
end;

function IniValue(const FileName, Section, Key: string): string;
var
  Ini: TMemIniFile;
begin
  Result := '';
  if not FileExists(FileName) then
    Exit;
  Ini := TMemIniFile.Create(FileName, TEncoding.UTF8);
  try
    Result := Ini.ReadString(Section, Key, '').Trim(['"', ' ']);
  finally
    Ini.Free;
  end;
end;

constructor TIconThemes.Create(const DataDirs: TStrings);
var
  Dir, Config, Theme: string;
  KDE: Boolean;
begin
  inherited Create;
  FRoots := TStringList.Create;
  FVisited := TStringList.Create;
  FVisited.CaseSensitive := True;
  FDirectories := TList<TIconDirectory>.Create;
  FCache := TDictionary<string, string>.Create;
  FRoots.Add(GetEnvironmentVariable('HOME') + '/.icons/');
  for Dir in DataDirs do
    FRoots.Add(Dir + '/icons/');
  Config := GetEnvironmentVariable('XDG_CONFIG_HOME');
  if not Config.StartsWith('/') then
    Config := GetEnvironmentVariable('HOME') + '/.config';
  KDE := GetEnvironmentVariable('XDG_CURRENT_DESKTOP').ToUpper.Contains('KDE');
  Theme := GetEnvironmentVariable('FIRELINUX_ICON_THEME');
  if (Theme = '') and KDE then
    Theme := IniValue(Config + '/kdeglobals', 'Icons', 'Theme');
  if Theme = '' then
    Theme := IniValue(Config + '/gtk-3.0/settings.ini', 'Settings', 'gtk-icon-theme-name');
  if (Theme = '') and KDE then
    Theme := 'breeze';
  if (Theme = '') and GetEnvironmentVariable('XDG_CURRENT_DESKTOP').ToLower.Contains('ubuntu') then
    Theme := 'Yaru';
  AddTheme(Theme);
  AddTheme('Adwaita');
  AddTheme('hicolor');
end;

destructor TIconThemes.Destroy;
begin
  FCache.Free;
  FDirectories.Free;
  FVisited.Free;
  FRoots.Free;
  inherited;
end;

procedure TIconThemes.AddTheme(const Name: string);
var
  Root, Index, Section, Parent, Parents, Kind, Context: string;
  Ini: TMemIniFile;
  Sections: TStringList;
  D: TIconDirectory;
  Size, Scale, Threshold: Integer;
begin
  if (Name = '') or Name.Contains('/') or (Name = '..') or (FVisited.Count >= 32) or
    (FVisited.IndexOf(Name) >= 0) then
    Exit;
  D.Theme := FVisited.Add(Name);
  Parents := '';
  for Root in FRoots do
  begin
    Index := Root + Name + '/index.theme';
    if not FileExists(Index) then
      Continue;
    Ini := TMemIniFile.Create(Index, TEncoding.UTF8);
    try
      Parents := Ini.ReadString('Icon Theme', 'Inherits', '');
      Sections := TStringList.Create;
      try
        Ini.ReadSections(Sections);
        for Section in Sections do
        begin
          Context := Ini.ReadString(Section, 'Context', '');
          if ((Context <> '') and not SameText(Context, 'MimeTypes') and not SameText(Context, 'Places')) or
            Section.Contains('..') or Section.StartsWith('/') then
            Continue;
          Size := Ini.ReadInteger(Section, 'Size', 0);
          if not InRange(Size, 1, 8192) then
            Continue;
          Scale := EnsureRange(Ini.ReadInteger(Section, 'Scale', 1), 1, 16);
          Kind := Ini.ReadString(Section, 'Type', 'Threshold');
          D.MinSize := Size;
          D.MaxSize := Size;
          if SameText(Kind, 'Scalable') then
          begin
            D.MinSize := EnsureRange(Ini.ReadInteger(Section, 'MinSize', Size), 1, Size);
            D.MaxSize := EnsureRange(Ini.ReadInteger(Section, 'MaxSize', Size), Size, 8192);
          end
          else if SameText(Kind, 'Threshold') then
          begin
            Threshold := EnsureRange(Ini.ReadInteger(Section, 'Threshold', 2), 0, Size);
            Dec(D.MinSize, Threshold);
            Inc(D.MaxSize, Threshold);
          end;
          D.MinSize := D.MinSize * Scale;
          D.MaxSize := D.MaxSize * Scale;
          D.Path := Name + '/' + Section + '/';
          FDirectories.Add(D);
        end;
      finally
        Sections.Free;
      end;
    finally
      Ini.Free;
    end;
    Break;
  end;
  for Parent in Parents.Split([',', ';']) do
    AddTheme(Parent.Trim);
end;

function TIconThemes.FindIcon(const Name: string; Size: Integer): string;
const
  Extensions: array[0..2] of string = ('.png', '.svg', '.xpm');
var
  D: TIconDirectory;
  Distance, Best, Theme: Integer;
  Key, Root, Ext, FileName: string;
begin
  Key := Name + ':' + Size.ToString;
  if FCache.TryGetValue(Key, Result) then
    Exit;
  Result := '';
  Best := MaxInt;
  Theme := -1;
  for D in FDirectories do
  begin
    if (Theme >= 0) and (D.Theme <> Theme) then
      Break;
    Distance := Max(0, Max(D.MinSize - Size, Size - D.MaxSize));
    if Distance >= Best then
      Continue;
    for Root in FRoots do
    begin
      for Ext in Extensions do
      begin
        FileName := Root + D.Path + Name + Ext;
        if FileExists(FileName) then
        begin
          Theme := D.Theme;
          Best := Distance;
          Result := FileName;
          Break;
        end;
      end;
      if Best = Distance then
        Break;
    end;
    if Best = 0 then
      Break;
  end;
  if FCache.Count >= 4096 then
    FCache.Clear;
  FCache.Add(Key, Result);
end;

function ResolveType(const Path: string): string;
var
  Dirs: TStringList;
begin
  if Types = nil then
  begin
    Dirs := XdgDataDirs;
    try
      Types := TFileTypes.Create(Dirs);
    finally
      Dirs.Free;
    end;
  end;
  Result := Types.MimeType(Path);
end;

function GetFileType(FileName: PChar): PChar; cdecl;
var
  Mime: string;
  I: Integer;
begin
  Result := nil;
  if (FileName = nil) or (FileName^ = #0) then
    Exit;
  try
    Lock.Acquire;
    try
      Mime := ResolveType(string(FileName));
      if Mime = '' then
        Exit;
      // The ABI has no string-release callback. Return a borrowed stable
      // address, including across calls from another thread.
      if not MimeStrings.Find(Mime, I) then
        I := MimeStrings.Add(Mime);
      Result := PChar(MimeStrings[I]);
    finally
      Lock.Release;
    end;
  except
    on E: Exception do
      WlLogOnce('shell-type', E.Message);
  end;
end;

function LoadIcon(const Path: string; Size: Integer): Pointer;
var
  Pixels: TBytes;
  W, H: Integer;
  Source: TFmuxBitmap;
  Bitmap: PFmuxBitmap;
  Context: Pointer;
  Scale: Single;
  Dest: TRectF;
begin
  Result := nil;
  if TFile.GetSize(Path) > 4 * 1024 * 1024 then
    Exit;
  if not DecodeBitmapBytes(TFile.ReadAllBytes(Path), 4096 * 4096, W, H, Pixels) or
    (W <= 0) or (H <= 0) then
    Exit;
  Source.Width := W;
  Source.Height := H;
  Source.Data := Pointer(Pixels);
  Source.OwnsData := False;
  Bitmap := FmuxBitmapCreate(Size, Size, nil);
  try
    Scale := Size / Max(W, H);
    Dest := RectF(0, 0, W * Scale, H * Scale);
    Dest.Offset((Size - Dest.Width) / 2, (Size - Dest.Height) / 2);
    Context := CreateCairoFrame(Bitmap.Data, Size, Size, Size * 4, 1);
    try
      CairoDrawBitmap(Context, @Source, RectF(0, 0, W, H), Dest, 1, False);
    finally
      DestroyCairoFrame(Context);
    end;
    Result := Bitmap;
  except
    FmuxBitmapDestroy(Bitmap);
    raise;
  end;
end;

function GetFileIcon(FileName: PChar; Size: Integer): Pointer; cdecl;
var
  Mime, Name: string;
  Names: TArray<string>;
  Dirs: TStringList;

  function TryIcon(const IconName: string): Pointer;
  var
    Path: string;
  begin
    Lock.Acquire;
    try
      Path := Themes.FindIcon(IconName, Size);
    finally
      Lock.Release;
    end;
    Result := nil;
    if Path = '' then
      Exit;
    try
      Result := LoadIcon(Path, Size);
    except
      on E: Exception do
        WlLogOnce('shell-decode', E.Message);
    end;
  end;

begin
  Result := nil;
  if (FileName = nil) or (FileName^ = #0) or not InRange(Size, 1, MaxIconSize) then
    Exit;
  try
    Lock.Acquire;
    try
      Mime := ResolveType(string(FileName));
      if Mime = '' then
        Exit;
      if Themes = nil then
      begin
        Dirs := XdgDataDirs;
        try
          Themes := TIconThemes.Create(Dirs);
        finally
          Dirs.Free;
        end;
      end;
      Names := Types.IconNames(Mime);
    finally
      Lock.Release;
    end;
    // A theme may contain an unreadable image or require a missing SVG loader.
    for Name in Names do
    begin
      Result := TryIcon(Name);
      if Result = nil then
        Result := TryIcon(Name + '-symbolic');
      if Result <> nil then
        Exit;
    end;
  except
    on E: Exception do
      WlLogOnce('shell-icon', E.Message);
  end;
end;

procedure AssignShellApi;
begin
  FMUX.Api.FmuxOpenFile := OpenFile;
  FMUX.Api.FmuxOpenUrl := OpenUrl;
  FMUX.Api.FmuxGetFileType := GetFileType;
  FMUX.Api.FmuxGetFileIcon := GetFileIcon;
end;

initialization
  Lock := TCriticalSection.Create;
  MimeStrings := TStringList.Create;
  MimeStrings.Sorted := True;
  MimeStrings.CaseSensitive := True;

finalization
  Themes.Free;
  Types.Free;
  MimeStrings.Free;
  Lock.Free;

end.

