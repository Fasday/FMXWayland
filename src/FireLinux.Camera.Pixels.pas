{ FireLinux: Linux camera formats. MIT license, see LICENSE. }
unit FireLinux.Camera.Pixels;

interface

type
  // Linux videodev2.h, single-planar v4l2_pix_format.
  TCameraFormat = packed record
    Width, Height, PixelFormat, Field, BytesPerLine, SizeImage: Cardinal;
    ColorSpace, Priv, Flags, Encoding, Quantization, Transfer: Cardinal;
  end;

const
  YUYV = $56595559;
  UYVY = $59565955;
  RGB24 = $33424752;
  BGR24 = $33524742;
  BGR32 = $34524742;
  XBGR32 = $34325258;
  ABGR32 = $34325241;
  YUV420 = $32315559;
  YVU420 = $32315659;
  NV12 = $3231564E;
  NV21 = $3132564E;
  GREY = $59455247;
  MJPG = $47504A4D;
  JPEG = $4745504A;
  MaxBufferSize = 128 * 1024 * 1024;

function SupportedFormat(Code: Cardinal): Boolean;

function FrameLayout(var F: TCameraFormat; out Minimum: Integer): Boolean;

function ConvertFrame(F: TCameraFormat; Data: PByte; Count: Integer; out Pixels: TArray<Cardinal>): Boolean;

implementation

uses
  FireLinux.Camera.Jpeg;

function SupportedFormat(Code: Cardinal): Boolean;
begin
  case Code of
    YUYV, UYVY, RGB24, BGR24, BGR32, XBGR32, ABGR32, YUV420, YVU420, NV12, NV21, GREY, MJPG, JPEG:
      Result := True;
  else
    Result := False;
  end;
end;

function FrameLayout(var F: TCameraFormat; out Minimum: Integer): Boolean;
var
  Row: Cardinal;
  Required: Int64;
begin
  Result := False;
  Minimum := 0;
  if (F.Width = 0) or (F.Height = 0) or (F.Width > 16384) or (F.Height > 16384) or
    (F.Width * F.Height > 16777216) or (F.SizeImage > MaxBufferSize) then
    Exit;
  case F.PixelFormat of
    MJPG, JPEG:
      begin
        Minimum := 4;
        Exit(F.SizeImage >= 4);
      end;
    GREY:
      Row := F.Width;
    RGB24, BGR24:
      Row := F.Width * 3;
    BGR32, XBGR32, ABGR32:
      Row := F.Width * 4;
    YUYV, UYVY:
      begin
        if Odd(F.Width) then
          Exit;
        Row := F.Width * 2;
      end;
    YUV420, YVU420, NV12, NV21:
      begin
        if Odd(F.Width) or Odd(F.Height) or Odd(F.BytesPerLine) then
          Exit;
        Row := F.Width;
      end;
  else
    Exit;
  end;
  if F.BytesPerLine = 0 then
    F.BytesPerLine := Row;
  if (F.BytesPerLine < Row) or (F.BytesPerLine > MaxBufferSize) then
    Exit;
  Required := Int64(F.Height) * F.BytesPerLine;
  case F.PixelFormat of
    NV12, NV21:
      Required := Required + Required div 2 - F.BytesPerLine + Row;
    YUV420, YVU420:
      Required := Required + Required div 2 - (F.BytesPerLine - Row) div 2;
  else
    Required := Required - F.BytesPerLine + Row;
  end;
  if Required > MaxBufferSize then
    Exit;
  Minimum := Required;
  if F.SizeImage = 0 then
    F.SizeImage := Minimum;
  Result := F.SizeImage >= Cardinal(Minimum);
end;

function Clip(Value: Integer): Cardinal; inline;
begin
  if Value < 0 then
    Exit(0);
  if Value >= 65536 then
    Exit(255);
  Result := Value shr 8;
end;

function ConvertFrame(F: TCameraFormat; Data: PByte; Count: Integer; out Pixels: TArray<Cardinal>): Boolean;
var
  Minimum, W, H, Stride, YScale, Bias, RV, GU, GV, BU, U, V, Offset: Integer;
  Src, Chroma, Second: PByte;
  Dst: PCardinal;

  procedure Pair(Y0, Y1: Integer);
  begin
    Dec(U, 128);
    Dec(V, 128);
    var R := Bias + RV * V;
    var G := Bias - GU * U - GV * V;
    var B := Bias + BU * U;
    Y0 := Y0 * YScale;
    Y1 := Y1 * YScale;
    Dst^ := $FF000000 or (Clip(Y0 + R) shl 16) or (Clip(Y0 + G) shl 8) or Clip(Y0 + B);
    Inc(Dst);
    Dst^ := $FF000000 or (Clip(Y1 + R) shl 16) or (Clip(Y1 + G) shl 8) or Clip(Y1 + B);
    Inc(Dst);
  end;

begin
  Result := False;
  if (Data = nil) or not FrameLayout(F, Minimum) or (Count < Minimum) or (Count > MaxBufferSize) then
    Exit;
  W := F.Width;
  H := F.Height;
  Stride := F.BytesPerLine;
  if (F.PixelFormat = MJPG) or (F.PixelFormat = JPEG) then
    Exit(DecodeCameraJPEG(Data, Count, W, H, Pixels));

  // V4L2 default YCbCr encoding follows colorspace. JPEG uses full range.
  var HD := (F.Encoding = 2) or ((F.Encoding = 0) and (F.ColorSpace = 3));
  if (F.Quantization = 1) or ((F.Quantization = 0) and (F.ColorSpace = 7)) then
  begin
    YScale := 256;
    Bias := 128;
    if HD then
    begin
      RV := 403;
      GU := 48;
      GV := 120;
      BU := 475;
    end
    else
    begin
      RV := 359;
      GU := 88;
      GV := 183;
      BU := 454;
    end;
  end
  else
  begin
    YScale := 298;
    Bias := 128 - 16 * YScale;
    if HD then
    begin
      RV := 459;
      GU := 55;
      GV := 136;
      BU := 541;
    end
    else
    begin
      RV := 409;
      GU := 100;
      GV := 208;
      BU := 516;
    end;
  end;
  SetLength(Pixels, W * H);
  Dst := @Pixels[0];
  for var Y := 0 to H - 1 do
  begin
    Src := Data + Y * Stride;
    case F.PixelFormat of
      YUYV, UYVY:
        for var X := 1 to W div 2 do
        begin
          if F.PixelFormat = YUYV then
          begin
            U := Src[1];
            V := Src[3];
            Pair(Src[0], Src[2]);
          end
          else
          begin
            U := Src[0];
            V := Src[2];
            Pair(Src[1], Src[3]);
          end;
          Inc(Src, 4);
        end;
      NV12, NV21:
        begin
          Chroma := Data + (H + Y div 2) * Stride;
          Offset := Ord(F.PixelFormat = NV21);
          for var X := 1 to W div 2 do
          begin
            U := Chroma[Offset];
            V := Chroma[1 - Offset];
            Pair(Src[0], Src[1]);
            Inc(Chroma, 2);
            Inc(Src, 2);
          end;
        end;
      YUV420, YVU420:
        begin
          Chroma := Data + H * Stride + (Y div 2) * (Stride div 2);
          Second := Chroma + H * Stride div 4;
          for var X := 0 to W div 2 - 1 do
          begin
            if F.PixelFormat = YUV420 then
            begin
              U := Chroma[X];
              V := Second[X];
            end
            else
            begin
              U := Second[X];
              V := Chroma[X];
            end;
            Pair(Src[0], Src[1]);
            Inc(Src, 2);
          end;
        end;
      GREY:
        for var X := 0 to W - 1 do
        begin
          Dst^ := $FF000000 or (Src[X] * $010101);
          Inc(Dst);
        end;
      RGB24, BGR24:
        begin
          Offset := 2 * Ord(F.PixelFormat = BGR24);
          for var X := 1 to W do
          begin
            Dst^ := $FF000000 or (Src[Offset] shl 16) or (Src[1] shl 8) or Src[2 - Offset];
            Inc(Src, 3);
            Inc(Dst);
          end;
        end;
      BGR32, XBGR32, ABGR32:
        for var X := 1 to W do
        begin
          Dst^ := $FF000000 or PCardinal(Src)^;
          Inc(Src, 4);
          Inc(Dst);
        end;
    end;
  end;
  Result := True;
end;

end.

