{ RandR 1.5 over the backend's existing, UI-thread-only Xlib connection. }
unit FireLinux.X11.RandR;

interface

uses
  System.Types, FireLinux.X11.Xlib;

type
  TXMonitors = TArray<TRect>;

  TXRandR = record
  private
    FOpcode, FEvent: Integer;
    function Request(D: Pointer; Minor: Byte; A, B: Cardinal): Boolean;
  public
    procedure Initialize(D: Pointer; Root: TXID);
    function Changed(Kind: Integer): Boolean;
    function Monitors(D: Pointer; Root: TXID): TXMonitors;
  end;

function DesktopScale(const Resources: string): Single;

function MonitorForRect(const Monitors: TXMonitors; const Bounds: TRect): Integer;

implementation

uses
  System.SysUtils, System.Math;

type
  // Wire layouts from randrproto.h. All XIDs on the wire are 32-bit.
  PRRRequest = ^TRRRequest;

  TRRRequest = packed record
    Major, Minor: Byte;
    Words: Word;
    Arg1, Arg2: Cardinal;
  end;

  TRRReply = packed record
    Header, Words, First, Second: Cardinal;
    Pad: array[0..3] of Cardinal;
  end;

  PRRMonitor = ^TRRMonitor;

  TRRMonitor = packed record
    Name: Cardinal;
    Primary, Automatic: Byte;
    Outputs: Word;
    X, Y: SmallInt;
    Width, Height: Word;
    WidthMM, HeightMM: Cardinal;
  end;

var
  QueryExtension: function(D: Pointer; Name: PAnsiChar; Opcode, Event, Error: PInteger): Integer; cdecl;
  GetRequest: function(D: Pointer; Opcode: Byte; Size: NativeUInt): PRRRequest; cdecl;
  Reply: function(D: Pointer; var R: TRRReply; Extra, Discard: Integer): Integer; cdecl;
  ReadData: function(D, Data: Pointer; Size: NativeInt): Integer; cdecl;
  SkipWords: procedure(D: Pointer; Size: NativeUInt); cdecl;
  SetWireEvent: function(D: Pointer; Kind: Integer; Handler: Pointer): Pointer; cdecl;

function TXRandR.Request(D: Pointer; Minor: Byte; A, B: Cardinal): Boolean;
var
  Req: PRRRequest;
begin
  Req := GetRequest(D, FOpcode, SizeOf(TRRRequest));
  Result := Req <> nil;
  if Result then
  begin
    Req.Minor := Minor;
    Req.Arg1 := A;
    Req.Arg2 := B;
  end;
end;

function ChangeEvent(D: Pointer; var Event: TXEvent; Wire: PByte): Integer; cdecl;
begin
  // Only an invalidation: query the final layout once after the event batch.
  Event := Default(TXEvent);
  Event.Any.Kind := Wire^ and $7F;
  Event.Any.Display := D;
  Result := 1;
end;

procedure TXRandR.Initialize(D: Pointer; Root: TXID);
var
  R: TRRReply;
  Error, Base: Integer;
begin
  FEvent := 0;
  QueryExtension := XlibSymbol('XQueryExtension');
  GetRequest := XlibSymbol('_XGetRequest');
  Reply := XlibSymbol('_XReply');
  ReadData := XlibSymbol('_XRead');
  SkipWords := XlibSymbol('_XEatDataWords');
  SetWireEvent := XlibSymbol('XESetWireToEvent');
  if not (Assigned(QueryExtension) and Assigned(GetRequest) and Assigned(Reply) and
    Assigned(ReadData) and Assigned(SkipWords) and Assigned(SetWireEvent)) then
    Exit;
  if (QueryExtension(D, 'RANDR', @FOpcode, @Base, @Error) = 0) or
    not Request(D, 0, 1, 5) or (Reply(D, R, 0, 1) = 0) or
    (R.First <> 1) or (R.Second < 5) then
    Exit;
  // RRSelectInput: screen, CRTC, output and resource changes.
  if Request(D, 4, Root, $47) then
  begin
    FEvent := Base;
    SetWireEvent(D, Base, @ChangeEvent);
    SetWireEvent(D, Base + 1, @ChangeEvent);
  end;
end;

function TXRandR.Changed(Kind: Integer): Boolean;
begin
  Result := (FEvent > 0) and ((Kind = FEvent) or (Kind = FEvent + 1));
end;

function TXRandR.Monitors(D: Pointer; Root: TXID): TXMonitors;
var
  R: TRRReply;
  Data: TBytes;
  M: PRRMonitor;
  I, Offset, Count: Integer;
  Bounds: TRect;
begin
  Result := nil;
  // RRGetMonitors(get_active = true), each record followed by its output IDs.
  if (FEvent = 0) or not Request(D, 42, Root, 1) or (Reply(D, R, 0, 0) = 0) then
    Exit;
  if (R.Words > 262144) or (R.Second > 4096) or (R.Second > R.Words div 6) then
  begin
    SkipWords(D, R.Words);
    Exit;
  end;
  SetLength(Data, R.Words * 4);
  if Length(Data) = 0 then
    Exit;
  ReadData(D, Pointer(Data), Length(Data));
  Offset := 0;
  Count := 0;
  SetLength(Result, R.Second);
  for I := 1 to Integer(R.Second) do
  begin
    if Offset > Length(Data) - SizeOf(TRRMonitor) then
      Exit(nil);
    M := @Data[Offset];
    Inc(Offset, SizeOf(TRRMonitor) + Integer(M.Outputs) * 4);
    if Offset > Length(Data) then
      Exit(nil);
    if (M.Width = 0) or (M.Height = 0) then
      Continue;
    Bounds := Rect(M.X, M.Y, M.X + M.Width, M.Y + M.Height);
    // FMX.Platform.Linux uses display zero for the primary work area.
    if (M.Primary <> 0) and (Count > 0) then
    begin
      Result[Count] := Result[0];
      Result[0] := Bounds;
    end
    else
      Result[Count] := Bounds;
    Inc(Count);
  end;
  SetLength(Result, Count);
end;

function DesktopScale(const Resources: string): Single;
var
  Line: string;
  Value: Double;
  FS: TFormatSettings;
  Separator: Integer;
begin
  FS := TFormatSettings.Invariant;
  if TryStrToFloat(GetEnvironmentVariable('FIRELINUX_X11_SCALE'), Value, FS) and
    (Value >= 1) and (Value <= 8) then
    Exit(Value);
  if TryStrToFloat(GetEnvironmentVariable('GDK_SCALE'), Value, FS) and
    (Value >= 1) and (Value <= 8) then
    Exit(Value);
  for Line in Resources.Split([#10]) do
  begin
    Separator := Line.IndexOf(':');
    if (Separator > 0) and SameText(Line.Substring(0, Separator).Trim, 'Xft.dpi') and
      TryStrToFloat(Line.Substring(Separator + 1).Trim, Value, FS) and
      (Value >= 96) and (Value <= 768) then
      Exit(Value / 96);
  end;
  Result := 1;
end;

function MonitorForRect(const Monitors: TXMonitors; const Bounds: TRect): Integer;
var
  I: Integer;
  Clip: TRect;
  Area, BestArea, Distance, BestDistance, DX, DY: Int64;
begin
  Result := 0;
  BestArea := -1;
  BestDistance := High(Int64);
  for I := 0 to High(Monitors) do
  begin
    Clip := TRect.Intersect(Monitors[I], Bounds);
    Area := Int64(Clip.Width) * Clip.Height;
    DX := Max(0, Max(Monitors[I].Left - Bounds.Right, Bounds.Left - Monitors[I].Right));
    DY := Max(0, Max(Monitors[I].Top - Bounds.Bottom, Bounds.Top - Monitors[I].Bottom));
    Distance := DX * DX + DY * DY;
    if (Area > BestArea) or ((Area = BestArea) and (Distance < BestDistance)) then
    begin
      Result := I;
      BestArea := Area;
      BestDistance := Distance;
    end;
  end;
end;

end.

