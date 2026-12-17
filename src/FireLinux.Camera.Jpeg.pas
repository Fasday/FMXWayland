{ Baseline MJPEG decoder }
unit FireLinux.Camera.Jpeg;

interface

function DecodeCameraJPEG(Source: PByte; Count, Width, Height: Integer; out Pixels: TArray<Cardinal>): Boolean;

implementation

uses
  System.SysUtils, System.Math;

type
  EJPEGDecode = class(Exception);

  THuffTable = record
    Valid: Boolean;
    MinCode, MaxCode, ValPtr: array[1..16] of Integer;
    Values: array[0..255] of Byte;
  end;

  TComponent = record
    Id, H, V, Tq, Td, Ta, Pred, BlocksW, BlocksH: Integer;
    ScaleX, ScaleY, LastX, LastY: Integer;
    Decoded: Boolean;
    Data: TBytes;
  end;

  TBits = record
    Data: PByte;
    Limit: Integer;
    Pos, Count, Buffer: Integer;
    function Bit: Integer;
    function Bits(N: Integer): Integer;
    procedure Align(AllowZeroPadding: Boolean = False);
  end;

const
  ZigZag: array[0..63] of Byte = (
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63);


  // ITU T.81 Annex K, tables K.3 through K.6. UVC cameras may omit DHT.
  StandardHuffman: array[0..415] of Byte = (
    $00, $00, $01, $05, $01, $01, $01, $01, $01, $01, $00, $00, $00, $00, $00, $00,
    $00, $00, $01, $02, $03, $04, $05, $06, $07, $08, $09, $0A, $0B, $10, $00, $02,
    $01, $03, $03, $02, $04, $03, $05, $05, $04, $04, $00, $00, $01, $7D, $01, $02,
    $03, $00, $04, $11, $05, $12, $21, $31, $41, $06, $13, $51, $61, $07, $22, $71,
    $14, $32, $81, $91, $A1, $08, $23, $42, $B1, $C1, $15, $52, $D1, $F0, $24, $33,
    $62, $72, $82, $09, $0A, $16, $17, $18, $19, $1A, $25, $26, $27, $28, $29, $2A,
    $34, $35, $36, $37, $38, $39, $3A, $43, $44, $45, $46, $47, $48, $49, $4A, $53,
    $54, $55, $56, $57, $58, $59, $5A, $63, $64, $65, $66, $67, $68, $69, $6A, $73,
    $74, $75, $76, $77, $78, $79, $7A, $83, $84, $85, $86, $87, $88, $89, $8A, $92,
    $93, $94, $95, $96, $97, $98, $99, $9A, $A2, $A3, $A4, $A5, $A6, $A7, $A8, $A9,
    $AA, $B2, $B3, $B4, $B5, $B6, $B7, $B8, $B9, $BA, $C2, $C3, $C4, $C5, $C6, $C7,
    $C8, $C9, $CA, $D2, $D3, $D4, $D5, $D6, $D7, $D8, $D9, $DA, $E1, $E2, $E3, $E4,
    $E5, $E6, $E7, $E8, $E9, $EA, $F1, $F2, $F3, $F4, $F5, $F6, $F7, $F8, $F9, $FA,
    $01, $00, $03, $01, $01, $01, $01, $01, $01, $01, $01, $01, $00, $00, $00, $00,
    $00, $00, $01, $02, $03, $04, $05, $06, $07, $08, $09, $0A, $0B, $11, $00, $02,
    $01, $02, $04, $04, $03, $04, $07, $05, $04, $04, $00, $01, $02, $77, $00, $01,
    $02, $03, $11, $04, $05, $21, $31, $06, $12, $41, $51, $07, $61, $71, $13, $22,
    $32, $81, $08, $14, $42, $91, $A1, $B1, $C1, $09, $23, $33, $52, $F0, $15, $62,
    $72, $D1, $0A, $16, $24, $34, $E1, $25, $F1, $17, $18, $19, $1A, $26, $27, $28,
    $29, $2A, $35, $36, $37, $38, $39, $3A, $43, $44, $45, $46, $47, $48, $49, $4A,
    $53, $54, $55, $56, $57, $58, $59, $5A, $63, $64, $65, $66, $67, $68, $69, $6A,
    $73, $74, $75, $76, $77, $78, $79, $7A, $82, $83, $84, $85, $86, $87, $88, $89,
    $8A, $92, $93, $94, $95, $96, $97, $98, $99, $9A, $A2, $A3, $A4, $A5, $A6, $A7,
    $A8, $A9, $AA, $B2, $B3, $B4, $B5, $B6, $B7, $B8, $B9, $BA, $C2, $C3, $C4, $C5,
    $C6, $C7, $C8, $C9, $CA, $D2, $D3, $D4, $D5, $D6, $D7, $D8, $D9, $DA, $E2, $E3,
    $E4, $E5, $E6, $E7, $E8, $E9, $EA, $F2, $F3, $F4, $F5, $F6, $F7, $F8, $F9, $FA);

procedure Bad;
begin
  raise EJPEGDecode.Create('Invalid MJPEG frame');
end;

function TBits.Bit: Integer;
begin
  if Count = 0 then
  begin
    if Pos >= Limit then
      Bad;
    Buffer := Data[Pos];
    Inc(Pos);
    if Buffer = $FF then
    begin
      if (Pos >= Limit) or (Data[Pos] <> 0) then
        Bad;
      Inc(Pos);
    end;
    Count := 8;
  end;
  Dec(Count);
  Result := (Buffer shr Count) and 1;
end;

function TBits.Bits(N: Integer): Integer;
begin
  Result := 0;
  for var K := 1 to N do
    Result := (Result shl 1) or Bit;
end;

procedure TBits.Align(AllowZeroPadding: Boolean);
begin
  var Mask := (1 shl Count) - 1;
  var Padding := Buffer and Mask;
  if (Padding <> Mask) and not (AllowZeroPadding and (Padding = 0)) then
    Bad;
  Count := 0;
end;

function Huff(var B: TBits; const T: THuffTable): Integer;
begin
  if not T.Valid then
    Bad;
  var Code := 0;
  for var L := 1 to 16 do
  begin
    Code := (Code shl 1) or B.Bit;
    if (T.MaxCode[L] >= 0) and (Code >= T.MinCode[L]) and (Code <= T.MaxCode[L]) then
      Exit(T.Values[T.ValPtr[L] + Code - T.MinCode[L]]);
  end;
  Bad;
  Result := 0;
end;

function Extend(Value, Size: Integer): Integer;
begin
  Result := Value;
  if (Size > 0) and (Value < (1 shl (Size - 1))) then
    Result := Value - (1 shl Size) + 1;
end;

// Integer inverse DCT (scaled, separable, 13-bit constants).
procedure Idct(var Blk: array of Integer; Dest: PByte; Stride: Integer);
const
  C1 = 4017;
  C2 = 3784;
  C3 = 3406;
  C5 = 2276;
  C6 = 1567;
  C7 = 799;
  S = 2896;
var
  W: array[0..63] of Int64;
begin
  for var I := 0 to 7 do
  begin
    var X0 := Int64(Blk[I * 8 + 0]);
    var X1 := Int64(Blk[I * 8 + 1]);
    var X2 := Int64(Blk[I * 8 + 2]);
    var X3 := Int64(Blk[I * 8 + 3]);
    var X4 := Int64(Blk[I * 8 + 4]);
    var X5 := Int64(Blk[I * 8 + 5]);
    var X6 := Int64(Blk[I * 8 + 6]);
    var X7 := Int64(Blk[I * 8 + 7]);
    var A0 := (X0 + X4) * S;
    var A1 := (X0 - X4) * S;
    var A2 := X2 * C6 - X6 * C2;
    var A3 := X2 * C2 + X6 * C6;
    var E0 := A0 + A3;
    var E3 := A0 - A3;
    var E1 := A1 + A2;
    var E2 := A1 - A2;
    var O0 := X1 * C1 + X3 * C3 + X5 * C5 + X7 * C7;
    var O1 := X1 * C3 - X3 * C7 - X5 * C1 - X7 * C5;
    var O2 := X1 * C5 - X3 * C1 + X5 * C7 + X7 * C3;
    var O3 := X1 * C7 - X3 * C5 + X5 * C3 - X7 * C1;
    W[I * 8 + 0] := (E0 + O0 + 1024) div 2048;
    W[I * 8 + 7] := (E0 - O0 + 1024) div 2048;
    W[I * 8 + 1] := (E1 + O1 + 1024) div 2048;
    W[I * 8 + 6] := (E1 - O1 + 1024) div 2048;
    W[I * 8 + 2] := (E2 + O2 + 1024) div 2048;
    W[I * 8 + 5] := (E2 - O2 + 1024) div 2048;
    W[I * 8 + 3] := (E3 + O3 + 1024) div 2048;
    W[I * 8 + 4] := (E3 - O3 + 1024) div 2048;
  end;
  for var I := 0 to 7 do
  begin
    var X0 := W[0 * 8 + I];
    var X1 := W[1 * 8 + I];
    var X2 := W[2 * 8 + I];
    var X3 := W[3 * 8 + I];
    var X4 := W[4 * 8 + I];
    var X5 := W[5 * 8 + I];
    var X6 := W[6 * 8 + I];
    var X7 := W[7 * 8 + I];
    var A0 := (X0 + X4) * S;
    var A1 := (X0 - X4) * S;
    var A2 := X2 * C6 - X6 * C2;
    var A3 := X2 * C2 + X6 * C6;
    var E0 := A0 + A3;
    var E3 := A0 - A3;
    var E1 := A1 + A2;
    var E2 := A1 - A2;
    var O0 := X1 * C1 + X3 * C3 + X5 * C5 + X7 * C7;
    var O1 := X1 * C3 - X3 * C7 - X5 * C1 - X7 * C5;
    var O2 := X1 * C5 - X3 * C1 + X5 * C7 + X7 * C3;
    var O3 := X1 * C7 - X3 * C5 + X5 * C3 - X7 * C1;
    var R: array[0..7] of Int64;
    R[0] := E0 + O0;
    R[7] := E0 - O0;
    R[1] := E1 + O1;
    R[6] := E1 - O1;
    R[2] := E2 + O2;
    R[5] := E2 - O2;
    R[3] := E3 + O3;
    R[4] := E3 - O3;
    for var Y := 0 to 7 do
    begin
      // Rows were scaled by 4096/2048, columns by 4096 and 8 for the DCT's normalisation.
      var V := R[Y];
      if V >= 0 then
        V := (V + 16384) shr 15
      else
        V := -((-V + 16383) shr 15);
      Inc(V, 128);
      if V < 0 then
        V := 0
      else if V > 255 then
        V := 255;
      Dest[Y * Stride + I] := V;
    end;
  end;
end;

procedure ReadFrame(Source: PByte; Count, Width, Height: Integer; out Pixels: TArray<Cardinal>);
var
  Data: PByte;
  Quant: array[0..3, 0..63] of Integer;
  QuantValid: array[0..3] of Boolean;
  DC, AC: array[0..3] of THuffTable;
  Comps: array[0..2] of TComponent;
  At, EndSegment, NComp, Restart, HMax, VMax, Adobe: Integer;
  Frame: Boolean;

  procedure Need(Count: Integer);
  begin
    if (Count < 0) or (At > EndSegment - Count) then
      Bad;
  end;

  function U8: Integer;
  begin
    Need(1);
    Result := Data[At];
    Inc(At);
  end;

  function U16: Integer;
  begin
    Result := U8 shl 8;
    Result := Result or U8;
  end;

  function Marker: Integer;
  begin
    EndSegment := Count;
    if U8 <> $FF then
      Bad;
    repeat
      Result := U8
    until Result <> $FF;
    if Result = 0 then
      Bad;
  end;

  procedure QuantTable;
  begin
    while At < EndSegment do
    begin
      var Spec := U8;
      var Precision := Spec shr 4;
      var Table := Spec and 15;
      if (Precision > 1) or (Table > 3) then
        Bad;
      Need(64 * (Precision + 1));
      for var K := 0 to 63 do
      begin
        var V := U8;
        if Precision = 1 then
          V := (V shl 8) or U8;
        if V = 0 then
          Bad;
        Quant[Table, ZigZag[K]] := V;
      end;
      QuantValid[Table] := True;
    end;
  end;

  procedure HuffTable;
  begin
    while At < EndSegment do
    begin
      var Spec := U8;
      var Kind := Spec shr 4;
      var Table := Spec and 15;
      if (Kind > 1) or (Table > 3) then
        Bad;
      var T: THuffTable;
      T := Default(THuffTable);
      var Code := 0;
      var Count := 0;
      for var L := 1 to 16 do
      begin
        var N := U8;
        T.MinCode[L] := Code;
        T.MaxCode[L] := -1;
        T.ValPtr[L] := Count;
        if N > 0 then
          T.MaxCode[L] := Code + N - 1;
        Inc(Code, N);
        Inc(Count, N);
        if (Code >= (1 shl L)) or (Count > 256) then
          Bad;
        Code := Code shl 1;
      end;
      if Count = 0 then
        Bad;
      Need(Count);
      for var K := 0 to Count - 1 do
        T.Values[K] := U8;
      T.Valid := True;
      if Kind = 0 then
        DC[Table] := T
      else
        AC[Table] := T;
    end;
  end;

  procedure FrameHeader;
  begin
    if Frame then
      Bad;
    if U8 <> 8 then
      Bad;
    if U16 <> Height then
      Bad;
    if U16 <> Width then
      Bad;
    NComp := U8;
    if (NComp <> 1) and (NComp <> 3) then
      Bad;
    Need(NComp * 3);
    HMax := 1;
    VMax := 1;
    var Blocks := 0;
    for var C := 0 to NComp - 1 do
    begin
      var Id := U8;
      var Spec := U8;
      var Q := U8;
      for var Previous := 0 to C - 1 do
        if Comps[Previous].Id = Id then
          Bad;
      Comps[C].Decoded := False;
      Comps[C].Id := Id;
      Comps[C].H := Spec shr 4;
      Comps[C].V := Spec and 15;
      Comps[C].Tq := Q;
      if (Q > 3) or (Comps[C].H < 1) or (Comps[C].H > 4) or (Comps[C].V < 1) or (Comps[C].V > 4) then
        Bad;
      HMax := Max(HMax, Comps[C].H);
      VMax := Max(VMax, Comps[C].V);
      Inc(Blocks, Comps[C].H * Comps[C].V);
    end;
    if (Blocks > 10) and (NComp > 1) then
      Bad;
    if NComp = 1 then
    begin
      HMax := 1;
      VMax := 1;
      Comps[0].H := 1;
      Comps[0].V := 1;
    end;
    Frame := True;
    var Total: Int64 := 0;
    for var C := 0 to NComp - 1 do
    begin
      if (HMax mod Comps[C].H <> 0) or (VMax mod Comps[C].V <> 0) then
        Bad;
      Comps[C].ScaleX := HMax div Comps[C].H;
      Comps[C].ScaleY := VMax div Comps[C].V;
      Comps[C].LastX := (Width - 1) div Comps[C].ScaleX;
      Comps[C].LastY := (Height - 1) div Comps[C].ScaleY;
      Comps[C].BlocksW := ((Width + 8 * HMax - 1) div (8 * HMax)) * Comps[C].H;
      Comps[C].BlocksH := ((Height + 8 * VMax - 1) div (8 * VMax)) * Comps[C].V;
      var Size := Int64(Comps[C].BlocksW) * Comps[C].BlocksH * 64;
      Inc(Total, Size);
      if (Total > Int64(Width) * Height * 4 + 3072) or (Size > High(Integer)) then
        Bad;
      SetLength(Comps[C].Data, Integer(Size));
    end;
  end;

  procedure Scan;
  var
    B: TBits;
    SS, SE: Integer;

    procedure Block(C, X, Y: Integer);
    begin
      var Coefficients: array[0..63] of Integer;
      FillChar(Coefficients, SizeOf(Coefficients), 0);
      var Size := Huff(B, DC[Comps[C].Td]);
      if Size > 11 then
        Bad;
      Inc(Comps[C].Pred, Extend(B.Bits(Size), Size));
      if (Comps[C].Pred < -2048) or (Comps[C].Pred > 2047) then
        Bad;
      Coefficients[0] := Comps[C].Pred * Quant[Comps[C].Tq, 0];
      var K := 1;
      while K < 64 do
      begin
        var RS := Huff(B, AC[Comps[C].Ta]);
        var Run := RS shr 4;
        var S := RS and 15;
        if S = 0 then
        begin
          if Run = 0 then
            Break;
          if Run <> 15 then
            Bad;
          Inc(K, 16);
          if K > 64 then
            Bad;
          Continue;
        end;
        if S > 10 then
          Bad;
        Inc(K, Run);
        if K >= 64 then
          Bad;
        Coefficients[ZigZag[K]] := Extend(B.Bits(S), S) * Quant[Comps[C].Tq, ZigZag[K]];
        Inc(K);
      end;
      var Stride := Comps[C].BlocksW * 8;
      Idct(Coefficients, @Comps[C].Data[Y * 8 * Stride + X * 8], Stride);
    end;

  begin
    if not Frame then
      Bad;
    var NS := U8;
    if (NS < 1) or (NS > NComp) then
      Bad;
    var Selected: array[0..2] of Integer;
    for var S := 0 to NS - 1 do
    begin
      var Id := U8;
      var Spec := U8;
      var C := 0;
      while (C < NComp) and (Comps[C].Id <> Id) do
        Inc(C);
      if (C = NComp) or (Spec shr 4 > 3) or (Spec and 15 > 3) then
        Bad;
      for var Previous := 0 to S - 1 do
        if Selected[Previous] = C then
          Bad;
      if Comps[C].Decoded then
        Bad;
      Selected[S] := C;
      Comps[C].Td := Spec shr 4;
      Comps[C].Ta := Spec and 15;
      Comps[C].Pred := 0;
      if not QuantValid[Comps[C].Tq] then
        Bad;
    end;
    SS := U8;
    SE := U8;
    var Approx := U8;
    if At <> EndSegment then
      Bad;
    if (SS <> 0) or (SE <> 63) or (Approx <> 0) then
      Bad;
    var McusX := (Width + 8 * HMax - 1) div (8 * HMax);
    var McusY := (Height + 8 * VMax - 1) div (8 * VMax);
    if NS = 1 then
    begin
      var C := Selected[0];
      McusX := (Width * Comps[C].H + 8 * HMax - 1) div (8 * HMax);
      McusY := (Height * Comps[C].V + 8 * VMax - 1) div (8 * VMax);
    end;
    B := Default(TBits);
    B.Data := Data;
    B.Limit := Count;
    B.Pos := At;
    var Number := 0;
    var RST := 0;
    for var MY := 0 to McusY - 1 do
      for var MX := 0 to McusX - 1 do
      begin
        if (Restart > 0) and (Number > 0) and (Number mod Restart = 0) then
        begin
          B.Align;
          At := B.Pos;
          if Marker <> $D0 + RST then
            Bad;
          RST := (RST + 1) and 7;
          B.Pos := At;
          for var S := 0 to NS - 1 do
            Comps[Selected[S]].Pred := 0;
        end;
        for var S := 0 to NS - 1 do
        begin
          var C := Selected[S];
          if NS = 1 then
            Block(C, MX, MY)
          else
            for var Y := 0 to Comps[C].V - 1 do
              for var X := 0 to Comps[C].H - 1 do
                Block(C, MX * Comps[C].H + X, MY * Comps[C].V + Y);
        end;
        Inc(Number);
      end;

    B.Align(True);
    At := B.Pos;
    for var S := 0 to NS - 1 do
      Comps[Selected[S]].Decoded := True;
  end;

  function Sample(const C: TComponent; X, Y: Integer): Integer;
  begin
    var Stride := 8 * C.BlocksW;
    if (C.ScaleX = 1) and (C.ScaleY = 1) then
      Exit(C.Data[Y * Stride + X]);
    // Chroma samples in 4:2:2 and 4:2:0 JPEG are centered between luma
    // samples. Interpolate at quarter intervals, clamping the visible edges.
    if (C.ScaleX = 2) and (C.ScaleY <= 2) then
    begin
      var Left := X shr 1;
      var Other := EnsureRange(Left + 2 * (X and 1) - 1, 0, C.LastX);
      if C.ScaleY = 1 then
      begin
        var Row := Y * Stride;
        Exit((3 * C.Data[Row + Left] + C.Data[Row + Other] + 1 + (X and 1)) shr 2);
      end;
      var Top := (Y shr 1) * Stride;
      var Adjacent := EnsureRange((Y shr 1) + 2 * (Y and 1) - 1, 0, C.LastY) * Stride;
      Exit((9 * C.Data[Top + Left] + 3 * (C.Data[Top + Other] + C.Data[Adjacent + Left]) +
        C.Data[Adjacent + Other] + 8 - (X and 1)) shr 4);
    end;
    Result := C.Data[(Y div C.ScaleY) * Stride + X div C.ScaleX];
  end;

  function Channel(V: Integer): Cardinal; inline;
  begin
    if V < 0 then
      Exit(0);
    if V >= 65536 then
      Exit(255);
    Result := V shr 8;
  end;

begin
  if (Count < 4) or (Source[0] <> $FF) or (Source[1] <> $D8) then
    Bad;
  FillChar(QuantValid, SizeOf(QuantValid), 0);
  FillChar(DC, SizeOf(DC), 0);
  FillChar(AC, SizeOf(AC), 0);
  Data := @StandardHuffman[0];
  At := 0;
  EndSegment := SizeOf(StandardHuffman);
  HuffTable;
  Data := Source;
  Frame := False;
  NComp := 0;
  Restart := 0;
  Adobe := -1;
  At := 2;
  repeat
    var M := Marker;
    if M = $D9 then
      Break;
    if (M = $D8) or (M = $01) or ((M >= $D0) and (M <= $D7)) then
      Bad;
    var Start := At;
    var Size := U16;
    if (Size < 2) or (Size > Count - Start) then
      Bad;
    EndSegment := Start + Size;
    case M of
      $DB:
        QuantTable;
      $C4:
        HuffTable;
      $DD:
        begin
          if Size <> 4 then
            Bad;
          Restart := U16;
        end;
      $C0, $C1:
        begin
          FrameHeader;
          if At <> EndSegment then
            Bad;
        end;
      $DA:
        begin
          Scan;
          Continue;
        end;
      $EE:
        if (EndSegment - At >= 12) and (Data[At] = Ord('A')) and (Data[At + 1] = Ord('d')) and
          (Data[At + 2] = Ord('o')) and (Data[At + 3] = Ord('b')) and (Data[At + 4] = Ord('e')) then
          Adobe := Data[At + 11];
      $E0..$ED, $EF, $FE:
        ;
    else
      Bad;
    end;
    At := EndSegment;
  until False;
  if not Frame then
    Bad;
  for var C := 0 to NComp - 1 do
    if not Comps[C].Decoded then
      Bad;
  if Adobe > 1 then
    Bad;
  var RGB := (Adobe = 0) or ((Comps[0].Id = Ord('R')) and (Comps[1].Id = Ord('G')) and
    (Comps[2].Id = Ord('B')));
  SetLength(Pixels, Width * Height);
  var Dest := PCardinal(@Pixels[0]);
  for var Y := 0 to Height - 1 do
    for var X := 0 to Width - 1 do
    begin
      var L := Sample(Comps[0], X, Y);
      if NComp = 1 then
        Dest^ := $FF000000 or Cardinal(L * $010101)
      else
      begin
        var U := Sample(Comps[1], X, Y);
        var V := Sample(Comps[2], X, Y);
        if RGB then
          Dest^ := $FF000000 or Cardinal((L shl 16) or (U shl 8) or V)
        else
        begin
          L := L * 256 + 128;
          Dec(U, 128);
          Dec(V, 128);
          Dest^ := $FF000000 or (Channel(L + 359 * V) shl 16) or
            (Channel(L - 88 * U - 183 * V) shl 8) or Channel(L + 454 * U);
        end;
      end;
      Inc(Dest);
    end;
end;

function DecodeCameraJPEG(Source: PByte; Count, Width, Height: Integer; out Pixels: TArray<Cardinal>): Boolean;
begin
  Result := False;
  if (Source = nil) or (Width <= 0) or (Height <= 0) or (Int64(Width) * Height > 16777216) then
    Exit;
  try
    ReadFrame(Source, Count, Width, Height, Pixels);
    Result := True;
  except
    on EJPEGDecode do
      Pixels := nil;
  end;
end;

end.

