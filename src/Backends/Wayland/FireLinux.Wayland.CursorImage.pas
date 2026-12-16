{ Wayland does not expose the compositor's cursor pixels. Resolve the first
  frame of our requested Xcursor theme and nominal size, including inherited themes. }
unit FireLinux.Wayland.CursorImage;

interface

uses
  FireLinux.Wayland.Platform;

function WindowCursorImage(Display: TWlDisplay; var HotX, HotY: Integer): Pointer;

implementation

uses
  System.Classes, System.SysUtils, System.Math, System.IOUtils, System.UITypes,
  FireLinux.Desktop, FireLinux.Wayland.Cursor;

function LoadImage(const Path: string; Size: Integer; var HotX, HotY: Integer): Pointer;
const
  ImageType = $FFFD0002;
type
  THeader = packed record
    Magic, Header, Version, Count: Cardinal;
  end;

  TEntry = packed record
    Kind, Nominal, Offset: Cardinal;
  end;

  TImage = packed record
    Header, Kind, Nominal, Version, Width, Height, X, Y, Delay: Cardinal;
  end;
var
  F: TFileStream;
  H: THeader;
  E, Best: TEntry;
  Img: TImage;
  I, Distance: Integer;
  Data: TBytes;
begin
  Result := nil;
  if not FileExists(Path) then
    Exit;
  F := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  try
    if (F.Size < SizeOf(H)) or (F.Size > 64 * 1024 * 1024) then
      Exit;
    F.ReadBuffer(H, SizeOf(H));
    if (H.Magic <> $72756358) or (H.Header < SizeOf(H)) or (H.Count > 8192) or
      (Int64(H.Header) + H.Count * SizeOf(E) > F.Size) then
      Exit;
    F.Position := H.Header;
    Distance := MaxInt;
    for I := 1 to Integer(H.Count) do
    begin
      F.ReadBuffer(E, SizeOf(E));
      if (E.Kind <> ImageType) or (E.Nominal > 32768) then
        Continue;
      if Abs(Integer(E.Nominal) - Size) < Distance then
      begin
        Best := E;
        Distance := Abs(Integer(E.Nominal) - Size);
      end;
    end;
    if (Distance = MaxInt) or (Int64(Best.Offset) + SizeOf(Img) > F.Size) then
      Exit;
    F.Position := Best.Offset;
    F.ReadBuffer(Img, SizeOf(Img));
    if (Img.Kind <> ImageType) or (Img.Nominal <> Best.Nominal) or (Img.Header < SizeOf(Img)) or
      (Img.Width > 2048) or (Img.Height > 2048) or (Img.X >= Img.Width) or (Img.Y >= Img.Height) or
      (Int64(Best.Offset) + Img.Header + Img.Width * Img.Height * 4 > F.Size) then
      Exit;
    F.Position := Best.Offset + Img.Header;
    SetLength(Data, Img.Width * Img.Height * 4);
    F.ReadBuffer(Data[0], Length(Data));
    Result := CopyFrame(Img.Width, Img.Height, @Data[0]);
    HotX := Img.X;
    HotY := Img.Y;
  finally
    F.Free;
  end;
end;

function WindowCursorImage(Display: TWlDisplay; var HotX, HotY: Integer): Pointer;
var
  Roots, Names: TArray<string>;
  Theme, Search, Home: string;
  Cursor, Size: Integer;
  C: Pwl_cursor;
  Seen: TStringList;
  X, Y: Integer;

  function FindTheme(const Name: string): Pointer;
  var
    Dir, Base, FileName, Line, Parent, Icon: string;
    Parents: TArray<string>;
  begin
    Result := nil;
    if (Name = '') or (Name = '.') or (Name = '..') or Name.Contains('/') or
      (Seen.Count >= 32) or (Seen.IndexOf(Name) >= 0) then
      Exit;
    Seen.Add(Name);
    for Dir in Roots do
    begin
      if not Dir.StartsWith('/') then
        Continue;
      Base := IncludeTrailingPathDelimiter(Dir) + Name + '/';
      for Icon in Names do
      begin
        Result := LoadImage(Base + 'cursors/' + Icon, Size, X, Y);
        if Result <> nil then
          Exit;
      end;
      FileName := Base + 'index.theme';
      if (Parents = nil) and FileExists(FileName) then
        for Line in TFile.ReadAllLines(FileName, TEncoding.UTF8) do
          if Line.StartsWith('Inherits=') then
          begin
            Parents := Line.Substring(9).Split([',', ';']);
            Break;
          end;
    end;
    for Parent in Parents do
    begin
      Result := FindTheme(Parent.Trim);
      if Result <> nil then
        Exit;
    end;
  end;

begin
  HotX := 0;
  HotY := 0;
  Result := nil;
  Cursor := Display.CurrentCursor;
  if Cursor = crNone then
    Exit;
  Names := CursorNames(Cursor);
  Size := EnsureRange(StrToIntDef(GetEnvironmentVariable('XCURSOR_SIZE'), 24), 1, 512);
  C := Display.ThemeCursor(Cursor);
  if C <> nil then
    Size := Max(C.images[0].width, C.images[0].height);
  Home := GetEnvironmentVariable('HOME');
  Search := GetEnvironmentVariable('XCURSOR_PATH');
  if Search = '' then
    Search := Home + '/.icons:' + Home + '/.local/share/icons:/usr/local/share/icons:/usr/share/icons:/usr/share/pixmaps';
  Roots := Search.Replace('~/', Home + '/').Split([':']);
  Theme := GetEnvironmentVariable('XCURSOR_THEME');
  Seen := TStringList.Create;
  try
    try
      Result := FindTheme(Theme);
      if Result = nil then
        Result := FindTheme('default');
      if Result = nil then
        Result := FindTheme('Adwaita');
      if Result <> nil then
      begin
        HotX := X;
        HotY := Y;
      end;
    except
      on E: EStreamError do
        Result := nil;
      on E: EInOutError do
        Result := nil;
    end;
  finally
    Seen.Free;
  end;
end;

end.

