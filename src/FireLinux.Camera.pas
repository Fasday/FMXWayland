{ FireLinux: FMUX video capture shared by Wayland and X11. MIT license, see LICENSE. }
unit FireLinux.Camera;

interface

procedure AssignCameraApi;

implementation

uses
  System.Classes, System.SysUtils, System.Generics.Collections, FMUX.Api,
  FireLinux.V4L2, FireLinux.Posix, FireLinux.Log;

type
  TCameraDevice = class;

  TCameraWorker = class(TThread)
  private
    FDevice: TCameraDevice;
    FStream: TVideoStream;
    FCancelFd: Integer;
  protected
    procedure Execute; override;
  public
    constructor Create(Device: TCameraDevice; Stream: TVideoStream; CancelFd: Integer);
    destructor Destroy; override;
    procedure Cancel;
  end;

  // FMX retains the opaque handle between enumerations. Only Publish runs
  // outside the main thread. A queued notification owns no camera memory.
  TCameraDevice = class
  private
    FWorker: TCameraWorker;
    FStopping: Boolean;
    FCallback: TSampleReadyProc;
    FUserData: Pointer;
    FWidth, FHeight: Integer;
    FPending: TArray<Cardinal>;
    procedure Publish(const Pixels: TArray<Cardinal>);
    procedure Deliver;
  public
    Node: TVideoNode;
    destructor Destroy; override;
    function Start(Callback: TSampleReadyProc; UserData: Pointer): Boolean;
    procedure Stop;
  end;

var
  Devices: TObjectList<TCameraDevice>;

constructor TCameraWorker.Create(Device: TCameraDevice; Stream: TVideoStream; CancelFd: Integer);
begin
  FCancelFd := -1;
  inherited Create(True);
  FDevice := Device;
  FStream := Stream;
  FCancelFd := CancelFd;
end;

destructor TCameraWorker.Destroy;
begin
  inherited;
  FStream.Free;
  CloseFd(FCancelFd);
end;

procedure TCameraWorker.Cancel;
begin
  Terminate;
  var Signal: UInt64 := 1;
  WriteAll(FCancelFd, @Signal, SizeOf(Signal));
end;

procedure TCameraWorker.Execute;
var
  Pixels: TArray<Cardinal>;
begin
  try
    while not Terminated do
    begin
      if not FStream.Capture(FCancelFd, Pixels) then
      begin
        if not Terminated then
          WlLog(TWlLogLevel.Warning, 'camera %s stopped delivering frames', [FDevice.Node.Path]);
        Break;
      end;
      FDevice.Publish(Pixels);
      Pixels := nil;
    end;
  finally
    FreeAndNil(FStream);
  end;
end;

procedure TCameraDevice.Publish(const Pixels: TArray<Cardinal>);
var
  Notify: Boolean;
begin
  TMonitor.Enter(Self);
  try
    Notify := FPending = nil;
    FPending := Pixels;
  finally
    TMonitor.Exit(Self);
  end;
  if Notify then
    TThread.Queue(FWorker, Deliver);
end;

procedure TCameraDevice.Deliver;
var
  Pixels: TArray<Cardinal>;
begin
  TMonitor.Enter(Self);
  try
    Pixels := FPending;
    FPending := nil;
  finally
    TMonitor.Exit(Self);
  end;
  // The callback may stop or restart capture. Keep its pixels alive locally
  // and do not reference the worker afterwards.
  if Assigned(FCallback) and (Pixels <> nil) then
    FCallback(Self, FWidth, FHeight, Pointer(Pixels), FUserData);
end;

function TCameraDevice.Start(Callback: TSampleReadyProc; UserData: Pointer): Boolean;
begin
  Result := False;
  if FStopping or not Assigned(Callback) then
    Exit;
  if FWorker <> nil then
  begin
    if not FWorker.Finished then
      Exit;
    Stop;
  end;
  var CancelFd := eventfd(0, EFD_NONBLOCK or EFD_CLOEXEC);
  if CancelFd < 0 then
    Exit;
  var Stream := TVideoStream.Create;
  try
    if not Stream.Start(Node.Path) then
    begin
      WlLog(TWlLogLevel.Warning, 'cannot start V4L2 capture on %s', [Node.Path]);
      Exit;
    end;
    FWidth := Stream.Format.Width;
    FHeight := Stream.Format.Height;
    FWorker := TCameraWorker.Create(Self, Stream, CancelFd);
    Stream := nil;
    CancelFd := -1;
    FCallback := Callback;
    FUserData := UserData;
    FWorker.Start;
    Result := True;
  finally
    Stream.Free;
    CloseFd(CancelFd);
  end;
end;

procedure TCameraDevice.Stop;
begin
  if FStopping or (FWorker = nil) then
    Exit;
  FStopping := True;
  try
    // WaitFor on the main thread can itself run queued notifications.
    FCallback := nil;
    FUserData := nil;
    FWorker.Cancel;
    FWorker.WaitFor;
    TThread.RemoveQueuedEvents(FWorker);
    FreeAndNil(FWorker);
    FPending := nil;
  finally
    FStopping := False;
  end;
end;

destructor TCameraDevice.Destroy;
begin
  Stop;
  inherited;
end;

function FindDevice(const Path: string): TCameraDevice;
begin
  for var Device in Devices do
    if Device.Node.Path = Path then
      Exit(Device);
  Result := nil;
end;

procedure Enumerate(Callback: TCaptureDeviceProc; UserData: Pointer); cdecl;
var
  Node: TVideoNode;
begin
  if not Assigned(Callback) or (TThread.CurrentThread.ThreadID <> MainThreadID) then
    Exit;
  try
    var First := True;
    for var Path in VideoPaths do
    begin
      var Device := FindDevice(Path);
      if (Device = nil) or (Device.FWorker = nil) or Device.FWorker.Finished then
      begin
        if not ProbeVideoNode(Path, Node) then
          Continue;
        if Device = nil then
        begin
          Device := TCameraDevice.Create;
          Devices.Add(Device);
        end;
        Device.Node := Node;
      end;
      Callback(Device, PChar(Device.Node.Path), PChar(Device.Node.Name),
        PChar(Device.Node.Description), First, UserData);
      First := False;
    end;
  except
    on E: Exception do
      WlLog(TWlLogLevel.Warning, 'camera enumeration: %s', [E.Message]);
  end;
end;

function ValidDevice(Device: Pointer): Boolean;
begin
  Result := (TThread.CurrentThread.ThreadID = MainThreadID) and (Devices <> nil) and
    Devices.Contains(TCameraDevice(Device));
end;

function StartCapture(Device: Pointer; Callback: TSampleReadyProc; UserData: Pointer): Boolean; cdecl;
begin
  Result := False;
  try
    if ValidDevice(Device) then
      Result := TCameraDevice(Device).Start(Callback, UserData);
  except
    on E: Exception do
      WlLog(TWlLogLevel.Warning, 'camera start: %s', [E.Message]);
  end;
end;

function StopCapture(Device: Pointer): Boolean; cdecl;
begin
  Result := False;
  try
    if not ValidDevice(Device) then
      Exit;
    TCameraDevice(Device).Stop;
    Result := True;
  except
    on E: Exception do
      WlLog(TWlLogLevel.Warning, 'camera stop: %s', [E.Message]);
  end;
end;

procedure AssignCameraApi;
begin
  FmuxCaptureDeviceEnum := Enumerate;
  FmuxStartVideoCapture := StartCapture;
  FmuxStopVideoCapture := StopCapture;
end;

initialization
  Devices := TObjectList<TCameraDevice>.Create;

finalization
  FreeAndNil(Devices);

end.

