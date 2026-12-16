{ XDG shared-mime-info for the FMUX shell adapter. }
unit FireLinux.Mime;

interface

uses
  System.SysUtils, System.Classes, System.Generics.Collections;

type
  TFileTypes = class
  private
    type
      TGlob = record
        Pattern: UTF8String;
        Mime: string;
        Weight, Flags: Integer;
      end;
  private
    FGlobs: TList<TGlob>;
    FMagic: TList<TBytes>;
    FIcons, FGeneric: TStringList;
    procedure LoadDatabase(const Dir: string);
    function MatchName(const Name: string; out Ambiguous: Boolean): string;
  public
    constructor Create(const DataDirs: TStrings);
    destructor Destroy; override;
    function MimeType(const Path: string): string;
    function IconNames(const Mime: string): TArray<string>;
  end;

function XdgDataDirs: TStringList;

implementation

uses
  System.IOUtils, System.Math, Posix.Fnmatch, Posix.SysStat, Posix.Fcntl,
  Posix.Unistd, FireLinux.Posix, FireLinux.Log;

function XdgDataDirs: TStringList;
var
  Home, Dirs, Dir: string;
begin
  Result := TStringList.Create;
  Result.CaseSensitive := True;
  Home := GetEnvironmentVariable('XDG_DATA_HOME');
  if not Home.StartsWith('/') then
    Home := GetEnvironmentVariable('HOME') + '/.local/share';
  Dirs := GetEnvironmentVariable('XDG_DATA_DIRS');
  if Dirs = '' then
    Dirs := '/usr/local/share:/usr/share';
  for Dir in (Home + ':' + Dirs).Split([':']) do
    if Dir.StartsWith('/') and (Result.IndexOf(Dir) < 0) then
      Result.Add(ExcludeTrailingPathDelimiter(Dir));
end;

constructor TFileTypes.Create(const DataDirs: TStrings);
var
  Dir: string;
begin
  inherited Create;
  FGlobs := TList<TGlob>.Create;
  FMagic := TList<TBytes>.Create;
  FIcons := TStringList.Create;
  FIcons.NameValueSeparator := ':';
  FGeneric := TStringList.Create;
  FGeneric.NameValueSeparator := ':';
  for Dir in DataDirs do
  try
    LoadDatabase(Dir + '/mime/');
  except
    on E: EInOutError do
      WlLogOnce('mime-read', E.Message);
    on E: EStreamError do
      WlLogOnce('mime-stream', E.Message);
  end;
end;

destructor TFileTypes.Destroy;
begin
  FGeneric.Free;
  FIcons.Free;
  FGlobs.Free;
  FMagic.Free;
  inherited;
end;

procedure TFileTypes.LoadDatabase(const Dir: string);
const
  FnmCaseFold = 16; // Linux fnmatch
var
  Line: string;
  Fields: TArray<string>;
  G: TGlob;
  Cache: TBytes;
begin
  if FileExists(Dir + 'globs2') then
    for Line in TFile.ReadAllLines(Dir + 'globs2', TEncoding.UTF8) do
    begin
      if Line.StartsWith('#') then
        Continue;
      Fields := Line.Split([':']);
      if (Length(Fields) < 3) or not TryStrToInt(Fields[0], G.Weight) or
        not Fields[1].Contains('/') or (Fields[2] = '__NOGLOBS__') then
        Continue;
      G.Mime := Fields[1];
      G.Pattern := UTF8String(Fields[2]);
      G.Flags := FnmCaseFold;
      if (Length(Fields) > 3) and (',' + Fields[3] + ',').Contains(',cs,') then
        G.Flags := 0;
      FGlobs.Add(G);
    end;
  if FileExists(Dir + 'icons') then
    for Line in TFile.ReadAllLines(Dir + 'icons', TEncoding.UTF8) do
      FIcons.Add(Line);
  if FileExists(Dir + 'generic-icons') then
    for Line in TFile.ReadAllLines(Dir + 'generic-icons', TEncoding.UTF8) do
      FGeneric.Add(Line);
  if FileExists(Dir + 'mime.cache') and (TFile.GetSize(Dir + 'mime.cache') <= 16 * 1024 * 1024) then
  begin
    Cache := TFile.ReadAllBytes(Dir + 'mime.cache');
    if (Length(Cache) >= 40) and (Cache[0] = 0) and (Cache[1] = 1) then
      FMagic.Add(Cache);
  end;
end;

function TFileTypes.MatchName(const Name: string; out Ambiguous: Boolean): string;
var
  FileName: UTF8String;
  BestWeight, BestLength: Integer;
  G: TGlob;
begin
  Result := '';
  Ambiguous := False;
  FileName := UTF8String(Name);
  BestWeight := -1;
  BestLength := 0;
  for G in FGlobs do
  begin
    if (G.Weight < BestWeight) or ((G.Weight = BestWeight) and (Length(G.Pattern) < BestLength)) then
      Continue;
    if fnmatch(PAnsiChar(G.Pattern), PAnsiChar(FileName), G.Flags) <> 0 then
      Continue;
    if (G.Weight = BestWeight) and (Length(G.Pattern) = BestLength) then
      Ambiguous := Ambiguous or (G.Mime <> Result)
    else
    begin
      Result := G.Mime;
      BestWeight := G.Weight;
      BestLength := Length(G.Pattern);
      Ambiguous := False;
    end;
  end;
end;

// The shared-mime-info 1.x cache stores offsets and counts as big-endian
// CARD32. Validate both the ranges and the recursion of user-provided caches.
function MatchMagic(const Cache, Data: TBytes): string;
var
  Budget: Integer;

  function U32(Offset: Integer): Integer;
  begin
    if (Offset < 0) or (Offset > Length(Cache) - 4) or (Cache[Offset] >= 128) then
      Exit(0);
    Result := (Integer(Cache[Offset]) shl 24) or (Integer(Cache[Offset + 1]) shl 16) or
      (Integer(Cache[Offset + 2]) shl 8) or Cache[Offset + 3];
  end;

  function Matches(Offset, Count, Depth: Integer): Boolean;
  var
    I, J, K, Index, Start, Span, N, Value, Mask, Children, Step: Integer;
    Bits: Byte;
    Equal: Boolean;
  begin
    Result := False;
    if (Depth > 32) or (Offset <= 0) or (Count > (Length(Cache) - Offset) div 32) then
      Exit;
    for I := 1 to Count do
    begin
      Dec(Budget);
      if Budget <= 0 then
        Exit;
      Start := U32(Offset);
      Span := U32(Offset + 4);
      Step := U32(Offset + 8);
      N := U32(Offset + 12);
      Value := U32(Offset + 16);
      Mask := U32(Offset + 20);
      Children := U32(Offset + 24);
      if (N > 0) and (Step in [1, 2, 4]) and (N mod Step = 0) and
        (Start <= Length(Data) - N) and (Value > 0) and
        (Value <= Length(Cache) - N) and (Mask <= Length(Cache) - N) then
      begin
        Span := Min(Span, Length(Data) - N - Start + 1);
        for J := Start to Start + Span - 1 do
        begin
          Dec(Budget);
          if Budget <= 0 then
            Exit;
          Equal := True;
          for K := 0 to N - 1 do
          begin
            // Host-order words in the cache are big-endian. Linux64 is little-endian.
            Index := K xor (Step - 1);
            Bits := $FF;
            if Mask <> 0 then
              Bits := Cache[Mask + Index];
            if ((Data[J + K] xor Cache[Value + Index]) and Bits) <> 0 then
            begin
              Equal := False;
              Break;
            end;
          end;
          if Equal then
          begin
            if (Children = 0) or Matches(U32(Offset + 28), Children, Depth + 1) then
              Exit(True);
            Break;
          end;
        end;
      end;
      Inc(Offset, 32);
    end;
  end;

var
  Header, Offset, Count, I, Name, Last: Integer;
begin
  Result := '';
  Header := U32(24);
  if (Header <= 0) or (Header > Length(Cache) - 12) then
    Exit;
  Count := U32(Header);
  Offset := U32(Header + 8);
  if (Offset <= 0) or (Count > (Length(Cache) - Offset) div 16) then
    Exit;
  Budget := 2000000;
  for I := 1 to Count do
  begin
    if Budget <= 0 then
      Exit;
    if Matches(U32(Offset + 12), U32(Offset + 8), 0) then
    begin
      Name := U32(Offset + 4);
      Last := Name;
      while (Last < Length(Cache)) and (Last - Name < 256) and (Cache[Last] <> 0) do
        Inc(Last);
      if (Last > Name) and (Last < Length(Cache)) and (Cache[Last] = 0) then
        Exit(TEncoding.ASCII.GetString(Cache, Name, Last - Name));
    end;
    Inc(Offset, 16);
  end;
end;

function TFileTypes.MimeType(const Path: string): string;
var
  Info: _stat;
  FileName: UTF8String;
  Data, Cache: TBytes;
  Ambiguous: Boolean;
  Detected: string;
  Fd, N: Integer;
  B: Byte;
begin
  Result := '';
  FileName := UTF8String(Path);
  if (Path = '') or (stat(PAnsiChar(FileName), Info) <> 0) or S_ISDIR(Info.st_mode) then
    Exit;
  if S_ISCHR(Info.st_mode) then
    Exit('inode/chardevice');
  if S_ISBLK(Info.st_mode) then
    Exit('inode/blockdevice');
  if S_ISFIFO(Info.st_mode) then
    Exit('inode/fifo');
  if S_ISSOCK(Info.st_mode) then
    Exit('inode/socket');
  if not S_ISREG(Info.st_mode) then
    Exit;
  if Info.st_size = 0 then
    Exit('text/plain');
  Result := MatchName(ExtractFileName(Path), Ambiguous);
  if (Result <> '') and not Ambiguous then
    Exit;
  Fd := Posix.Fcntl.open(PAnsiChar(FileName), O_RDONLY or O_NONBLOCK or FireLinux.Posix.O_CLOEXEC);
  if Fd < 0 then
    Exit;
  try
    SetLength(Data, Min(Info.st_size, Int64(65536)));
    N := __read(Fd, Pointer(Data), Length(Data));
    if N < 0 then
      Exit;
    SetLength(Data, N);
  finally
    CloseFd(Fd);
  end;
  for Cache in FMagic do
  begin
    Detected := MatchMagic(Cache, Data);
    if Detected <> '' then
      Exit(Detected);
  end;
  if Result <> '' then
    Exit;
  for B in Data do
    if (B < 32) and not (B in [9..13, 27]) then
      Exit('application/octet-stream');
  Result := 'text/plain';
end;

function TFileTypes.IconNames(const Mime: string): TArray<string>;
var
  Names: TList<string>;

  procedure Add(const Name: string);
  begin
    if (Name <> '') and not Name.Contains('/') and not Names.Contains(Name) then
      Names.Add(Name);
  end;

begin
  Names := TList<string>.Create;
  try
    Add(FIcons.Values[Mime]);
    Add(Mime.Replace('/', '-'));
    Add(FGeneric.Values[Mime]);
    Add(Mime.Split(['/'])[0] + '-x-generic');
    Add('application-octet-stream');
    Add('text-x-generic');
    Add('unknown');
    Result := Names.ToArray;
  finally
    Names.Free;
  end;
end;

end.

