unit FireLinux.FontManager;

interface

procedure AssignFontApi;

implementation

uses
  System.Classes, System.Hash, System.SysUtils, System.Types, System.UITypes,
  FMX.FontManager, FMX.FontManager.Linux, FMX.Platform, FMUX.Api,
  FireLinux.CairoApi, FireLinux.Posix, FireLinux.SystemFont;

type
  TRegisteredFont = record
    Hash: string;
    Fd: Integer;
  end;

  TFireLinuxFontManager = class(TInterfacedObject, IFMXFontManagerService)
    function AddCustomFontFromFile(const AFileName: TFileName): Boolean;
    function AddCustomFontFromResource(const AResourceName: string): Boolean;
    function AddCustomFontFromStream(const AStream: TStream): Boolean;
    function HasCustomFont(const AFontFamily: TFontName): Boolean;
    function HasCustomFonts: Boolean;
    function GetCustomFontInfo(const AIndex: Integer): TFontInfo;
    function GetCustomFontInfoCount: Integer;
  end;

var
  GFontNames, GCustomFontNames: TArray<string>;
  GRegisteredFonts: TArray<TRegisteredFont>;
  GPreviousInit: TProcedure;

function GetFontCount: Integer; cdecl;
var
  Families: Pointer;
  Family: PPointer;
  I, Count: Integer;
begin
  LoadGraphicsLibraries;
  pango_font_map_list_families(pango_cairo_font_map_get_default, @Families, @Count);
  try
    SetLength(GFontNames, Count);
    Family := Families;
    for I := 0 to Count - 1 do
    begin
      GFontNames[I] := string(UTF8String(pango_font_family_get_name(Family^)));
      Inc(Family);
    end;
    Result := Count;
  finally
    g_free(Families);
  end;
end;

function FindCustomFamily(const Family: string): Integer;
begin
  for Result := 0 to High(GCustomFontNames) do
    if SameText(GCustomFontNames[Result], Family) then
      Exit;
  Result := -1;
end;

function IsRegisteredFont(const Hash: string): Boolean;
var
  Font: TRegisteredFont;
begin
  for Font in GRegisteredFonts do
    if Font.Hash = Hash then
      Exit(True);
  Result := False;
end;

function RegisterCustomFont(const Path: UTF8String; const Hash: string; Fd: Integer): Integer;
var
  Family: string;
  FamilyIndex, FileIndex: Integer;
begin
  Result := 0;
  LoadGraphicsLibraries;
  if not AddFontconfigApplicationFont(Path, Family) then
    Exit;

  FileIndex := Length(GRegisteredFonts);
  SetLength(GRegisteredFonts, FileIndex + 1);
  GRegisteredFonts[FileIndex].Hash := Hash;
  GRegisteredFonts[FileIndex].Fd := Fd;

  FamilyIndex := FindCustomFamily(Family);
  if FamilyIndex < 0 then
  begin
    FamilyIndex := Length(GCustomFontNames);
    SetLength(GCustomFontNames, FamilyIndex + 1);
    GCustomFontNames[FamilyIndex] := Family;
  end;
  RefreshApplicationFonts;
  // All faces of a family return the same handle. It remains valid across font-list refreshes.
  Result := -(FamilyIndex + 1);
end;

function AddCustomFont(FileName: PChar): Integer; cdecl;
var
  Path, Hash: string;
begin
  Result := 0;
  if (FileName = nil) or (FileName^ = #0) then
    Exit;
  Path := ExpandFileName(string(FileName));
  try
    Hash := THashSHA2.GetHashStringFromFile(Path);
  except
    on E: EStreamError do
      Exit;
  end;
  if (Hash <> '') and not IsRegisteredFont(Hash) then
    Result := RegisterCustomFont(UTF8String(Path), Hash, -1);
end;

function AddCustomFontFromData(Data: Pointer; Len: Integer): Integer; cdecl;
var
  Fd: Integer;
  Hasher: THashSHA2;
  Hash: string;
begin
  Result := 0;
  if (Data = nil) or (Len <= 0) then
    Exit;
  Hasher := THashSHA2.Create;
  Hasher.Update(Data^, Len);
  Hash := Hasher.HashAsString;
  if IsRegisteredFont(Hash) then
    Exit;
  Fd := CreateAnonymousFile(Len);
  if Fd < 0 then
    Exit;
  try
    if not WriteAll(Fd, Data, Len) then
      Exit;
    Result := RegisterCustomFont(UTF8String('/proc/self/fd/' + Fd.ToString), Hash, Fd);
    if Result <> 0 then
      // Fontconfig and Pango can reopen the font lazily through /proc/self/fd.
      Fd := -1;
  finally
    CloseFd(Fd);
  end;
end;

function GetFontName(Index: Integer): PChar; cdecl;
begin
  Result := nil;
  if Index < 0 then
  begin
    if Index >= -Length(GCustomFontNames) then
      Result := PChar(GCustomFontNames[-Index - 1]);
  end
  else if Index < Length(GFontNames) then
    Result := PChar(GFontNames[Index]);
end;

function TFireLinuxFontManager.AddCustomFontFromFile(const AFileName: TFileName): Boolean;
begin
  Result := AddCustomFont(PChar(AFileName)) <> 0;
end;

function TFireLinuxFontManager.AddCustomFontFromStream(const AStream: TStream): Boolean;
var
  Count: Int64;
  Stream: TMemoryStream;
begin
  Result := False;
  if AStream = nil then
    Exit;
  Count := AStream.Size - AStream.Position;
  if (Count <= 0) or (Count > MaxInt) then
    Exit;

  Stream := TMemoryStream.Create;
  try
    Stream.CopyFrom(AStream, Count);
    Result := AddCustomFontFromData(Stream.Memory, Count) <> 0;
  finally
    Stream.Free;
  end;
end;

function TFireLinuxFontManager.AddCustomFontFromResource(const AResourceName: string): Boolean;
var
  Stream: TResourceStream;
begin
  Result := False;
  if FindResource(HInstance, PChar(AResourceName), RT_RCDATA) = 0 then
    Exit;
  Stream := TResourceStream.Create(HInstance, AResourceName, RT_RCDATA);
  try
    Result := AddCustomFontFromStream(Stream);
  finally
    Stream.Free;
  end;
end;

function TFireLinuxFontManager.HasCustomFont(const AFontFamily: TFontName): Boolean;
begin
  Result := FindCustomFamily(AFontFamily) >= 0;
end;

function TFireLinuxFontManager.HasCustomFonts: Boolean;
begin
  Result := Length(GCustomFontNames) > 0;
end;

function TFireLinuxFontManager.GetCustomFontInfo(const AIndex: Integer): TFontInfo;
begin
  if (AIndex < 0) or (AIndex >= Length(GCustomFontNames)) then
    raise EArgumentOutOfRangeException.Create('Font family index out of range');
  Result.FamilyName := GCustomFontNames[AIndex];
end;

function TFireLinuxFontManager.GetCustomFontInfoCount: Integer;
begin
  Result := Length(GCustomFontNames);
end;

procedure InstallFontManager;
var
  Services: TPlatformServices;
  Current: IFMXFontManagerService;
begin
  Services := TPlatformServices.Current;
  // The standard Linux service inserts each successful file into a dictionary keyed by family.
  if Services.SupportsPlatformService(IFMXFontManagerService, Current) and
    (Current is TLinuxFontManager) then
  begin
    Services.RemovePlatformService(IFMXFontManagerService);
    Services.AddPlatformService(IFMXFontManagerService, TFireLinuxFontManager.Create);
  end;
end;

procedure InitializeFontManager;
begin
  InstallFontManager;
  if Assigned(GPreviousInit) then
    GPreviousInit;
end;

procedure AssignFontApi;
begin
  FMUX.Api.FmuxGetFontCount := GetFontCount;
  FMUX.Api.FmuxGetFontName := GetFontName;
  FMUX.Api.FmuxAddCustomFont := AddCustomFont;
  FMUX.Api.FmuxAddCustomFontFromData := AddCustomFontFromData;
end;

procedure CloseCustomFontFiles;
var
  Font: TRegisteredFont;
  Fd: Integer;
begin
  for Font in GRegisteredFonts do
  begin
    Fd := Font.Fd;
    CloseFd(Fd);
  end;
end;

initialization
  InstallFontManager;
  // The FMUX dependency cycle may initialize this unit before FMX registers its core services.
  GPreviousInit := TProcedure(InitProc);
  InitProc := @InitializeFontManager;

finalization
  if InitProc = @InitializeFontManager then
    InitProc := @GPreviousInit;
  CloseCustomFontFiles;

end.
