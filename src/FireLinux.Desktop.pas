unit FireLinux.Desktop;

interface

uses
  System.Types, FMX.Forms, FMX.Graphics;

// The caller owns the returned copy of the last client frame. Direct 3D windows read pixels on demand.
function CaptureWindow(Form: TCommonCustomForm): TBitmap;

// On Wayland, route FmuxGen* to a user-approved desktop session instead of our windows.
function BeginRemoteInput: Boolean;

procedure EndRemoteInput;

type
  TCaptureFrame = function(Wnd: Pointer): Pointer;

  TBeginRemote = function: Boolean;

  TEndRemote = procedure;

procedure ConfigureDesktop(Frame: TCaptureFrame; Start: TBeginRemote; Stop: TEndRemote);

function CopyFrame(W, H: Integer; Data: Pointer): Pointer;

function MouseButtonNumber(Button: Integer): Integer;

function WheelSteps(Delta: Single): Integer;

function ModifierState(Key: Cardinal): Integer;

const
  ModifierBase = $20000000;
  ModifierSymbols: array[0..3] of Cardinal = ($FFE1, $FFE3, $FFE9, $FFEB);

type
  TEmitKey = function(Code: Cardinal; Down: Boolean): Boolean;
  // Remember generated modifiers until the *last* key in the chord is released.

  TGeneratedKeys = record
  private
    type
      THeld = record
        Code: Cardinal;
        State: Integer;
      end;
  private
    Held: TArray<THeld>;
    Modifiers: Integer;
    function ChangeModifiers(Target: Integer; Emit: TEmitKey): Boolean;
  public
    function Send(Code: Cardinal; State: Integer; Down: Boolean; Emit: TEmitKey): Boolean;
    procedure ReleaseAll(Emit: TEmitKey);
  end;

implementation

uses
  System.SysUtils, System.Math, System.UITypes, FMX.Platform.Linux,
  FMX.Canvas.Linux, FMUX.Api, FireLinux.Cairo;

var
  GetFrame: TCaptureFrame;
  StartRemote: TBeginRemote;
  StopRemote: TEndRemote;

procedure ConfigureDesktop(Frame: TCaptureFrame; Start: TBeginRemote; Stop: TEndRemote);
begin
  GetFrame := Frame;
  StartRemote := Start;
  StopRemote := Stop;
end;

function CaptureWindow(Form: TCommonCustomForm): TBitmap;
var
  B: Pointer;
begin
  Result := nil;
  if (Form = nil) or not Assigned(GetFrame) or (Form.Handle = nil) then
    Exit;
  B := GetFrame(FormToWnd(Form));
  if B = nil then
    Exit;
  try
    Result := CreateBitmapFromHandle(B);
  finally
    FmuxBitmapDestroy(B);
  end;
end;

function BeginRemoteInput: Boolean;
begin
  Result := Assigned(StartRemote) and StartRemote();
end;

procedure EndRemoteInput;
begin
  if Assigned(StopRemote) then
    StopRemote();
end;

function CopyFrame(W, H: Integer; Data: Pointer): Pointer;
var
  B: PFmuxBitmap;
begin
  Result := nil;
  if (Data = nil) or (W <= 0) or (H <= 0) or (Int64(W) * H > 67108864) then
    Exit;
  B := FmuxBitmapCreate(W, H, nil);
  Move(Data^, B.Data^, W * H * 4);
  Result := B;
end;

function MouseButtonNumber(Button: Integer): Integer;
begin
  // FMUX.Api documents X button numbers, but the FMXLinux sample passes state bits.
  case Button of
    1, FMUX_STATE_LEFT:
      Result := 1;
    2, FMUX_STATE_MIDDLE:
      Result := 2;
    3, FMUX_STATE_RIGHT:
      Result := 3;
  else
    Result := 0;
  end;
end;

function WheelSteps(Delta: Single): Integer;
begin
  if IsNan(Delta) or IsInfinite(Delta) or (Abs(Delta) > 120 * 100) then
    Exit(0);
  // Accept both the FMXLinux sample's notch counts and multiples of WHEEL_DELTA.
  if Abs(Delta) >= 120 then
    Result := Round(Delta / 120)
  else
    Result := Round(Delta);
end;

function ModifierState(Key: Cardinal): Integer;
begin
  case Key of
    vkShift:
      Result := FMUX_STATE_SHIFT;
    vkControl:
      Result := FMUX_STATE_CTRL;
    vkMenu:
      Result := FMUX_STATE_ALT;
    vkLWin, vkRWin:
      Result := FMUX_STATE_SUPER;
  else
    Result := 0;
  end;
end;

const
  Bits: array[0..3] of Integer = (FMUX_STATE_SHIFT, FMUX_STATE_CTRL, FMUX_STATE_ALT, FMUX_STATE_SUPER);

function TGeneratedKeys.ChangeModifiers(Target: Integer; Emit: TEmitKey): Boolean;
var
  I: Integer;
begin
  Result := True;
  for I := Low(Bits) to High(Bits) do
    if (Target xor Modifiers) and Bits[I] <> 0 then
    begin
      if not Emit(ModifierBase + I, Target and Bits[I] <> 0) then
        Exit(False);
      Modifiers := Modifiers xor Bits[I];
    end;
end;

function TGeneratedKeys.Send(Code: Cardinal; State: Integer; Down: Boolean; Emit: TEmitKey): Boolean;
var
  I, Target: Integer;
  H: THeld;
begin
  Result := False;
  if Code = 0 then
    Exit;
  I := High(Held);
  while (I >= 0) and (Held[I].Code <> Code) do
    Dec(I);
  if Down then
  begin
    Target := Modifiers;
    if not ChangeModifiers(Target or State, Emit) or not Emit(Code, True) then
    begin
      ChangeModifiers(Target, Emit);
      Exit;
    end;
    if I < 0 then
    begin
      I := Length(Held);
      SetLength(Held, I + 1);
      Held[I].Code := Code;
    end;
    Held[I].State := State;
    Exit(True);
  end;
  if (I < 0) or not Emit(Code, False) then
    Exit;
  Delete(Held, I, 1);
  Target := 0;
  for H in Held do
    Target := Target or H.State;
  Result := ChangeModifiers(Target, Emit);
end;

procedure TGeneratedKeys.ReleaseAll(Emit: TEmitKey);
var
  I: Integer;
begin
  for I := High(Held) downto 0 do
    Emit(Held[I].Code, False);
  Held := nil;
  ChangeModifiers(0, Emit);
  Modifiers := 0;
end;

end.

