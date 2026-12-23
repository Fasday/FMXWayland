{ Reusable X11 raster storage and presentation for FMX windows. }
unit FireLinux.X11.Surface;

interface

uses
  FireLinux.X11.Xlib;

type
  IXSurface = interface
    function Bits: Pointer;
    procedure BeginPaint;
    procedure Present(Window: TXID; GC: Pointer; HasAlpha: Boolean);
  end;

function CreateSurface(Display, Visual: Pointer; Depth, Width, Height: Integer): IXSurface;

procedure InitSurfaces(Display: Pointer);

function SurfaceError(Display: Pointer; Error: PXErrorEvent): Boolean;

implementation

uses
  System.SysUtils, Posix.Base, FireLinux.Log;

{$ALIGN 8}
type
  TXShmSegmentInfo = record
    Segment: TXID;
    ID: Integer;
    Address: Pointer;
    ReadOnly: Integer;
  end;

  TXSurface = class(TInterfacedObject, IXSurface)
  private
    FDisplay: Pointer;
    FImage: PXImage;
    FSegment: TXShmSegmentInfo;
    FAttached: Boolean;
    FPending: NativeUInt;
    FPixels: TArray<Cardinal>;
    FConverted: TBytes;
    function TryShared(Visual: Pointer; Depth, Width, Height: Integer): Boolean;
    procedure ReleaseImage;
    procedure Convert(HasAlpha: Boolean);
  public
    constructor Create(Display, Visual: Pointer; Depth, Width, Height: Integer);
    destructor Destroy; override;
    function Bits: Pointer;
    procedure BeginPaint;
    procedure Present(Window: TXID; GC: Pointer; HasAlpha: Boolean);
  end;

function shmget(Key: Integer; Size: NativeUInt; Flags: Integer): Integer; cdecl; external libc name 'shmget';

function shmat(ID: Integer; Address: Pointer; Flags: Integer): Pointer; cdecl; external libc name 'shmat';

function shmctl(ID, Command: Integer; Buffer: Pointer): Integer; cdecl; external libc name 'shmctl';

function shmdt(Address: Pointer): Integer; cdecl; external libc name 'shmdt';

var
  XSync: function(D: Pointer; Discard: Integer): Integer; cdecl;
  XNextRequest, XLastKnownRequestProcessed: function(D: Pointer): NativeUInt; cdecl;
  XShmCreateImage: function(D, Visual: Pointer; Depth: Cardinal; Format: Integer; Data, Info: Pointer; Width, Height: Cardinal): PXImage; cdecl;
  XShmAttach, XShmDetach: function(D, Info: Pointer): Integer; cdecl;
  XShmPutImage: function(D: Pointer; W: TXID; GC: Pointer; Image: PXImage; SX, SY, DX, DY: Integer; Width, Height: Cardinal; SendEvent: Integer): Integer; cdecl;
  ShmEnabled: Boolean;
  AttachDisplay: Pointer;
  AttachSerial: NativeUInt;

procedure InitSurfaces(Display: Pointer);
var
  Name: string;
  Query: function(D: Pointer): Integer; cdecl;
begin
  ShmEnabled := False;
  Name := GetEnvironmentVariable('DISPLAY');
  if (GetEnvironmentVariable('FIRELINUX_X11_SHM') = '0') or
    not (Name.StartsWith(':') or Name.StartsWith('unix:')) then
    Exit;
  XSync := XlibSymbol('XSync');
  XNextRequest := XlibSymbol('XNextRequest');
  XLastKnownRequestProcessed := XlibSymbol('XLastKnownRequestProcessed');
  Query := XextSymbol('XShmQueryExtension');
  XShmCreateImage := XextSymbol('XShmCreateImage');
  XShmAttach := XextSymbol('XShmAttach');
  XShmDetach := XextSymbol('XShmDetach');
  XShmPutImage := XextSymbol('XShmPutImage');
  ShmEnabled := Assigned(XSync) and Assigned(XNextRequest) and Assigned(XLastKnownRequestProcessed) and
    Assigned(Query) and Assigned(XShmCreateImage) and Assigned(XShmAttach) and Assigned(XShmDetach) and
    Assigned(XShmPutImage) and (Query(Display) <> 0);
end;

function SurfaceError(Display: Pointer; Error: PXErrorEvent): Boolean;
begin
  // The server can advertise MIT-SHM but run in a different IPC namespace.
  Result := (Display = AttachDisplay) and (Error.Serial = AttachSerial);
  if Result then
  begin
    ShmEnabled := False;
    WlLog(TWlLogLevel.Debug, 'X11: MIT-SHM attach rejected, using XPutImage');
  end;
end;

function MatchesFrame(Image: PXImage): Boolean;
begin
  Result := (Image.BitsPerPixel = 32) and (Image.ByteOrder = 0) and
    (Image.BytesPerLine = Image.Width * 4) and (Image.RedMask = $FF0000) and
    (Image.GreenMask = $FF00) and (Image.BlueMask = $FF);
end;

function TXSurface.TryShared(Visual: Pointer; Depth, Width, Height: Integer): Boolean;
const
  IPC_PRIVATE = 0;
  IPC_RMID = 0;
  IPC_CREAT = $200;
  OwnerReadWrite = $180; // 0600
begin
  Result := False;
  FImage := XShmCreateImage(FDisplay, Visual, Depth, 2, nil, @FSegment, Width, Height);
  if (FImage = nil) or not MatchesFrame(FImage) then
    Exit;
  FSegment.ID := shmget(IPC_PRIVATE, NativeUInt(FImage.BytesPerLine) * Cardinal(Height), IPC_CREAT or OwnerReadWrite);
  if FSegment.ID < 0 then
    Exit;
  FSegment.Address := shmat(FSegment.ID, nil, 0);
  // Linux allows attaching an already marked segment while our mapping is live.
  // Mark it immediately so a killed application cannot leak shared memory.
  shmctl(FSegment.ID, IPC_RMID, nil);
  if FSegment.Address = Pointer(-1) then
  begin
    FSegment.Address := nil;
    Exit;
  end;
  FImage.Data := FSegment.Address;
  FSegment.ReadOnly := 1;
  AttachSerial := XNextRequest(FDisplay);
  AttachDisplay := FDisplay;
  try
    if XShmAttach(FDisplay, @FSegment) = 0 then
      Exit;
    XSync(FDisplay, 0);
    FAttached := ShmEnabled;
  finally
    AttachDisplay := nil;
  end;
  Result := FAttached;
end;

constructor TXSurface.Create(Display, Visual: Pointer; Depth, Width, Height: Integer);
begin
  inherited Create;
  FDisplay := Display;
  if ShmEnabled and TryShared(Visual, Depth, Width, Height) then
  begin
    WlLog(TWlLogLevel.Debug, 'X11: MIT-SHM %dx%d', [Width, Height]);
    Exit;
  end;
  ReleaseImage;
  FImage := XCreateImage(Display, Visual, Depth, 2, 0, nil, Width, Height, 32, 0);
  if FImage = nil then
    raise Exception.Create('XCreateImage failed');
  SetLength(FPixels, NativeInt(Width) * Height);
  if MatchesFrame(FImage) then
    FImage.Data := Pointer(FPixels)
  else
  begin
    SetLength(FConverted, NativeInt(FImage.BytesPerLine) * Height);
    FImage.Data := Pointer(FConverted);
  end;
end;

procedure TXSurface.ReleaseImage;
begin
  if FAttached then
    XShmDetach(FDisplay, @FSegment);
  if FImage <> nil then
  begin
    FImage.Data := nil; // Xlib must never free Delphi storage or a SysV mapping.
    XDestroyImage(FImage);
  end;
  if FSegment.Address <> nil then
    shmdt(FSegment.Address);
  FSegment.Address := nil;
  FImage := nil;
  FAttached := False;
end;

destructor TXSurface.Destroy;
begin
  ReleaseImage;
  inherited;
end;

function TXSurface.Bits: Pointer;
begin
  if FAttached then
    Result := FSegment.Address
  else
    Result := Pointer(FPixels);
end;

procedure TXSurface.BeginPaint;
begin
  // ShmCompletion advances Xlib's processed serial in the normal event pump.
  // A synchronous FMX repaint may arrive earlier. Never write into a frame
  // still being read by the server, even if the application skipped its pump.
  if (FPending <> 0) and (XLastKnownRequestProcessed(FDisplay) < FPending) then
    XSync(FDisplay, 0);
  FPending := 0;
end;

procedure TXSurface.Convert(HasAlpha: Boolean);
var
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
  for Y := 0 to FImage.Height - 1 do
    for X := 0 to FImage.Width - 1 do
    begin
      Pixel := FPixels[Y * FImage.Width + X];
      NativePixel := Component((Pixel shr 16) and 255, FImage.RedMask) or
        Component((Pixel shr 8) and 255, FImage.GreenMask) or Component(Pixel and 255, FImage.BlueMask);
      if HasAlpha then
        NativePixel := NativePixel or (Pixel and $FF000000);
      XPutPixel(FImage, X, Y, NativePixel);
    end;
end;

procedure TXSurface.Present(Window: TXID; GC: Pointer; HasAlpha: Boolean);
begin
  if FAttached and (XShmPutImage(FDisplay, Window, GC, FImage, 0, 0, 0, 0, FImage.Width, FImage.Height, 1) <> 0) then
  begin
    FPending := XNextRequest(FDisplay) - 1;
    Exit;
  end;
  if FConverted <> nil then
    Convert(HasAlpha);
  XPutImage(FDisplay, Window, GC, FImage, 0, 0, 0, 0, FImage.Width, FImage.Height);
end;

function CreateSurface(Display, Visual: Pointer; Depth, Width, Height: Integer): IXSurface;
begin
  Result := TXSurface.Create(Display, Visual, Depth, Width, Height);
end;

end.

