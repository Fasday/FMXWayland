{ FireLinux: Linux64 Video4Linux2 capture. MIT license, see LICENSE. }
unit FireLinux.V4L2;

interface

uses
  System.SysUtils, FireLinux.Camera.Pixels;

type
  TVideoNode = record
    Path, Name, Description: string;
  end;

  TVideoStream = class
  private
    type
      TMapping = record
        Address: Pointer;
        Size: Cardinal;
      end;
  private
    FFd: Integer;
    FFormat: TCameraFormat;
    FBuffers: TArray<TMapping>;
    FStreaming: Boolean;
    FReadBuffer: TBytes;
    function SetFormat(const Formats: TArray<Cardinal>; Extended: Boolean): Boolean;
    function MapBuffers: Boolean;
    function Queue(Index: Cardinal): Boolean;
    function NextFrame(out Pixels: TArray<Cardinal>): Boolean;
  public
    constructor Create;
    destructor Destroy; override;
    function Start(const Path: string): Boolean;
    function Capture(CancelFd: Integer; out Pixels: TArray<Cardinal>): Boolean;
    property Format: TCameraFormat read FFormat;
  end;

function VideoPaths: TArray<string>;

function ProbeVideoNode(const Path: string; out Node: TVideoNode): Boolean;

{$IFDEF FIRELINUX_CAMERA_TEST}
var
  TestPaths: TArray<string>;
  TestOpen: function(const Path: string): Integer;
  TestControl: function(Fd: Integer; Request: Cardinal; Arg: Pointer): Integer;
{$ENDIF}

implementation

uses
  System.Generics.Collections, Posix.Base, Posix.Fcntl, Posix.Unistd,
  Posix.Dirent, Posix.SysMman, Posix.Errno, FireLinux.Posix, FireLinux.Log;

const
  // Linux UAPI videodev2.h, _IOC values for the LP64 ABI.
  VIDIOC_QUERYCAP = $80685600;
  VIDIOC_ENUM_FMT = $C0405602;
  VIDIOC_G_FMT = $C0D05604;
  VIDIOC_S_FMT = $C0D05605;
  VIDIOC_REQBUFS = $C0145608;
  VIDIOC_QUERYBUF = $C0585609;
  VIDIOC_QBUF = $C058560F;
  VIDIOC_DQBUF = $C0585611;
  VIDIOC_STREAMON = $40045612;
  VIDIOC_STREAMOFF = $40045613;
  VIDEO_CAPTURE = 1;
  MEMORY_MMAP = 1;
  CAP_VIDEO_CAPTURE = 1;
  CAP_M2M = $C000;
  CAP_EXT_PIX_FORMAT = $00200000;
  PRIV_MAGIC = $FEEDCAFE;
  CAP_READWRITE = $01000000;
  CAP_STREAMING = $04000000;
  CAP_DEVICE_CAPS = $80000000;
  BUF_FLAG_ERROR = $40;

type
  TCapability = packed record
    Driver: array[0..15] of AnsiChar;
    Card, BusInfo: array[0..31] of AnsiChar;
    Version, Capabilities, DeviceCaps: Cardinal;
    Reserved: array[0..2] of Cardinal;
  end;

  TFormatDesc = packed record
    Index, Kind, Flags: Cardinal;
    Description: array[0..31] of AnsiChar;
    PixelFormat: Cardinal;
    Reserved: array[0..3] of Cardinal;
  end;

  TVideoFormat = packed record
    Kind, Padding: Cardinal;
    Pix: TCameraFormat;
    Reserved: array[0..151] of Byte;
  end;

  TBufferRequest = packed record
    Count, Kind, Memory, Capabilities, FlagsAndReserved: Cardinal;
  end;

  TVideoBuffer = packed record
    Index, Kind, BytesUsed, Flags, Field: Cardinal;
    TimestampAndTimecode: array[0..35] of Byte;
    Sequence, Memory: Cardinal;
    Offset, OffsetPadding, Length, Reserved2, RequestFD, Padding: Cardinal;
  end;

{$IF (SizeOf(Pointer) <> 8) or (SizeOf(TCapability) <> 104) or (SizeOf(TFormatDesc) <> 64) or (SizeOf(TVideoFormat) <> 208) or (SizeOf(TBufferRequest) <> 20) or (SizeOf(TVideoBuffer) <> 88)}
  {$MESSAGE ERROR 'Unexpected Linux64 V4L2 layout'}
{$IFEND}

function DeviceIoctl(Fd: Integer; Request: NativeUInt; Arg: Pointer): Integer; cdecl; varargs; external libc name 'ioctl';

function Control(Fd: Integer; Request: Cardinal; Arg: Pointer): Boolean;
begin
{$IFDEF FIRELINUX_CAMERA_TEST}
  if Assigned(TestControl) then
    Exit(TestControl(Fd, Request, Arg) >= 0);
{$ENDIF}
  repeat
    Result := DeviceIoctl(Fd, Request, Arg) >= 0;
  until Result or (errno <> EINTR);
end;

function OpenNode(const Path: string): Integer;
begin
{$IFDEF FIRELINUX_CAMERA_TEST}
  if Assigned(TestOpen) then
    Exit(TestOpen(Path));
{$ENDIF}
  Result := Posix.Fcntl.open(PAnsiChar(UTF8String(Path)), O_RDWR or O_NONBLOCK or FireLinux.Posix.O_CLOEXEC);
end;

function VideoPaths: TArray<string>;
var
  Ids: TList<Integer>;
  Id: Integer;
begin
{$IFDEF FIRELINUX_CAMERA_TEST}
  if Assigned(TestOpen) then
    Exit(TestPaths);
{$ENDIF}
  Result := nil;
  var Dir := opendir('/dev');
  if Dir = nil then
    Exit;
  Ids := TList<Integer>.Create;
  try
    while True do
    begin
      var Entry := readdir(Dir);
      if Entry = nil then
        Break;
      var Name := UTF8ToString(PAnsiChar(@Entry^.d_name[0]));
      if Name.StartsWith('video') and TryStrToInt(Copy(Name, 6), Id) and
        (Id >= 0) and (Name = 'video' + IntToStr(Id)) then
        Ids.Add(Id);
    end;
    Ids.Sort;
    SetLength(Result, Ids.Count);
    for var I := 0 to Ids.Count - 1 do
      Result[I] := '/dev/video' + IntToStr(Ids[I]);
  finally
    Ids.Free;
    closedir(Dir);
  end;
end;

function QueryNode(Fd: Integer; out Info: TCapability; out Formats: TArray<Cardinal>): Boolean;
begin
  Info := Default(TCapability);
  if not Control(Fd, VIDIOC_QUERYCAP, @Info) then
    Exit(False);
  if Info.Capabilities and CAP_DEVICE_CAPS <> 0 then
    Info.Capabilities := Info.DeviceCaps;
  if (Info.Capabilities and CAP_VIDEO_CAPTURE = 0) or (Info.Capabilities and CAP_M2M <> 0) or
    (Info.Capabilities and (CAP_READWRITE or CAP_STREAMING) = 0) then
    Exit(False);
  for var I := 0 to 255 do
  begin
    var Desc := Default(TFormatDesc);
    Desc.Kind := VIDEO_CAPTURE;
    Desc.Index := I;
    if not Control(Fd, VIDIOC_ENUM_FMT, @Desc) then
      Break;
    if SupportedFormat(Desc.PixelFormat) then
      Formats := Formats + [Desc.PixelFormat];
  end;
  Result := Length(Formats) > 0;
end;

function DeviceText(const Field: array of AnsiChar): string;
begin
  var N := 0;
  while (N < Length(Field)) and (Field[N] <> #0) do
    Inc(N);
  var Text: UTF8String;
  SetString(Text, PAnsiChar(@Field[0]), N);
  Result := string(Text).Trim;
end;

function ProbeVideoNode(const Path: string; out Node: TVideoNode): Boolean;
var
  Info: TCapability;
  Formats: TArray<Cardinal>;
begin
  var Fd := OpenNode(Path);
  if Fd < 0 then
    Exit(False);
  try
    Result := QueryNode(Fd, Info, Formats);
    if not Result then
      Exit;
    Node.Path := Path;
    Node.Name := DeviceText(Info.Card);
    if Node.Name = '' then
      Node.Name := Path;
    Node.Description := (DeviceText(Info.Driver) + ' ' + DeviceText(Info.BusInfo)).Trim;
  finally
    CloseFd(Fd);
  end;
end;

constructor TVideoStream.Create;
begin
  inherited;
  FFd := -1;
end;

destructor TVideoStream.Destroy;
begin
  var Kind: Cardinal := VIDEO_CAPTURE;
  if FStreaming then
    Control(FFd, VIDIOC_STREAMOFF, @Kind);
  for var Buffer in FBuffers do
    if Buffer.Address <> nil then
      munmap(Buffer.Address, Buffer.Size);
  CloseFd(FFd);
  inherited;
end;

function TVideoStream.SetFormat(const Formats: TArray<Cardinal>; Extended: Boolean): Boolean;
var
  Minimum: Integer;
begin
  var Current := Default(TVideoFormat);
  Current.Kind := VIDEO_CAPTURE;
  if not Control(FFd, VIDIOC_G_FMT, @Current) then
    Exit(False);
  // FMUX exposes no mode selector. Keep the current mode when possible,
  // then try the driver's preferred formats at the current resolution.
  for var I := -1 to High(Formats) do
  begin
    var Requested := Default(TVideoFormat);
    Requested.Kind := VIDEO_CAPTURE;
    if I < 0 then
    begin
      if not SupportedFormat(Current.Pix.PixelFormat) then
        Continue;
      Requested.Pix.PixelFormat := Current.Pix.PixelFormat;
    end
    else
    begin
      if Formats[I] = Current.Pix.PixelFormat then
        Continue;
      Requested.Pix.PixelFormat := Formats[I];
    end;
    Requested.Pix.Width := Current.Pix.Width;
    Requested.Pix.Height := Current.Pix.Height;
    if (Requested.Pix.Width = 0) or (Requested.Pix.Height = 0) or
      (UInt64(Requested.Pix.Width) * Requested.Pix.Height > 16777216) then
    begin
      Requested.Pix.Width := 640;
      Requested.Pix.Height := 480;
    end;
    if Extended then
      Requested.Pix.Priv := PRIV_MAGIC;
    if Control(FFd, VIDIOC_S_FMT, @Requested) and FrameLayout(Requested.Pix, Minimum) then
    begin
      FFormat := Requested.Pix;
      if not Extended or (FFormat.Priv <> PRIV_MAGIC) then
      begin
        FFormat.Encoding := 0;
        FFormat.Quantization := 0;
      end;
      Exit(True);
    end;
  end;
  Result := False;
end;

function BufferInfo(Index: Cardinal): TVideoBuffer;
begin
  Result := Default(TVideoBuffer);
  Result.Kind := VIDEO_CAPTURE;
  Result.Memory := MEMORY_MMAP;
  Result.Index := Index;
end;

function TVideoStream.Queue(Index: Cardinal): Boolean;
begin
  var Buffer := BufferInfo(Index);
  Result := Control(FFd, VIDIOC_QBUF, @Buffer);
end;

function TVideoStream.MapBuffers: Boolean;
begin
  Result := False;
  var Request := Default(TBufferRequest);
  Request.Count := 4;
  Request.Kind := VIDEO_CAPTURE;
  Request.Memory := MEMORY_MMAP;
  if not Control(FFd, VIDIOC_REQBUFS, @Request) or (Request.Count = 0) or (Request.Count > 32) then
    Exit;
  SetLength(FBuffers, Request.Count);
  for var I := 0 to High(FBuffers) do
  begin
    var Buffer := BufferInfo(I);
    if not Control(FFd, VIDIOC_QUERYBUF, @Buffer) or (Buffer.Length = 0) or
      (Buffer.Length > MaxBufferSize) then
      Exit;
    var Data := mmap(nil, Buffer.Length, PROT_READ or PROT_WRITE, MAP_SHARED, FFd, Buffer.Offset);
    if Data = Pointer(-1) then
      Exit;
    FBuffers[I].Address := Data;
    FBuffers[I].Size := Buffer.Length;
    if not Queue(I) then
      Exit;
  end;
  var Kind: Cardinal := VIDEO_CAPTURE;
  FStreaming := Control(FFd, VIDIOC_STREAMON, @Kind);
  Result := FStreaming;
end;

function TVideoStream.Start(const Path: string): Boolean;
var
  Info: TCapability;
  Formats: TArray<Cardinal>;
begin
  FFd := OpenNode(Path);
  if (FFd < 0) or not QueryNode(FFd, Info, Formats) or
    not SetFormat(Formats, Info.Capabilities and CAP_EXT_PIX_FORMAT <> 0) then
    Exit(False);
  if Info.Capabilities and CAP_STREAMING <> 0 then
    Exit(MapBuffers);
  SetLength(FReadBuffer, FFormat.SizeImage);
  Result := True;
end;

function TVideoStream.NextFrame(out Pixels: TArray<Cardinal>): Boolean;
begin
  // True with an empty frame means retry. Never touch a buffer after QBUF.
  if not FStreaming then
  begin
    var N := __read(FFd, Pointer(FReadBuffer), Length(FReadBuffer));
    if N < 0 then
      Exit((errno = EINTR) or (errno = EAGAIN));
    if N = 0 then
      Exit(False);
    ConvertFrame(FFormat, Pointer(FReadBuffer), N, Pixels);
    Exit(True);
  end;
  var Buffer := BufferInfo(0);
  if not Control(FFd, VIDIOC_DQBUF, @Buffer) then
    Exit(errno = EAGAIN);
  if Buffer.Index >= Cardinal(Length(FBuffers)) then
    Exit(False);
  var Mapping := FBuffers[Buffer.Index];
  try
    if (Buffer.Flags and BUF_FLAG_ERROR = 0) and (Buffer.BytesUsed <= Mapping.Size) then
      ConvertFrame(FFormat, Mapping.Address, Buffer.BytesUsed, Pixels);
  finally
    Result := Queue(Buffer.Index);
  end;
end;

function TVideoStream.Capture(CancelFd: Integer; out Pixels: TArray<Cardinal>): Boolean;
var
  Fds: array[0..1] of TPollFd;
begin
  Fds[0].Fd := FFd;
  Fds[0].events := POLLIN;
  Fds[1].Fd := CancelFd;
  Fds[1].events := POLLIN;
  repeat
    if poll(@Fds[0], 2, -1) < 0 then
    begin
      if errno = EINTR then
        Continue;
      Exit(False);
    end;
    if (Fds[1].revents <> 0) or (Fds[0].revents and (POLLERR or POLLHUP or POLLNVAL) <> 0) then
      Exit(False);
    if (Fds[0].revents and POLLIN <> 0) and not NextFrame(Pixels) then
      Exit(False);
  until Length(Pixels) <> 0;
  Result := True;
end;

end.

