/// <summary>FMX's default Linux canvas (FMX.Canvas.Linux, TLinuxCanvas: used when GlobalUseSkia is False) served
/// through the FMUX canvas, text layout and bitmap codec functions, on the system's cairo, Pango and
/// gdk-pixbuf (loaded at run time, FireLinux.CairoApi).</summary>
/// <remarks>The FMUX context handle is a TCairoContext: over a window frame (CreateCairoFrame, made by
/// FireLinux.Wayland.Fmux for each paint) or over an FMUX bitmap (FmuxCreateContext, for TBitmap canvases). What
/// TLinuxCanvas expects: solid colors arrive with the opacity already in their alpha, gradients and bitmap brushes
/// get it as the argument of FmuxCanvasFill/FmuxCanvasStroke; dash lengths are in units of the stroke width; FMX's
/// radial gradients run from the edge (offset 0) to the center (offset 1).</remarks>
unit FireLinux.Cairo;

interface

uses
  System.Types, System.SysUtils;

type
  /// <summary>An FMUX bitmap: plain memory, premultiplied BGRA (as CAIRO_FORMAT_ARGB32), 4 bytes per pixel, no
  /// padding. Shared with the bitmap functions of FireLinux.Wayland.Fmux.</summary>
  TFmuxBitmap = record
    Width, Height: Integer;
    Data: Pointer;
    OwnsData: Boolean;
  end;

  PFmuxBitmap = ^TFmuxBitmap;

/// <summary>Assigns the canvas, text layout and bitmap codec functions of FMUX.Api.</summary>
procedure AssignCairoApi;

function FinishCairoPDF(Document: Pointer): Boolean;

function CairoPDFPage(Context: Pointer): Boolean;

procedure SetPrintLandscape(Context: Pointer; ShortEdge: Double);
/// <summary>A cairo context over the pixels of a window frame (premultiplied BGRA, Stride bytes per row), scaled by
/// Scale (buffer pixels per logical pixel). Free it with DestroyCairoFrame.</summary>

function CreateCairoFrame(Bits: Pointer; Width, Height, Stride: Integer; Scale: Single): Pointer;
/// <summary>Frees a context of CreateCairoFrame or FmuxCreateContext.</summary>

procedure DestroyCairoFrame(Context: Pointer); cdecl;
/// <summary>True when Context is a context of this unit (FMX's cairo canvas), not a PRasterFrame (Skia canvas).</summary>

function IsCairoContext(Context: Pointer): Boolean;
/// <summary>FmuxCanvasDrawBitmap for cairo contexts.</summary>

procedure CairoDrawBitmap(Context, Bitmap: Pointer; Src, Dst: System.Types.TRectF; Opacity: Single; HighSpeed: Boolean); cdecl;

function EncodeBitmapPng(Pixels: Pointer; W, H, MaxBytes: Integer; out Bytes: TBytes): Boolean;

function DecodeBitmapBytes(const Bytes: TBytes; MaxPixels: Integer; out W, H: Integer; out Pixels: TBytes): Boolean;

implementation

uses
  System.Classes, System.UITypes, System.Math, System.Generics.Collections,
  FMX.Platform, FMX.Forms, FMX.Graphics, FMX.TextLayout, FMX.Canvas.Linux,
  FMX.Types, FMX.Types3D, FMX.Canvas.GPU, FireLinux.Vulkan,
  FireLinux.VulkanCanvas, FMUX.Api, FireLinux.CairoApi, FireLinux.Log;

type
  /// <summary>What FmuxSave/FmuxRestore keep besides cairo's own state.</summary>
  TCairoState = record
    AlphaInSource: Boolean;
    Degenerate: Boolean;
  end;

  TCairoPDF = class
    Surface, UserData: Pointer;
    Writer: TFmuxPDFWriter;
    Failed: Boolean;
    destructor Destroy; override;
  end;

  TCairoContext = class
    PDF: Boolean;
    LandscapeEdge: Double;
    Surface, Cr: Pointer;
    Scale: Double;
    /// <summary>The current source already carries FMX's opacity (solid colors: TLinuxCanvas multiplies it into the
    /// color); gradients and bitmaps get it at Fill/Stroke.</summary>
    AlphaInSource: Boolean;
    /// <summary>FMX set a matrix that cannot be inverted (a control scaled to 0): cairo would go into a permanent
    /// error state, so it keeps the previous matrix and nothing is drawn until the next valid one.</summary>
    Degenerate: Boolean;
    States: TList<TCairoState>;
    constructor CreatePDF(Doc: TCairoPDF);
    constructor Create(Bits: Pointer; Width, Height, Stride: Integer; AScale: Double);
    destructor Destroy; override;
    procedure CreateCr;
  end;

  /// <summary>A Pango layout and the UTF-16 -> UTF-8 index map of its text.</summary>
  TCairoText = class
    Layout: Pointer;
    Decorated: Boolean;
    Sprite: TBitmap;
    SpriteColor: TAlphaColor;
    SpriteScale: Single;
    SpriteBounds: TRectF;
    GroupOpacity: Single;
    Text: string;
    Utf8: UTF8String;
    /// <summary>Byte offset in Utf8 of each UTF-16 index of Text (the low surrogate of a pair has the offset of its
    /// character), plus the length at Length(Text).</summary>
    ByteOffsets: TArray<Integer>;
    destructor Destroy; override;
    procedure SetText(const Value: string);
    function ByteIndex(Index: Integer): Integer;
    function CharIndex(Index, Trailing: Integer): Integer;
  end;

function C(Context: Pointer): TCairoContext; inline;
begin
  Result := TCairoContext(Context);
end;

// FMXLinux names the document surface "PDFContext". FmuxCreateContext
// creates a separate drawing context on this surface for each BeginScene.
function WritePDF(Closure, Data: Pointer; Count: Cardinal): Integer; cdecl;
const
  WriteError = 11; // CAIRO_STATUS_WRITE_ERROR
var
  Doc: TCairoPDF;
begin
  Doc := TCairoPDF(Closure);
  Result := WriteError;
  if Doc.Failed then
    Exit;
  try
    if (Count = 0) or Doc.Writer(Doc.UserData, Data, Count) then
      Exit(0);
  except
    // Do not unwind a Delphi exception through Cairo's C frames.
    on E: Exception do
      WlLogOnce('pdf-writer', E.Message);
  end;
  Doc.Failed := True;
end;

destructor TCairoPDF.Destroy;
begin
  if Surface <> nil then
  begin
    cairo_surface_finish(Surface);
    cairo_surface_destroy(Surface);
  end;
  inherited;
end;

function CreatePDFContext(UserData: Pointer; Writer: TFmuxPDFWriter; W, H: Single): Pointer; cdecl;
var
  Doc: TCairoPDF;
begin
  Result := nil;
  if not Assigned(Writer) or not (W > 0) or not (H > 0) or IsInfinite(W) or IsInfinite(H) then
    Exit;
  try
    LoadPDFLibrary;
    Doc := TCairoPDF.Create;
    try
      Doc.UserData := UserData;
      Doc.Writer := Writer;
      Doc.Surface := cairo_pdf_surface_create_for_stream(@WritePDF, Doc, W, H);
      if cairo_surface_status(Doc.Surface) <> 0 then
        Exit;
      Result := Doc;
      Doc := nil;
    finally
      Doc.Free;
    end;
  except
    on E: Exception do
      WlLogOnce('pdf-create', E.Message);
  end;
end;

function FinishCairoPDF(Document: Pointer): Boolean;
var
  Doc: TCairoPDF;
begin
  Doc := Document;
  if Doc = nil then
    Exit(False);
  // Final font subsets and the cross reference table are written by finish.
  cairo_surface_finish(Doc.Surface);
  Result := not Doc.Failed and (cairo_surface_status(Doc.Surface) = 0);
end;

procedure DestroyPDFContext(Document: Pointer); cdecl;
begin
  if Document = nil then
    Exit;
  try
    if not FinishCairoPDF(Document) then
      WlLogOnce('pdf-finish', 'Could not finish PDF stream');
  finally
    TCairoPDF(Document).Free;
  end;
end;

constructor TCairoContext.CreatePDF(Doc: TCairoPDF);
begin
  inherited Create;
  Scale := 1;
  PDF := True;
  Surface := cairo_surface_reference(Doc.Surface);
  States := TList<TCairoState>.Create;
  CreateCr;
end;

function CairoPDFPage(Context: Pointer): Boolean;
begin
  Result := IsCairoContext(Context) and C(Context).PDF and (cairo_status(C(Context).Cr) = 0);
  if Result then
  begin
    cairo_show_page(C(Context).Cr);
    Result := cairo_status(C(Context).Cr) = 0;
  end;
end;

procedure PDFContextNewPage(Context: Pointer); cdecl;
begin
  if not CairoPDFPage(Context) then
    WlLogOnce('pdf-page', 'Could not write PDF page');
end;

procedure SetPrintLandscape(Context: Pointer; ShortEdge: Double);
begin
  C(Context).LandscapeEdge := ShortEdge;
end;

constructor TCairoContext.Create(Bits: Pointer; Width, Height, Stride: Integer; AScale: Double);
var
  Status: Integer;
begin
  inherited Create;
  LoadGraphicsLibraries;
  Scale := AScale;
  States := TList<TCairoState>.Create;
  Surface := cairo_image_surface_create_for_data(Bits, CAIRO_FORMAT_ARGB32, Width, Height, Stride);
  Status := cairo_surface_status(Surface);
  if Status <> 0 then
    raise Exception.Create('FireLinux: Cairo surface: ' + string(UTF8String(cairo_status_to_string(Status))));
  CreateCr;
end;

procedure TCairoContext.CreateCr;
var
  Status: Integer;
begin
  Cr := cairo_create(Surface);
  Status := cairo_status(Cr);
  if Status <> 0 then
    raise Exception.Create('FireLinux: Cairo context: ' + string(UTF8String(cairo_status_to_string(Status))));
  cairo_scale(Cr, Scale, Scale);
end;

destructor TCairoContext.Destroy;
begin
  if Cr <> nil then
    cairo_destroy(Cr);
  if Surface <> nil then
  begin
    cairo_surface_flush(Surface);
    cairo_surface_destroy(Surface);
  end;
  States.Free;
  inherited;
end;

function CreateCairoFrame(Bits: Pointer; Width, Height, Stride: Integer; Scale: Single): Pointer;
begin
  Result := nil;
  if (Bits <> nil) and (Width > 0) and (Height > 0) then
    Result := TCairoContext.Create(Bits, Width, Height, Stride, Scale);
end;

procedure DestroyCairoFrame(Context: Pointer); cdecl;
begin
  TCairoContext(Context).Free;
end;

function IsCairoContext(Context: Pointer): Boolean;
begin
  // An object starts with its class (VMT) pointer; a PRasterFrame starts with the address of its pixels.
  Result := (Context <> nil) and (PPointer(Context)^ = Pointer(TCairoContext));
end;

function CreateContext(Bitmap: Pointer): Pointer; cdecl;
var
  B: PFmuxBitmap;
begin
  Result := nil;
  if (Bitmap <> nil) and (PPointer(Bitmap)^ = Pointer(TCairoPDF)) then
    Exit(TCairoContext.CreatePDF(TCairoPDF(Bitmap)));
  B := Bitmap;
  if B <> nil then
    Result := CreateCairoFrame(B.Data, B.Width, B.Height, B.Width * 4, 1);
end;

procedure Save(Context: Pointer); cdecl;
var
  S: TCairoState;
begin
  if (C(Context).States.Count = 0) and (cairo_status(C(Context).Cr) <> 0) then
  begin
    // A bitmap's context lives as long as its canvas: start its next scene with a usable cairo context.
    WlLogOnce('cairo-status', 'cairo: ' + string(UTF8String(cairo_status_to_string(cairo_status(C(Context).Cr)))));
    cairo_destroy(C(Context).Cr);
    C(Context).CreateCr;
    C(Context).Degenerate := False;
  end;
  cairo_save(C(Context).Cr);
  S.AlphaInSource := C(Context).AlphaInSource;
  S.Degenerate := C(Context).Degenerate;
  C(Context).States.Add(S);
end;

procedure Restore(Context: Pointer); cdecl;
var
  Last: Integer;
begin
  Last := C(Context).States.Count - 1;
  if Last < 0 then
    Exit;
  C(Context).AlphaInSource := C(Context).States[Last].AlphaInSource;
  C(Context).Degenerate := C(Context).States[Last].Degenerate;
  C(Context).States.Delete(Last);
  cairo_restore(C(Context).Cr);
end;

procedure SetMatrix(Context: Pointer; M11, M12, M21, M22, M31, M32: Single); cdecl;
var
  M: TCairoMatrix;
  S, Det: Double;
begin
  S := C(Context).Scale;
  M.XX := M11 * S;
  M.YX := M12 * S;
  M.XY := M21 * S;
  M.YY := M22 * S;
  M.X0 := M31 * S;
  M.Y0 := M32 * S;
  if C(Context).LandscapeEdge > 0 then
  begin
    // TLinuxCanvas already rotates its printer matrix onto portrait paper.
    // Undo that rotation when the PDF media box itself is landscape.
    M.XX := M12;
    M.XY := M22;
    M.X0 := M32;
    M.YX := -M11;
    M.YY := -M21;
    M.Y0 := C(Context).LandscapeEdge - M31;
  end;
  Det := M.XX * M.YY - M.YX * M.XY;
  C(Context).Degenerate := IsNan(Det) or IsInfinite(Det) or (Abs(Det) < 1E-12) or IsNan(M.X0) or IsNan(M.Y0) or
    IsInfinite(M.X0) or IsInfinite(M.Y0);
  if not C(Context).Degenerate then
    cairo_set_matrix(C(Context).Cr, @M);
end;

procedure SetQuality(Context: Pointer; Quality: Integer); cdecl;
begin
  case Quality of
    FmuxCanvasQualityHighPerformance:
      cairo_set_antialias(C(Context).Cr, CAIRO_ANTIALIAS_FAST);
    FmuxCanvasQualityHighQuality:
      cairo_set_antialias(C(Context).Cr, CAIRO_ANTIALIAS_BEST);
  else
    cairo_set_antialias(C(Context).Cr, CAIRO_ANTIALIAS_DEFAULT);
  end;
end;

procedure SetColor(Context: Pointer; Color: TAlphaColor); cdecl;
begin
  cairo_set_source_rgba(C(Context).Cr, ((Color shr 16) and 255) / 255, ((Color shr 8) and 255) / 255,
    (Color and 255) / 255, (Color shr 24) / 255);
  // TLinuxCanvas.ApplyFill/ApplyStroke already multiplied solid-color alpha by opacity.
  C(Context).AlphaInSource := True;
end;

/// Clips to nothing (what a clip rectangle under a degenerate matrix amounts to).
procedure ClipEmpty(Context: Pointer);
begin
  cairo_new_path(C(Context).Cr);
  cairo_rectangle(C(Context).Cr, 0, 0, 0, 0);
  cairo_clip(C(Context).Cr);
end;

procedure SetClipRects(Context: Pointer; const Rects: PRectF; const Count: Integer); cdecl;
var
  I: Integer;
  R: PRectF;
  Matrix, Identity: TCairoMatrix;
  X1, Y1, X2, Y2, EpsilonX, EpsilonY: Double;
  Left, Top, Right, Bottom: Integer;
begin
  if (Rects = nil) or (Count <= 0) then
    Exit;
  if C(Context).Degenerate then
  begin
    ClipEmpty(Context);
    Exit;
  end;
  // Update rectangles are pixel regions, not antialiased vector geometry. Fractional clips leave
  // old color behind when SOURCE clears them and multiply coverage again when controls are drawn.
  cairo_get_matrix(C(Context).Cr, @Matrix);
  FillChar(Identity, SizeOf(Identity), 0);
  Identity.XX := 1;
  Identity.YY := 1;
  cairo_set_matrix(C(Context).Cr, @Identity);
  try
    cairo_new_path(C(Context).Cr);
    R := Rects;
    for I := 0 to Count - 1 do
    begin
      if not R.IsEmpty then
      begin
        X1 := R.Left * Matrix.XX + R.Top * Matrix.XY + Matrix.X0;
        X2 := R.Right * Matrix.XX + R.Bottom * Matrix.XY + Matrix.X0;
        Y1 := R.Left * Matrix.YX + R.Top * Matrix.YY + Matrix.Y0;
        Y2 := R.Right * Matrix.YX + R.Bottom * Matrix.YY + Matrix.Y0;
        // FMX stores logical bounds as Single; tolerate its rounding of integer device boundaries.
        EpsilonX := Max(1E-6, Max(Abs(X1), Abs(X2)) * 1E-7);
        EpsilonY := Max(1E-6, Max(Abs(Y1), Abs(Y2)) * 1E-7);
        Left := Floor(Min(X1, X2) + EpsilonX);
        Top := Floor(Min(Y1, Y2) + EpsilonY);
        Right := Ceil(Max(X1, X2) - EpsilonX);
        Bottom := Ceil(Max(Y1, Y2) - EpsilonY);
        cairo_rectangle(C(Context).Cr, Left, Top, Right - Left, Bottom - Top);
      end;
      Inc(R);
    end;
    cairo_clip(C(Context).Cr);
  finally
    cairo_set_matrix(C(Context).Cr, @Matrix);
  end;
end;

procedure IntersectClip(Context: Pointer; const R: TRectF); cdecl;
begin
  if C(Context).Degenerate then
  begin
    ClipEmpty(Context);
    Exit;
  end;
  cairo_new_path(C(Context).Cr);
  cairo_rectangle(C(Context).Cr, R.Left, R.Top, R.Width, R.Height);
  cairo_clip(C(Context).Cr);
end;

procedure ExcludeClip(Context: Pointer; const R: TRectF); cdecl;
var
  X1, Y1, X2, Y2: Double;
begin
  if C(Context).Degenerate then
    Exit;
  cairo_clip_extents(C(Context).Cr, @X1, @Y1, @X2, @Y2);
  cairo_new_path(C(Context).Cr);
  cairo_rectangle(C(Context).Cr, X1, Y1, X2 - X1, Y2 - Y1);
  cairo_rectangle(C(Context).Cr, R.Left, R.Top, R.Width, R.Height);
  cairo_set_fill_rule(C(Context).Cr, CAIRO_FILL_RULE_EVEN_ODD); // even-odd subtraction
  cairo_clip(C(Context).Cr);
  cairo_set_fill_rule(C(Context).Cr, CAIRO_FILL_RULE_WINDING);
end;

procedure Clear(Context: Pointer; Color: TAlphaColor); cdecl;
begin
  Save(Context);
  try
    cairo_set_operator(C(Context).Cr, CAIRO_OPERATOR_SOURCE); // including transparent pixels
    SetColor(Context, Color);
    cairo_paint(C(Context).Cr);
  finally
    Restore(Context);
  end;
end;

procedure ClearRect(Context: Pointer; R: TRectF; Color: TAlphaColor); cdecl;
var
  Matrix: TCairoMatrix;
begin
  if C(Context).Degenerate then
    Exit;
  Save(Context);
  try
    cairo_get_matrix(C(Context).Cr, @Matrix);
    if (Abs(Matrix.XY) < 1E-10) and (Abs(Matrix.YX) < 1E-10) then
      SetClipRects(Context, @R, 1)
    else
      IntersectClip(Context, R);
    Clear(Context, Color);
  finally
    Restore(Context);
  end;
end;

procedure AddStop(Pattern: Pointer; Offset: Double; Color: Cardinal);
begin
  cairo_pattern_add_color_stop_rgba(Pattern, Offset, ((Color shr 16) and 255) / 255, ((Color shr 8) and 255) / 255,
    (Color and 255) / 255, (Color shr 24) / 255);
end;

procedure SetStops(Pattern: Pointer; Stops: PFmuxGradient; Count: Integer);
var
  I: Integer;
begin
  for I := 0 to Count - 1 do
  begin
    AddStop(Pattern, Stops.Offset, Stops.Color);
    Inc(Stops);
  end;
  cairo_pattern_set_extend(Pattern, CAIRO_EXTEND_PAD);
end;

procedure SetGradient(Context: Pointer; P1, P2: TPointF; Stops: PFmuxGradient; Count: Integer); cdecl;
var
  Pattern: Pointer;
begin
  Pattern := cairo_pattern_create_linear(P1.X, P1.Y, P2.X, P2.Y);
  try
    SetStops(Pattern, Stops, Count);
    cairo_set_source(C(Context).Cr, Pattern);
    C(Context).AlphaInSource := False;
  finally
    cairo_pattern_destroy(Pattern);
  end;
end;

procedure SetRadialGradient(Context: Pointer; Center, P1, P2: TPointF; Stops: PFmuxGradient; Count: Integer); cdecl;
var
  Pattern: Pointer;
  M: TCairoMatrix;
  I: Integer;
  Stop: PFmuxGradient;
begin
  // The ellipse inscribed in P1-P2 around Center; cairo's offset 0 is the center, FMX's is the edge.
  Pattern := cairo_pattern_create_radial(0, 0, 0, 0, 0, 1);
  try
    for I := Count - 1 downto 0 do
    begin
      Stop := Stops;
      Inc(Stop, I);
      AddStop(Pattern, 1 - Stop.Offset, Stop.Color);
    end;
    cairo_pattern_set_extend(Pattern, CAIRO_EXTEND_PAD);
    FillChar(M, SizeOf(M), 0);
    M.XX := 1 / Max(0.0001, Abs(P2.X - P1.X) / 2);
    M.YY := 1 / Max(0.0001, Abs(P2.Y - P1.Y) / 2);
    M.X0 := -Center.X * M.XX;
    M.Y0 := -Center.Y * M.YY;
    cairo_pattern_set_matrix(Pattern, @M);
    cairo_set_source(C(Context).Cr, Pattern);
    C(Context).AlphaInSource := False;
  finally
    cairo_pattern_destroy(Pattern);
  end;
end;

function BitmapSurface(Context, Bitmap: Pointer): Pointer;
var
  B: PFmuxBitmap;
  Source, Cr: Pointer;
begin
  B := Bitmap;
  Source := cairo_image_surface_create_for_data(B.Data, CAIRO_FORMAT_ARGB32, B.Width, B.Height, B.Width * 4);
  if not C(Context).PDF then
    Exit(Source);
  // A PDF page can retain the image after the FMX bitmap is modified or freed.
  Result := cairo_image_surface_create(CAIRO_FORMAT_ARGB32, B.Width, B.Height);
  Cr := cairo_create(Result);
  try
    cairo_set_source_surface(Cr, Source, 0, 0);
    cairo_paint(Cr);
  finally
    cairo_destroy(Cr);
    cairo_surface_destroy(Source);
  end;
end;

/// A bitmap that can be drawn: memory and a size.
function BitmapUsable(Bitmap: Pointer): Boolean;
begin
  Result := (Bitmap <> nil) and (PFmuxBitmap(Bitmap).Data <> nil) and (PFmuxBitmap(Bitmap).Width > 0) and
    (PFmuxBitmap(Bitmap).Height > 0);
end;

procedure SetBitmap(Context, Bitmap: Pointer; R: TRectF; Mode: Integer); cdecl;
const
  // TWrapMode
  Tile = 0;
  TileOriginal = 1;
  TileStretch = 2;
var
  Surface, Pattern: Pointer;
  M: TCairoMatrix;
  B: PFmuxBitmap;
begin
  B := Bitmap;
  if not BitmapUsable(B) then
    Exit;
  Surface := BitmapSurface(Context, Bitmap);
  Pattern := cairo_pattern_create_for_surface(Surface);
  try
    // Tile repeats the bitmap at its size from the rectangle's corner, TileOriginal draws it there once,
    // TileStretch stretches it over the rectangle.
    FillChar(M, SizeOf(M), 0);
    M.XX := 1;
    M.YY := 1;
    if (Mode = TileStretch) and (R.Width > 0) and (R.Height > 0) then
    begin
      M.XX := B.Width / R.Width;
      M.YY := B.Height / R.Height;
    end;
    M.X0 := -R.Left * M.XX;
    M.Y0 := -R.Top * M.YY;
    cairo_pattern_set_matrix(Pattern, @M);
    case Mode of
      Tile:
        cairo_pattern_set_extend(Pattern, CAIRO_EXTEND_REPEAT);
      TileOriginal:
        cairo_pattern_set_extend(Pattern, CAIRO_EXTEND_NONE);
    else
      cairo_pattern_set_extend(Pattern, CAIRO_EXTEND_PAD);
    end;
    cairo_set_source(C(Context).Cr, Pattern);
    C(Context).AlphaInSource := False;
  finally
    cairo_pattern_destroy(Pattern);
    cairo_surface_destroy(Surface);
  end;
end;

procedure RectPath(Context: Pointer; R: TRectF); cdecl;
begin
  cairo_new_path(C(Context).Cr);
  cairo_rectangle(C(Context).Cr, R.Left, R.Top, R.Width, R.Height);
end;

procedure EllipsePath(Context: Pointer; R: TRectF); cdecl;
begin
  cairo_new_path(C(Context).Cr);
  if (R.Width <= 0) or (R.Height <= 0) then
    Exit;
  cairo_save(C(Context).Cr);
  cairo_translate(C(Context).Cr, R.CenterPoint.X, R.CenterPoint.Y);
  cairo_scale(C(Context).Cr, R.Width / 2, R.Height / 2);
  cairo_arc(C(Context).Cr, 0, 0, 1, 0, 2 * Pi);
  cairo_restore(C(Context).Cr);
end;

procedure LinePath(Context: Pointer; P1, P2: TPointF); cdecl;
begin
  cairo_new_path(C(Context).Cr);
  cairo_move_to(C(Context).Cr, P1.X, P1.Y);
  cairo_line_to(C(Context).Cr, P2.X, P2.Y);
end;

procedure AppendPath(Cr: Pointer; Pts: PFmuxPathPoint; Count: Integer);
var
  I: Integer;
  P, Control1, Control2: PFmuxPathPoint;
begin
  // FMUX's path array has a declared bound of 0; walk the Count points directly
  // so this also works with range checking enabled.
  P := Pts;
  I := 0;
  while I < Count do
  begin
    case P.Kind of
      TFmuxPathPointKind.MoveTo:
        cairo_move_to(Cr, P.Point.X, P.Point.Y);
      TFmuxPathPointKind.LineTo:
        cairo_line_to(Cr, P.Point.X, P.Point.Y);
      TFmuxPathPointKind.CurveTo:
        if Count - I >= 3 then
        begin
          Control1 := P;
          Inc(P);
          Control2 := P;
          Inc(P);
          cairo_curve_to(Cr, Control1.Point.X, Control1.Point.Y, Control2.Point.X, Control2.Point.Y,
            P.Point.X, P.Point.Y);
          Inc(I, 2);
        end;
      TFmuxPathPointKind.Close:
        cairo_close_path(Cr);
    end;
    Inc(P);
    Inc(I);
  end;
end;

procedure Path(Context: Pointer; Pts: PFmuxPathPoint; Count: Integer); cdecl;
begin
  cairo_new_path(C(Context).Cr);
  AppendPath(C(Context).Cr, Pts, Count);
end;

procedure DrawPath(Context: Pointer; Opacity: Single; Stroke: Boolean);
begin
  if C(Context).Degenerate or ((Opacity <= 0) and not C(Context).AlphaInSource) then
  begin
    cairo_new_path(C(Context).Cr);
    Exit;
  end;
  if C(Context).AlphaInSource or (Opacity >= 1) then
  begin
    if Stroke then
      cairo_stroke(C(Context).Cr)
    else
      cairo_fill(C(Context).Cr);
    Exit;
  end;
  cairo_save(C(Context).Cr);
  if Stroke then
  begin
    cairo_push_group(C(Context).Cr);
    cairo_stroke(C(Context).Cr);
    cairo_pop_group_to_source(C(Context).Cr);
  end
  else
    // The path as a clip and the source painted through it: the fill with an opacity, without a group.
    cairo_clip(C(Context).Cr);
  cairo_paint_with_alpha(C(Context).Cr, Opacity);
  cairo_restore(C(Context).Cr);
end;

procedure Fill(Context: Pointer; Opacity: Single); cdecl;
begin
  DrawPath(Context, Opacity, False);
end;

procedure Stroke(Context: Pointer; Opacity: Single); cdecl;
begin
  DrawPath(Context, Opacity, True);
end;

procedure SetStrokeWidth(Context: Pointer; Width: Single); cdecl;
begin
  cairo_set_line_width(C(Context).Cr, Max(0, Width));
end;

procedure SetStrokeCap(Context: Pointer; Cap: Integer); cdecl;
begin
  // TStrokeCap: Flat, Round. FMX's other canvases (Direct2D, Skia) draw Flat with square caps: lines and dashes
  // reach half the width beyond their ends.
  if Cap = 1 then
    cairo_set_line_cap(C(Context).Cr, CAIRO_LINE_CAP_ROUND)
  else
    cairo_set_line_cap(C(Context).Cr, CAIRO_LINE_CAP_SQUARE);
end;

procedure SetStrokeJoin(Context: Pointer; Join: Integer); cdecl;
begin
  cairo_set_line_join(C(Context).Cr, EnsureRange(Join, 0, 2));
end;

procedure SetStrokeDash(Context: Pointer; Offset: Single; DashArray: Pointer; Length: Integer); cdecl;

  function Value(const AIndex: Integer): Single;
  begin
    Result := PSingle(PByte(DashArray) + AIndex * SizeOf(Single))^;
  end;

  function Matches(const APreset: array of Single): Boolean;
  var
    K: Integer;
  begin
    Result := High(APreset) + 1 = Length;
    if Result then
      for K := 0 to High(APreset) do
        if Value(K) <> APreset[K] then
          Exit(False);
  end;

var
  Dashes: TArray<Double>;
  I: Integer;
  Width, Cap: Double;
begin
  Width := cairo_get_line_width(C(Context).Cr);
  if (DashArray = nil) or (Length <= 0) or (Width <= 0) then
  begin
    cairo_set_dash(C(Context).Cr, nil, 0, 0);
    Exit;
  end;
  // The lengths are in stroke widths. Each dash gets the caps, half a width at each end; the preset styles
  // (TStrokeDash.Dash, Dot, DashDot, DashDotDot) mean what is seen, so their dashes are shortened by the caps and
  // their gaps lengthened; custom arrays are taken as they are (FMX's Direct2D and Skia canvases do the same).
  Cap := 0;
  if (Offset = 0) and (Matches([3, 1]) or Matches([1, 1]) or Matches([3, 1, 1, 1]) or
    Matches([3, 1, 1, 1, 1, 1])) then
    Cap := Width;
  SetLength(Dashes, Length);
  for I := 0 to Length - 1 do
    if Odd(I) then
      Dashes[I] := Max(0, Value(I) * Width + Cap)
    else
      // Not zero: cairo leaves out some dashes of length 0 (their caps make dots); all zero would be an error.
      Dashes[I] := Max(Width / 100, Value(I) * Width - Cap);
  cairo_set_dash(C(Context).Cr, @Dashes[0], Length, Offset * Width);
end;

procedure CairoDrawBitmap(Context, Bitmap: Pointer; Src, Dst: TRectF; Opacity: Single; HighSpeed: Boolean); cdecl;
var
  B: PFmuxBitmap;
  Surface, Sub, Pattern: Pointer;
  SX, SY, SR, SB: Integer;
begin
  if (Context = nil) or not BitmapUsable(Bitmap) or (Src.Width <= 0) or (Src.Height <= 0) or (Dst.Width <= 0) or
    (Dst.Height <= 0) or C(Context).Degenerate or (Opacity <= 0) then
    Exit;
  B := Bitmap;
  // The source rectangle as a surface of its own, extended with its edge pixels: filtering must not blend in the
  // pixels around it (FMX's styles draw parts of one bitmap), nor transparency at the edges of the destination.
  SX := EnsureRange(Floor(Src.Left), 0, B.Width - 1);
  SY := EnsureRange(Floor(Src.Top), 0, B.Height - 1);
  SR := EnsureRange(Ceil(Src.Right), SX + 1, B.Width);
  SB := EnsureRange(Ceil(Src.Bottom), SY + 1, B.Height);
  Surface := BitmapSurface(Context, Bitmap);
  Sub := cairo_surface_create_for_rectangle(Surface, SX, SY, SR - SX, SB - SY);
  cairo_save(C(Context).Cr);
  try
    IntersectClip(Context, Dst);
    cairo_translate(C(Context).Cr, Dst.Left, Dst.Top);
    cairo_scale(C(Context).Cr, Dst.Width / Src.Width, Dst.Height / Src.Height);
    cairo_set_source_surface(C(Context).Cr, Sub, SX - Src.Left, SY - Src.Top);
    Pattern := cairo_get_source(C(Context).Cr);
    cairo_pattern_set_extend(Pattern, CAIRO_EXTEND_PAD);
    if HighSpeed then
      cairo_pattern_set_filter(Pattern, CAIRO_FILTER_NEAREST)
    else
      cairo_pattern_set_filter(Pattern, CAIRO_FILTER_GOOD);
    if Opacity >= 1 then
      cairo_paint(C(Context).Cr)
    else
      cairo_paint_with_alpha(C(Context).Cr, Opacity);
  finally
    cairo_restore(C(Context).Cr);
    cairo_surface_destroy(Sub);
    cairo_surface_destroy(Surface);
  end;
end;

function PtInPath(Pt: TPointF; Pts: PFmuxPathPoint; Count: Integer): Boolean; cdecl;
var
  Surface, Cr: Pointer;
begin
  LoadGraphicsLibraries;
  Surface := cairo_image_surface_create(CAIRO_FORMAT_ARGB32, 1, 1);
  Cr := cairo_create(Surface);
  try
    AppendPath(Cr, Pts, Count);
    Result := cairo_in_fill(Cr, Pt.X, Pt.Y) <> 0;
  finally
    cairo_destroy(Cr);
    cairo_surface_destroy(Surface);
  end;
end;

destructor TCairoText.Destroy;
begin
  Sprite.Free;
  if Layout <> nil then
    g_object_unref(Layout);
  inherited;
end;

procedure TCairoText.SetText(const Value: string);
var
  I, N, Len: Integer;
  Code: Cardinal;
  P: PByte;
begin
  // UTF-16 -> UTF-8 here (not by the RTL) so that the offsets match the bytes exactly: a lone surrogate (invalid in
  // UTF-8, Pango would reject the text) and NUL (Pango ends the text there) become U+FFFD.
  Text := Value;
  Len := System.Length(Value);
  SetLength(ByteOffsets, Len + 1);
  SetLength(Utf8, Len * 3);
  P := PByte(PAnsiChar(Utf8));
  N := 0;
  I := 1;
  while I <= Len do
  begin
    ByteOffsets[I - 1] := N;
    Code := Ord(Value[I]);
    if (Code >= $D800) and (Code <= $DBFF) and (I < Len) and (Ord(Value[I + 1]) >= $DC00) and
      (Ord(Value[I + 1]) <= $DFFF) then
    begin
      Code := $10000 + ((Code - $D800) shl 10) + (Cardinal(Ord(Value[I + 1])) - $DC00);
      ByteOffsets[I] := N;
      Inc(I);
    end
    else if ((Code >= $D800) and (Code <= $DFFF)) or (Code = 0) then
      Code := $FFFD;
    if Code < $80 then
    begin
      P[N] := Byte(Code);
      Inc(N);
    end
    else if Code < $800 then
    begin
      P[N] := Byte($C0 or (Code shr 6));
      P[N + 1] := Byte($80 or (Code and $3F));
      Inc(N, 2);
    end
    else if Code < $10000 then
    begin
      P[N] := Byte($E0 or (Code shr 12));
      P[N + 1] := Byte($80 or ((Code shr 6) and $3F));
      P[N + 2] := Byte($80 or (Code and $3F));
      Inc(N, 3);
    end
    else
    begin
      P[N] := Byte($F0 or (Code shr 18));
      P[N + 1] := Byte($80 or ((Code shr 12) and $3F));
      P[N + 2] := Byte($80 or ((Code shr 6) and $3F));
      P[N + 3] := Byte($80 or (Code and $3F));
      Inc(N, 4);
    end;
    Inc(I);
  end;
  ByteOffsets[Len] := N;
  SetLength(Utf8, N);
end;

function TCairoText.ByteIndex(Index: Integer): Integer;
begin
  Result := ByteOffsets[EnsureRange(Index, 0, System.Length(Text))];
end;

function TCairoText.CharIndex(Index, Trailing: Integer): Integer;
var
  Lo, Hi, Mid: Integer;
begin
  // The first UTF-16 index at or after byte Index (binary search: the offsets ascend).
  Lo := 0;
  Hi := System.Length(Text);
  while Lo < Hi do
  begin
    Mid := (Lo + Hi) div 2;
    if ByteOffsets[Mid] < Index then
      Lo := Mid + 1
    else
      Hi := Mid;
  end;
  Result := Lo;
  // Pango's trailing counts characters: a surrogate pair is one.
  while (Trailing > 0) and (Result < System.Length(Text)) do
  begin
    Inc(Result);
    if (Result < System.Length(Text)) and (ByteOffsets[Result] = ByteOffsets[Result - 1]) then
      Inc(Result);
    Dec(Trailing);
  end;
end;

const
  // TFontWeight (Thin .. UltraBlack) -> PangoWeight.
  Weights: array[0..10] of Integer = (100, 200, 300, 350, 400, 500, 600, 700, 800, 900, 1000);
  Slants: array[0..2] of Integer = (0, PANGO_STYLE_ITALIC, PANGO_STYLE_OBLIQUE);

type
  // FMX chooses the first layout registered for an exact canvas class.
  // Keep the native canvas implementation and give it a distinct layout key.
  TFireLinuxCanvas = class(TLinuxCanvas);

  TFireLinuxTextLayout = class(TLinuxTextLayout)
  private
    procedure DrawGPU(const Canvas: TCanvas);
  protected
    procedure DoRenderLayout; override;
    procedure DoDrawLayout(const ACanvas: TCanvas); override;
  end;

var
  PreviousInit: TProcedure;
  RegisteredGPU: Boolean;

threadvar
  PendingLayout: TTextLayout;

procedure InitializeCairoLayout;
var
  CanvasService: IFMXCanvasService;
  WindowService: IFMXWindowService;
begin
  if Assigned(PreviousInit) then
    PreviousInit;
  // Only install for FMXLinux's built-in service. Skia and third-party
  // canvas services register their own canvas and text layout together.
  if TPlatformServices.Current.SupportsPlatformService(IFMXCanvasService, CanvasService) and
    TPlatformServices.Current.SupportsPlatformService(IFMXWindowService, WindowService) and
    ((CanvasService as TObject) = (WindowService as TObject)) then
  begin
    TCanvasManager.RegisterCanvas(TFireLinuxCanvas, True, True);
    if not RegisteredGPU and SameText(GetEnvironmentVariable('FIRELINUX_CANVAS').Trim, 'vulkan') and
      (TContextManager.DefaultContextClass = TVulkanContext) then
    begin
      RegisterVulkanCanvas;
      RegisteredGPU := True;
      TTextLayoutManager.RegisterTextLayout(TFireLinuxTextLayout, TCanvasManager.DefaultCanvas);
      WlLog(TWlLogLevel.Debug, '2D canvas: Vulkan, Pango');
    end;
    TTextLayoutManager.RegisterTextLayout(TFireLinuxTextLayout, TFireLinuxCanvas);
  end;
end;

procedure TFireLinuxTextLayout.DoRenderLayout;
var
  Previous: TTextLayout;
begin
  // The FMUX ABI passes only a single font. Supply ranges during the
  // synchronous CreateText call, before TLinuxTextLayout caches extents.
  if AttributesCount = 0 then
  begin
    inherited;
    Exit;
  end;
  Previous := PendingLayout;
  PendingLayout := Self;
  try
    inherited;
  finally
    PendingLayout := Previous;
  end;
end;

procedure TFireLinuxTextLayout.DoDrawLayout(const ACanvas: TCanvas);
var
  Saved: Single;
begin
  if (Layout = nil) or (Opacity <= 0) then
    Exit;
  if ACanvas is TCustomCanvasGpu then
  begin
    DrawGPU(ACanvas);
    Exit;
  end;
  if (AttributesCount = 0) or (Opacity >= 1) then
  begin
    inherited;
    Exit;
  end;
  // Pango overrides Cairo's source for coloured runs. Fade the clipped
  // layout as one group so default and attributed glyphs fade equally.
  Saved := Opacity;
  TCairoText(Layout).GroupOpacity := Saved;
  Opacity := 1;
  try
    inherited;
  finally
    Opacity := Saved;
    TCairoText(Layout).GroupOpacity := 1;
  end;
end;

procedure SetFontDescription(Desc: Pointer; const Family: string; Size: Single; Weight, Slant: Integer);
var
  Name: UTF8String;
begin
  Name := UTF8String(Family);
  pango_font_description_set_family(Desc, PAnsiChar(Name));
  pango_font_description_set_absolute_size(Desc, Max(1, Size) * PANGO_SCALE);
  pango_font_description_set_weight(Desc, Weights[EnsureRange(Weight, 0, High(Weights))]);
  pango_font_description_set_style(Desc, Slants[EnsureRange(Slant, 0, High(Slants))]);
end;

procedure ApplyTextRanges(T: TCairoText; Attrs: Pointer; Source: TTextLayout);
var
  I, First, Limit: Integer;
  Run: TTextAttributedRange;
  Color: TAlphaColorRec;
  Font: TFont;
  Desc: Pointer;

  procedure Put(Attr: PPangoAttribute);
  begin
    Attr.StartIndex := First;
    Attr.EndIndex := Limit;
    // Change replaces only the overlapping part of the same attribute type.
    pango_attr_list_change(Attrs, Attr);
  end;

begin
  for I := 0 to Source.AttributesCount - 1 do
  begin
    Run := Source.Attributes[I];
    if (Run = nil) or (Run.Range.Length <= 0) then
      Continue;
    First := T.ByteIndex(Run.Range.Pos);
    Limit := T.ByteIndex(Min(Int64(Run.Range.Pos) + Run.Range.Length, Int64(Length(T.Text))));
    if Limit <= First then
      Continue;
    if Run.Attribute.Color <> TAlphaColorRec.Null then
    begin
      Color := TAlphaColorRec(Run.Attribute.Color);
      Put(pango_attr_foreground_new(Color.R * 257, Color.G * 257, Color.B * 257));
      Put(pango_attr_foreground_alpha_new(Color.A * 257));
    end;
    Font := Run.Attribute.Font;
    if Font = nil then
      Continue;
    Desc := pango_font_description_new;
    try
      SetFontDescription(Desc, Font.Family, Font.Size, Ord(Font.StyleExt.Weight), Ord(Font.StyleExt.Slant));
      pango_font_description_set_stretch(Desc, Ord(Font.StyleExt.Stretch));
      Put(pango_attr_font_desc_new(Desc));
    finally
      pango_font_description_free(Desc);
    end;
    Put(pango_attr_underline_new(Ord(TFontStyle.fsUnderline in Font.StyleExt.SimpleStyle)));
    Put(pango_attr_strikethrough_new(Ord(TFontStyle.fsStrikeout in Font.StyleExt.SimpleStyle)));
  end;
end;

function CreateText(Text: PChar; var Font: TFmuxFont; Width, Height: Single; Align, Trimming: Integer; WordWrap: Boolean): Pointer; cdecl;
const
  // FMX: center/leading/trailing; Pango: left/center/right.
  Alignments: array[0..2] of Integer = (PANGO_ALIGN_CENTER, PANGO_ALIGN_LEFT, PANGO_ALIGN_RIGHT);
var
  T: TCairoText;
  Surface, Cr, Desc, Attrs, Options: Pointer;
begin
  LoadGraphicsLibraries;
  T := TCairoText.Create;
  T.GroupOpacity := 1;
  Surface := cairo_image_surface_create(CAIRO_FORMAT_ARGB32, 1, 1);
  Cr := cairo_create(Surface);
  try
    try
      T.Decorated := Font.Underline or Font.Strikeout or (PendingLayout <> nil);
      T.SetText(string(Text));
      T.Layout := pango_cairo_create_layout(Cr);
      // Grayscale antialiasing: subpixel (fontconfig's rgba) leaves colored fringes on transparent bitmaps, and a
      // Wayland client does not know the subpixel order of where its pixels end up.
      Options := cairo_font_options_create;
      try
        cairo_font_options_set_antialias(Options, CAIRO_ANTIALIAS_GRAY);
        pango_cairo_context_set_font_options(pango_layout_get_context(T.Layout), Options);
      finally
        cairo_font_options_destroy(Options);
      end;
      pango_layout_context_changed(T.Layout);
      Desc := pango_font_description_new;
      try
        SetFontDescription(Desc, string(Font.Family), Font.Size, Font.Weight, Font.Slant);
        pango_layout_set_font_description(T.Layout, Desc);
      finally
        pango_font_description_free(Desc);
      end;
      pango_layout_set_text(T.Layout, PAnsiChar(T.Utf8), System.Length(T.Utf8));
      if WordWrap or (Trimming <> 0) then
      begin
        pango_layout_set_width(T.Layout, Round(Min(Max(0, Width) * PANGO_SCALE, MaxInt)));
        pango_layout_set_wrap(T.Layout, PANGO_WRAP_WORD_CHAR); // word-char fallback for long words
        pango_layout_set_alignment(T.Layout, Alignments[EnsureRange(Align, 0, 2)]);
      end
      else
        pango_layout_set_width(T.Layout, -1); // FMX computes the alignment offset itself
      if Trimming <> 0 then
      begin
        pango_layout_set_ellipsize(T.Layout, PANGO_ELLIPSIZE_END);
        if WordWrap then
          pango_layout_set_height(T.Layout, Round(Min(Max(1, Height) * PANGO_SCALE, MaxInt)))
        else
          pango_layout_set_height(T.Layout, -1); // at most one line
      end;
      Attrs := pango_attr_list_new;
      try
        if Font.Underline then
          pango_attr_list_insert(Attrs, pango_attr_underline_new(PANGO_UNDERLINE_SINGLE));
        if Font.Strikeout then
          pango_attr_list_insert(Attrs, pango_attr_strikethrough_new(1));
        if PendingLayout <> nil then
          ApplyTextRanges(T, Attrs, PendingLayout);
        pango_layout_set_attributes(T.Layout, Attrs);
      finally
        pango_attr_list_unref(Attrs);
      end;
      Result := T;
    except
      T.Free;
      raise;
    end;
  finally
    cairo_destroy(Cr);
    cairo_surface_destroy(Surface);
  end;
end;

procedure DestroyText(Layout: Pointer); cdecl;
begin
  TCairoText(Layout).Free;
end;

procedure DrawText(Context, Layout: Pointer; X, Y: Single); cdecl;
begin
  if (Layout = nil) or C(Context).Degenerate then
    Exit;
  cairo_move_to(C(Context).Cr, X, Y);
  if TCairoText(Layout).GroupOpacity < 1 then
  begin
    cairo_push_group(C(Context).Cr);
    pango_cairo_show_layout(C(Context).Cr, TCairoText(Layout).Layout);
    cairo_pop_group_to_source(C(Context).Cr);
    cairo_paint_with_alpha(C(Context).Cr, TCairoText(Layout).GroupOpacity);
  end
  else
    pango_cairo_show_layout(C(Context).Cr, TCairoText(Layout).Layout);
  cairo_new_path(C(Context).Cr);
end;

type
  TGlyphKey = record
    Font: Pointer;
    Glyph: Cardinal;
    Scale: Single;
  end;

  TGlyphTile = record
    Bounds, Source: TRect;
  end;

  TGlyphQuad = record
    Dest, Source: TRectF;
  end;

  // Pango supplies actual fallback fonts, shaped glyph IDs and visual order.
  // Cache white coverage only. Tinting is done by the FMX texture shader.
  TGlyphAtlas = class
  private
    const
      Size = 1024;
  private
    FTexture: TTexture;
    FTiles: TDictionary<TGlyphKey, TGlyphTile>;
    FQuads: TArray<TGlyphQuad>;
    FX, FY, FRow: Integer;
    FColorFlag: Cardinal;
    procedure Reset;
    function FindTile(const Key: TGlyphKey; out Tile: TGlyphTile): Boolean;
  public
    constructor Create;
    destructor Destroy; override;
    function Draw(Canvas: TCustomCanvasGpu; Layout: Pointer; Origin: TPointF; const Clip: TRectF; Scale: Single; Color: TAlphaColor; Opacity: Single): Boolean;
  end;

var
  GlyphAtlas: TGlyphAtlas;

constructor TGlyphAtlas.Create;
begin
  inherited;
  FTiles := TDictionary<TGlyphKey, TGlyphTile>.Create;
  // Older PangoGlyphVisAttr has only is_cluster_start. Its unused
  // bits may contain arbitrary data, even for adjacent Latin glyphs.
  if pango_version() >= 15000 then
    FColorFlag := 2;
end;

procedure TGlyphAtlas.Reset;
begin
  // FMX may have already cleared its default context during unit shutdown.
  TVulkanContext.FinalizeTexture(FTexture);
  FreeAndNil(FTexture);
  if FTiles <> nil then
  begin
    for var Key in FTiles.Keys do
      g_object_unref(Key.Font);
    FTiles.Clear;
  end;
  FX := 0;
  FY := 0;
  FRow := 0;
end;

destructor TGlyphAtlas.Destroy;
begin
  Reset;
  FTiles.Free;
  inherited;
end;

function TGlyphAtlas.FindTile(const Key: TGlyphKey; out Tile: TGlyphTile): Boolean;
var
  Ink: TPangoRectangle;
  Info: TPangoGlyphInfo;
  Glyphs: TPangoGlyphString;
  Cluster, W, H: Integer;
  Pixels: TBytes;
  Context: Pointer;
begin
  if FTiles.TryGetValue(Key, Tile) then
    Exit(True);
  Tile := Default(TGlyphTile);
  pango_font_get_glyph_extents(Key.Font, Key.Glyph, @Ink, nil);
  if (Ink.Width > 0) and (Ink.Height > 0) then
  begin
    // A one-pixel ink margin plus an outer transparent border. Fractional
    // canvas transforms can sample outside the quad with linear filtering.
    // The border must be uploaded but excluded from the drawn rectangle.
    Tile.Bounds := Rect(Floor(Ink.X * Key.Scale / PANGO_SCALE) - 2,
      Floor(Ink.Y * Key.Scale / PANGO_SCALE) - 2,
      Ceil((Ink.X + Ink.Width) * Key.Scale / PANGO_SCALE) + 2,
      Ceil((Ink.Y + Ink.Height) * Key.Scale / PANGO_SCALE) + 2);
    W := Tile.Bounds.Width;
    H := Tile.Bounds.Height;
    if (W > Size) or (H > Size) then
      Exit(False);
    if FX + W > Size then
    begin
      FX := 0;
      Inc(FY, FRow);
      FRow := 0;
    end;
    if FY + H > Size then
    begin
      FY := Size;
      Exit(False);
    end;
    Tile.Source := Rect(FX, FY, FX + W, FY + H);
    SetLength(Pixels, W * H * 4);
    Context := CreateCairoFrame(@Pixels[0], W, H, W * 4, Key.Scale);
    try
      SetColor(Context, $FFFFFFFF);
      cairo_move_to(C(Context).Cr, -Tile.Bounds.Left / Key.Scale, -Tile.Bounds.Top / Key.Scale);
      Info := Default(TPangoGlyphInfo);
      Info.Glyph := Key.Glyph;
      Info.Flags := 1;
      Cluster := 0;
      Glyphs := Default(TPangoGlyphString);
      Glyphs.Count := 1;
      Glyphs.Space := 1;
      Glyphs.Glyphs := @Info;
      Glyphs.Clusters := @Cluster;
      pango_cairo_show_glyph_string(C(Context).Cr, Key.Font, @Glyphs);
    finally
      DestroyCairoFrame(Context);
    end;
    if FTexture = nil then
    begin
      FTexture := TTexture.Create;
      FTexture.PixelFormat := TPixelFormat.BGRA;
      FTexture.SetSize(Size, Size);
      FTexture.Style := [TTextureStyle.dynamic];
    end;
    TVulkanContext.UploadAtlasTile(FTexture, @Pixels[0], Tile.Source);
    Tile.Source.Inflate(-1, -1);
    Tile.Bounds.Inflate(-1, -1);
    Inc(FX, W);
    FRow := Max(FRow, H);
  end;
  FTiles.Add(Key, Tile);
  g_object_ref(Key.Font);
  Result := True;
end;

function TGlyphAtlas.Draw(Canvas: TCustomCanvasGpu; Layout: Pointer; Origin: TPointF; const Clip: TRectF; Scale: Single; Color: TAlphaColor; Opacity: Single): Boolean;
var
  Iter: Pointer;
  Run: PPangoRun;
  Logical: TPangoRectangle;
  Key: TGlyphKey;
  Glyph: PPangoGlyphInfo;
  Tile: TGlyphTile;
  X, Y, Baseline, Pen, Count: Integer;
  Dst, Visible, Src: TRectF;
  Tint: TAlphaColorRec;
  Alpha: Single;
begin
  if (FY >= Size) or (FTiles.Count >= 8192) then
  begin
    // Flush FMX's batched references before replacing the entire texture.
    // Submitted and recorded Vulkan draws hold the previous image by reference.
    Canvas.Flush;
    Reset;
  end;
  Result := False;
  Key.Scale := Scale;
  Count := 0;
  Iter := pango_layout_get_iter(Layout);
  try
    repeat
      Run := pango_layout_iter_get_run_readonly(Iter);
      if Run = nil then
        Continue;
      Key.Font := Run.Item.Font;
      if Key.Font = nil then
        Exit;
      pango_layout_iter_get_run_extents(Iter, nil, @Logical);
      Pen := Logical.X;
      Baseline := pango_layout_iter_get_baseline(Iter);
      Glyph := Run.Glyphs.Glyphs;
      for var I := 0 to Run.Glyphs.Count - 1 do
      begin
        Key.Glyph := Glyph.Glyph;
        // Pango draws missing-glyph boxes and color emoji itself.
        if ((Glyph.Flags and FColorFlag) <> 0) or ((Key.Glyph and $10000000) <> 0) then
          Exit;
        if not FindTile(Key, Tile) then
          Exit;
        if not Tile.Bounds.IsEmpty then
        begin
          X := Round((Pen + Glyph.XOffset) * Scale / PANGO_SCALE);
          Y := Round((Baseline + Glyph.YOffset) * Scale / PANGO_SCALE);
          Dst := TRectF.Create(Tile.Bounds);
          Dst.Offset(X, Y);
          Visible := TRectF.Intersect(Dst, Clip);
          if not Visible.IsEmpty then
          begin
            Src := Visible;
            Src.Offset(Tile.Source.Left - Dst.Left, Tile.Source.Top - Dst.Top);
            if Count = Length(FQuads) then
              SetLength(FQuads, Max(32, Count * 2));
            FQuads[Count].Source := Src;
            FQuads[Count].Dest := RectF(Visible.Left / Scale, Visible.Top / Scale,
                Visible.Right / Scale, Visible.Bottom / Scale);
            FQuads[Count].Dest.Offset(Origin.X, Origin.Y);
            Inc(Count);
          end;
        end;
        Inc(Pen, Glyph.Width);
        Inc(Glyph);
      end;
    until pango_layout_iter_next_run(Iter) = 0;
  finally
    pango_layout_iter_free(Iter);
  end;
  // Prepare all quads before drawing so unsupported runs can fall back as a unit.
  Tint := TAlphaColorRec(Color);
  Alpha := Tint.A / 255 * Opacity;
  Tint.R := Round(Tint.R * Alpha);
  Tint.G := Round(Tint.G * Alpha);
  Tint.B := Round(Tint.B * Alpha);
  Tint.A := Round(255 * Alpha);
  for var I := 0 to Count - 1 do
    Canvas.DrawTexture(FQuads[I].Dest, FQuads[I].Source, TAlphaColor(Tint), FTexture);
  Result := True;
end;

procedure TFireLinuxTextLayout.DrawGPU(const Canvas: TCanvas);
var
  T: TCairoText;
  Ink: TPangoRectangle;
  D: TBitmapData;
  S, X, Y: Single;
  B, Dest, Src: TRectF;
  Context: Pointer;
begin
  T := TCairoText(Layout);
  S := Max(1.0, Canvas.Scale);
  X := 0;
  Y := 0;
  if not WordWrap and (Trimming = TTextTrimming.None) then
    case HorizontalAlign of
      TTextAlign.Center:
        X := (MaxSize.X - TextWidth) / 2;
      TTextAlign.Trailing:
        X := MaxSize.X - TextWidth;
    end;
  case VerticalAlign of
    TTextAlign.Center:
      Y := (MaxSize.Y - TextHeight) / 2;
    TTextAlign.Trailing:
      Y := MaxSize.Y - TextHeight;
  end;
  if not T.Decorated and (TCustomCanvasGpu(Canvas).Context is TVulkanContext) then
  begin
    if GlyphAtlas = nil then
      GlyphAtlas := TGlyphAtlas.Create;
    if GlyphAtlas.Draw(TCustomCanvasGpu(Canvas), T.Layout,
      PointF(Round((TopLeft.X + X) * S) / S, Round((TopLeft.Y + Y) * S) / S),
      RectF(Floor(-X * S), Floor(-Y * S), Ceil((MaxSize.X - X) * S), Ceil((MaxSize.Y - Y) * S)),
      S, Color, Opacity) then
      Exit;
  end;
  // Cache only visible ink, not the often unbounded layout rectangle.
  if (T.Sprite = nil) or (T.SpriteColor <> Color) or (T.SpriteScale <> S) then
  begin
    pango_layout_get_extents(T.Layout, @Ink, nil);
    if (Ink.Width <= 0) or (Ink.Height <= 0) then
      Exit;
    B := RectF(Floor(Ink.X * S / PANGO_SCALE) - 1, Floor(Ink.Y * S / PANGO_SCALE) - 1,
      Ceil((Ink.X + Ink.Width) * S / PANGO_SCALE) + 1, Ceil((Ink.Y + Ink.Height) * S / PANGO_SCALE) + 1);
    B := TRectF.Intersect(B, RectF(Floor(-X * S), Floor(-Y * S),
        Ceil((MaxSize.X - X) * S), Ceil((MaxSize.Y - Y) * S)));
    if B.IsEmpty then
      Exit;
    FreeAndNil(T.Sprite);
    T.Sprite := TBitmap.Create(Round(B.Width), Round(B.Height));
    if not T.Sprite.Map(TMapAccess.Write, D) then
    begin
      FreeAndNil(T.Sprite);
      Exit;
    end;
    try
      FillChar(D.Data^, NativeInt(D.Pitch) * T.Sprite.Height, 0);
      Context := CreateCairoFrame(D.Data, T.Sprite.Width, T.Sprite.Height, D.Pitch, S);
      try
        SetColor(Context, Color);
        DrawText(Context, T, -B.Left / S, -B.Top / S);
      finally
        DestroyCairoFrame(Context);
      end;
    finally
      T.Sprite.Unmap(D);
    end;
    T.SpriteBounds := B;
    T.SpriteScale := S;
    T.SpriteColor := Color;
  end;
  B := T.SpriteBounds;
  Dest := RectF(B.Left / S, B.Top / S, B.Right / S, B.Bottom / S);
  // Align the raster origin to physical pixels to avoid filtering the
  // same glyph twice when FMX centers a label at a half-pixel position.
  Dest.Offset(Round((TopLeft.X + X) * S) / S, Round((TopLeft.Y + Y) * S) / S);
  Src := RectF(0, 0, T.Sprite.Width, T.Sprite.Height);
  Canvas.DrawBitmap(T.Sprite, Src, Dest, Opacity);
end;

procedure GetTextRect(Layout: Pointer; var R: TRectF); cdecl;
var
  Logical: TPangoRectangle;
begin
  R := TRectF.Empty;
  if Layout = nil then
    Exit;
  pango_layout_get_extents(TCairoText(Layout).Layout, nil, @Logical);
  R := RectF(Logical.X / PANGO_SCALE, Logical.Y / PANGO_SCALE, (Logical.X + Logical.Width) / PANGO_SCALE,
    (Logical.Y + Logical.Height) / PANGO_SCALE);
end;

function PositionAtPoint(Layout: Pointer; Point: PPointF): Integer; cdecl;
var
  Index, Trailing: Integer;
begin
  Result := 0;
  if (Layout = nil) or (Point = nil) then
    Exit;
  pango_layout_xy_to_index(TCairoText(Layout).Layout, Round(Point.X * PANGO_SCALE), Round(Point.Y * PANGO_SCALE),
    @Index, @Trailing);
  Result := TCairoText(Layout).CharIndex(Index, Trailing);
end;

function MeasureRange(Layout: Pointer; Pos, Count: Integer; Region: PRectF): Integer; cdecl;
var
  I: Integer;
  R: TPangoRectangle;
  T: TCairoText;
  Bounds: TRectF;
  Previous: PRectF;
begin
  Result := 0;
  if (Layout = nil) or (Region = nil) or (Pos < 0) then
    Exit;
  T := TCairoText(Layout);
  Previous := nil;
  Count := Max(0, Min(Count, System.Length(T.Text) - Pos));
  for I := 0 to Count - 1 do
  begin
    pango_layout_index_to_pos(T.Layout, T.ByteIndex(Pos + I), @R);
    Bounds := RectF(Min(R.X, R.X + R.Width) / PANGO_SCALE, R.Y / PANGO_SCALE,
      Max(R.X, R.X + R.Width) / PANGO_SCALE, (R.Y + R.Height) / PANGO_SCALE);
    // FMX uses contiguous regions to find each visual line of a preedit paragraph.
    if (Previous <> nil) and (Previous.Top = Bounds.Top) and (Previous.Bottom = Bounds.Bottom) and
      (Previous.Right >= Bounds.Left) and (Bounds.Right >= Previous.Left) then
    begin
      Previous.Left := Min(Previous.Left, Bounds.Left);
      Previous.Right := Max(Previous.Right, Bounds.Right);
      Continue;
    end;
    Region^ := Bounds;
    Previous := Region;
    Inc(Region);
    Inc(Result);
  end;
end;

function TextToPath(Layout: Pointer; Pts: PFmuxPathPoint; Count: Integer): Integer; cdecl;
var
  Surface, Cr: Pointer;
  PathData: PCairoPath;
  Item, Point: PCairoPathData;
  I, J, N: Integer;
  Kind: TFmuxPathPointKind;
begin
  Result := 0;
  if Layout = nil then
    Exit;
  Surface := cairo_image_surface_create(CAIRO_FORMAT_ARGB32, 1, 1);
  Cr := cairo_create(Surface);
  PathData := nil;
  try
    pango_cairo_layout_path(Cr, TCairoText(Layout).Layout);
    PathData := cairo_copy_path(Cr);
    I := 0;
    while I < PathData.Count do
    begin
      Item := PCairoPathData(PByte(PathData.Data) + I * SizeOf(TCairoPathData));
      case Item.Kind of
        CAIRO_PATH_MOVE_TO:
          Kind := TFmuxPathPointKind.MoveTo;
        CAIRO_PATH_LINE_TO:
          Kind := TFmuxPathPointKind.LineTo;
        CAIRO_PATH_CURVE_TO:
          Kind := TFmuxPathPointKind.CurveTo;
      else
        Kind := TFmuxPathPointKind.Close;
      end;
      N := Max(1, Item.Length - 1);
      for J := 0 to N - 1 do
      begin
        if (Pts <> nil) and (Result < Count) then
        begin
          Pts.Kind := Kind;
          Pts.Point := PointF(0, 0);
          if Item.Kind <> CAIRO_PATH_CLOSE_PATH then
          begin
            Point := PCairoPathData(PByte(Item) + (J + 1) * SizeOf(TCairoPathData));
            Pts.Point := PointF(Point.X, Point.Y);
          end;
          Inc(Pts);
        end;
        Inc(Result);
      end;
      Inc(I, Item.Length);
    end;
  finally
    if PathData <> nil then
      cairo_path_destroy(PathData);
    cairo_destroy(Cr);
    cairo_surface_destroy(Surface);
  end;
end;

type
  PBitmapLoadLimit = ^TBitmapLoadLimit;

  TBitmapLoadLimit = record
    MaxPixels: Integer;
    Rejected: Boolean;
  end;

procedure BitmapSizePrepared(Loader: Pointer; Width, Height: Integer; Limit: PBitmapLoadLimit); cdecl;
begin
  Limit.Rejected := Limit.Rejected or (Width <= 0) or (Height <= 0) or (Int64(Width) * Height > Limit.MaxPixels);
  if Limit.Rejected then
    gdk_pixbuf_loader_set_size(Loader, 1, 1);
end;

function LoadBitmap(ReadFunc: TFmuxReadFunc; Param: Pointer; var W, H: Integer; var Bits: Pointer; MaxPixels: Integer): Pointer;
var
  Loader, Pixbuf, Err: Pointer;
  Buffer: array[0..65535] of Byte;
  N, Remaining, X, Y, Stride, Channels: Integer;
  B: PFmuxBitmap;
  Src: PByte;
  Dst: PCardinal;
  A, R, G, Blue: Cardinal;
  Closed: Boolean;
  Limit: TBitmapLoadLimit;
begin
  LoadGraphicsLibraries;
  Result := nil;
  Bits := nil;
  W := 0;
  H := 0;
  Loader := gdk_pixbuf_loader_new;
  if Loader = nil then
    Exit;
  Limit.MaxPixels := MaxPixels;
  Limit.Rejected := False;
  if MaxPixels > 0 then
    g_signal_connect_data(Loader, 'size-prepared', @BitmapSizePrepared, @Limit, nil, 0);
  B := nil;
  Err := nil;
  Closed := False;
  try
    // FMUX callbacks return zero on success; a nil buffer queries the stream size.
    Remaining := ReadFunc(Param, nil, 0);
    while Remaining > 0 do
    begin
      N := Min(Remaining, SizeOf(Buffer));
      if ReadFunc(Param, @Buffer[0], N) <> 0 then
        Exit;
      if (gdk_pixbuf_loader_write(Loader, @Buffer[0], N, @Err) = 0) or Limit.Rejected then
        Exit;
      Dec(Remaining, N);
    end;
    Closed := True;
    if (gdk_pixbuf_loader_close(Loader, @Err) = 0) or Limit.Rejected then
      Exit;
    Pixbuf := gdk_pixbuf_loader_get_pixbuf(Loader);
    if Pixbuf = nil then
      Exit;
    W := gdk_pixbuf_get_width(Pixbuf);
    H := gdk_pixbuf_get_height(Pixbuf);
    if (MaxPixels > 0) and (Int64(W) * H > MaxPixels) then
      Exit;
    B := FmuxBitmapCreate(W, H, nil);
    Stride := gdk_pixbuf_get_rowstride(Pixbuf);
    Channels := gdk_pixbuf_get_n_channels(Pixbuf);
    for Y := 0 to H - 1 do
    begin
      Src := gdk_pixbuf_get_pixels(Pixbuf) + NativeInt(Y) * Stride;
      Dst := PCardinal(PByte(B.Data) + NativeInt(Y) * W * 4);
      for X := 0 to W - 1 do
      begin
        A := 255;
        if Channels = 4 then
          A := PByte(Src + 3)^;
        R := (Src^ * A + 127) div 255;
        G := (PByte(Src + 1)^ * A + 127) div 255;
        Blue := (PByte(Src + 2)^ * A + 127) div 255;
        Dst^ := (A shl 24) or (R shl 16) or (G shl 8) or Blue;
        Inc(Src, Channels);
        Inc(Dst);
      end;
    end;
    Bits := B.Data;
    Result := B;
  finally
    if not Closed then
      gdk_pixbuf_loader_close(Loader, nil);
    if (Result = nil) and (B <> nil) then
      FmuxBitmapDestroy(B);
    if Err <> nil then
      g_error_free(Err);
    g_object_unref(Loader);
  end;
end;

function BitmapLoad(ReadFunc: TFmuxReadFunc; Param: Pointer; var W, H: Integer; var Bits: Pointer): Pointer; cdecl;
begin
  Result := LoadBitmap(ReadFunc, Param, W, H, Bits, 0);
end;

function BitmapSave(WriteFunc: TFmuxReadFunc; Param: Pointer; W, H: Integer; Bits: Pointer; Extension: PChar): Boolean; cdecl;
var
  Pixbuf, Buffer, Err: Pointer;
  Size, Offset: NativeUInt;
  X, Y, Stride, Chunk: Integer;
  Src: PCardinal;
  Dst: PByte;
  Color, A: Cardinal;
  FormatName: UTF8String;
begin
  LoadGraphicsLibraries;
  Result := False;
  if (Bits = nil) or (W <= 0) or (H <= 0) then
    Exit;
  FormatName := UTF8String(LowerCase(string(Extension)).TrimLeft(['.']));
  if FormatName = 'jpg' then
    FormatName := 'jpeg';
  Pixbuf := gdk_pixbuf_new(GDK_COLORSPACE_RGB, 1, 8, W, H);
  if Pixbuf = nil then
    Exit;
  Buffer := nil;
  Err := nil;
  try
    Stride := gdk_pixbuf_get_rowstride(Pixbuf);
    for Y := 0 to H - 1 do
    begin
      Src := PCardinal(PByte(Bits) + NativeInt(Y) * W * 4);
      Dst := gdk_pixbuf_get_pixels(Pixbuf) + NativeInt(Y) * Stride;
      for X := 0 to W - 1 do
      begin
        Color := Src^;
        A := Color shr 24;
        if A = 0 then
        begin
          Dst^ := 0;
          PByte(Dst + 1)^ := 0;
          PByte(Dst + 2)^ := 0;
        end
        else
        begin
          Dst^ := Min(255, (((Color shr 16) and 255) * 255 + A div 2) div A);
          PByte(Dst + 1)^ := Min(255, (((Color shr 8) and 255) * 255 + A div 2) div A);
          PByte(Dst + 2)^ := Min(255, ((Color and 255) * 255 + A div 2) div A);
        end;
        PByte(Dst + 3)^ := A;
        Inc(Src);
        Inc(Dst, 4);
      end;
    end;
    if gdk_pixbuf_save_to_bufferv(Pixbuf, @Buffer, @Size, PAnsiChar(FormatName), nil, nil, @Err) = 0 then
      Exit;
    Offset := 0;
    while Offset < Size do
    begin
      Chunk := Min(NativeUInt(65536), Size - Offset);
      if WriteFunc(Param, PByte(Buffer) + Offset, Chunk) <> 0 then
        Exit;
      Inc(Offset, Chunk);
    end;
    Result := True;
  finally
    if Err <> nil then
      g_error_free(Err);
    if Buffer <> nil then
      g_free(Buffer);
    g_object_unref(Pixbuf);
  end;
end;

type
  PBitmapBufferWriter = ^TBitmapBufferWriter;

  TBitmapBufferWriter = record
    Stream: TBytesStream;
    MaxBytes: Integer;
  end;

function WriteBitmapBytes(Param, Data: Pointer; Size: LongWord): Integer; cdecl;
var
  Writer: PBitmapBufferWriter;
begin
  Writer := Param;
  if Writer.Stream.Size + Int64(Size) > Writer.MaxBytes then
    Exit(-1);
  Writer.Stream.WriteBuffer(Data^, Size);
  Result := 0;
end;

function ReadBitmapBytes(Param, Data: Pointer; Size: LongWord): Integer; cdecl;
var
  Stream: TBytesStream;
begin
  Stream := TBytesStream(Param);
  if Data = nil then
    Exit(Stream.Size);
  if Stream.Read(Data^, Size) = Integer(Size) then
    Result := 0
  else
    Result := -1;
end;

function EncodeBitmapPng(Pixels: Pointer; W, H, MaxBytes: Integer; out Bytes: TBytes): Boolean;
var
  Writer: TBitmapBufferWriter;
begin
  Writer.Stream := TBytesStream.Create;
  Writer.MaxBytes := MaxBytes;
  try
    Result := BitmapSave(WriteBitmapBytes, @Writer, W, H, Pixels, 'png');
    if Result then
      Bytes := Copy(Writer.Stream.Bytes, 0, Writer.Stream.Size);
  finally
    Writer.Stream.Free;
  end;
end;

function DecodeBitmapBytes(const Bytes: TBytes; MaxPixels: Integer; out W, H: Integer; out Pixels: TBytes): Boolean;
var
  Stream: TBytesStream;
  Bitmap, Bits: Pointer;
begin
  W := 0;
  H := 0;
  Stream := TBytesStream.Create(Bytes);
  try
    Bitmap := LoadBitmap(ReadBitmapBytes, Stream, W, H, Bits, MaxPixels);
    Result := Bitmap <> nil;
    if not Result then
    begin
      W := 0;
      H := 0;
      Exit;
    end;
    try
      SetLength(Pixels, NativeInt(W) * H * 4);
      Move(Bits^, Pixels[0], Length(Pixels));
    finally
      FmuxBitmapDestroy(Bitmap);
    end;
  finally
    Stream.Free;
  end;
end;

procedure AssignCairoApi;
begin
  FMUX.Api.FmuxCreatePDFContext := CreatePDFContext;
  FMUX.Api.FmuxDestroyPDFContext := DestroyPDFContext;
  FMUX.Api.FmuxPDFContextNewPage := PDFContextNewPage;
  FMUX.Api.FmuxCreateContext := CreateContext;
  FMUX.Api.FmuxDestroyContext := DestroyCairoFrame;
  FMUX.Api.FmuxSave := Save;
  FMUX.Api.FmuxRestore := Restore;
  FMUX.Api.FmuxSetClipRects := SetClipRects;
  FMUX.Api.FmuxIntersectClipRect := IntersectClip;
  FMUX.Api.FmuxExcludeClipRect := ExcludeClip;
  FMUX.Api.FmuxCanvasSetMatrix := SetMatrix;
  FMUX.Api.FmuxCanvasSetQuality := SetQuality;
  FMUX.Api.FmuxCanvasClear := Clear;
  FMUX.Api.FmuxCanvasClearRect := ClearRect;
  FMUX.Api.FmuxCanvasSetFillColor := SetColor;
  FMUX.Api.FmuxCanvasSetFillGradient := SetGradient;
  FMUX.Api.FmuxCanvasSetFillRadialGradient := SetRadialGradient;
  FMUX.Api.FmuxCanvasSetFillBitmap := SetBitmap;
  FMUX.Api.FmuxCanvasRect := RectPath;
  FMUX.Api.FmuxCanvasEllipse := EllipsePath;
  FMUX.Api.FmuxCanvasLine := LinePath;
  FMUX.Api.FmuxCanvasPath := Path;
  FMUX.Api.FmuxCanvasFill := Fill;
  FMUX.Api.FmuxCanvasStroke := Stroke;
  FMUX.Api.FmuxCanvasPtInPath := PtInPath;
  FMUX.Api.FmuxCanvasSetStrokeWidth := SetStrokeWidth;
  FMUX.Api.FmuxCanvasSetStrokeCap := SetStrokeCap;
  FMUX.Api.FmuxCanvasSetStrokeJoin := SetStrokeJoin;
  FMUX.Api.FmuxCanvasSetStrokeDash := SetStrokeDash;
  FMUX.Api.FmuxCreateTextLayout := CreateText;
  FMUX.Api.FmuxDestroyTextLayout := DestroyText;
  FMUX.Api.FmuxDrawTextLayout := DrawText;
  FMUX.Api.FmuxGetTextLayoutRect := GetTextRect;
  FMUX.Api.FmuxLayoutPositionAtPoint := PositionAtPoint;
  FMUX.Api.FmuxLayoutMeasureRange := MeasureRange;
  FMUX.Api.FmuxLayoutToPath := TextToPath;
  FMUX.Api.FmuxBitmapLoad := BitmapLoad;
  FMUX.Api.FmuxBitmapSave := BitmapSave;
end;

initialization
  PreviousInit := TProcedure(InitProc);
  InitProc := @InitializeCairoLayout;

finalization
  FreeAndNil(GlyphAtlas);
  if RegisteredGPU then
    FMX.Canvas.GPU.UnregisterCanvasClasses;
  if InitProc = @InitializeCairoLayout then
    InitProc := @PreviousInit;

end.

