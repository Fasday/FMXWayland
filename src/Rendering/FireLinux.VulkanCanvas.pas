{ FireLinux: FMX GPU canvas with retained Vulkan window contents. MIT license. }
unit FireLinux.VulkanCanvas;

interface

procedure RegisterVulkanCanvas;

implementation

uses
  System.Classes, System.SysUtils, System.Types, System.UITypes, System.UIConsts,
  System.Math, System.Math.Vectors, FMX.Types, FMX.Graphics, FMX.Types3D,
  FMX.Canvas.GPU, FMX.Canvas.GPU.Helpers, FMX.StrokeBuilder, FireLinux.Vulkan,
  FireLinux.VulkanDevice;

type
  // The concrete TCanvasGpu is private to FMX. Keep FMX in charge of its
  // context, bitmap handles, global batching helper and nested scenes.
  TCanvasAccess = class(TCustomCanvasGpu);

  TNativeCanvasClass = class of TCanvasAccess;

  TVulkanCanvasState = class(TCanvasSaveState)
  private
    Previous: TVulkanCanvasState;
    NativeState: TCanvasSaveState;
  protected
    procedure AssignTo(Dest: TPersistent); override;
  public
    procedure Assign(Source: TPersistent); override;
  end;

  TVulkanCanvas = class(TCustomCanvasGpu, IModulateCanvas)
  private
    FInner: TCanvasAccess;
    FPreviousQuality: TCanvasQuality;
    FState: TVulkanCanvasState;
    FBackground, FExcludedBounds: TRectF;
    FStrokeBuilder: TStrokeBuilder;
    function DrawCoverage(const Bounds: TRectF; const Direction: TPointF; Radius, HalfStroke: Single; const Corners: TCorners; Brush: TBrush; Opacity: Single): Boolean;
    procedure PrepareStroke(const Brush: TStrokeBrush);
    procedure DrawStroke(const Bounds: TRectF; Opacity: Single);
    procedure DrawGradient(const Gradient: TGradient; Opacity: Single; const Vertices, UV: TCanvasHelper.TVertexArray; const Indices: TCanvasHelper.TIndexArray);
    procedure SaveClip;
    function GetModulateColor: TAlphaColor;
    procedure SetModulateColor(const AColor: TAlphaColor);
    function FillFan(const Points: TPolygon; const Bounds: TRectF; Opacity: Single; Brush: TBrush): Boolean;
  protected
    constructor CreateFromWindow(const AParent: TWindowHandle; const AWidth, AHeight: Single; const AQuality: TCanvasQuality); override;
    constructor CreateFromBitmap(const ABitmap: TBitmap; const AQuality: TCanvasQuality); override;
    function CreateSaveState: TCanvasSaveState; override;
    function DoBeginScene(AClipRects: PClipRects; AContextHandle: THandle): Boolean; override;
    procedure DoEndScene; override;
    procedure DoFlush; override;
    procedure DoSetMatrix(const M: TMatrix); override;
    procedure DoBlendingChanged; override;
    procedure DoExcludeClipRect(const ARect: TRectF); override;
    procedure DoIntersectClipRect(const ARect: TRectF); override;
    procedure DoClear(const Color: TAlphaColor); override;
    procedure DoClearRect(const ARect: TRectF; const AColor: TAlphaColor); override;
    procedure DoFillRoundRect(const ARect: TRectF; const XRadius, YRadius: Single; const ACorners: TCorners; const AOpacity: Single; const ABrush: TBrush; const ACornerType: TCornerType); override;
    procedure DoDrawRoundRect(const ARect: TRectF; const XRadius, YRadius: Single; const ACorners: TCorners; const AOpacity: Single; const ABrush: TStrokeBrush; const ACornerType: TCornerType); override;
    procedure DoFillPath(const APath: TPathData; const AOpacity: Single; const ABrush: TBrush); override;
    class function DoInitializeBitmap(const Width, Height: Integer; const Scale: Single; var PixelFormat: TPixelFormat): THandle; override;
    class procedure DoFinalizeBitmap(var Bitmap: THandle); override;
    class function DoMapBitmap(const Bitmap: THandle; const Access: TMapAccess; var Data: TBitmapData): Boolean; override;
    class procedure DoUnmapBitmap(const Bitmap: THandle; var Data: TBitmapData); override;
    class function DoCopyImageToBitmap(const Source: THandle; const Dest: TBitmap): Boolean; override;
    procedure DoDrawBitmap(const ABitmap: TBitmap; const SrcRect, DstRect: TRectF; const AOpacity: Single; const HighSpeed: Boolean); override;
    procedure DoDrawLine(const APt1, APt2: TPointF; const AOpacity: Single; const ABrush: TStrokeBrush); override;
    procedure DoDrawPath(const APath: TPathData; const AOpacity: Single; const ABrush: TStrokeBrush); override;
    function DoDrawPolygon(const Points: TPolygon; const AOpacity: Single; const ABrush: TStrokeBrush): Boolean; override;
    function DoFillPolygon(const Points: TPolygon; const AOpacity: Single; const ABrush: TBrush): Boolean; override;
    procedure DoDrawRect(const ARect: TRectF; const AOpacity: Single; const ABrush: TStrokeBrush); override;
    procedure DoDrawEllipse(const ARect: TRectF; const AOpacity: Single; const ABrush: TStrokeBrush); override;
    procedure DoFillRect(const ARect: TRectF; const AOpacity: Single; const ABrush: TBrush); override;
    procedure DoFillEllipse(const ARect: TRectF; const AOpacity: Single; const ABrush: TBrush); override;
  public
    destructor Destroy; override;
    class function GetCanvasStyle: TCanvasStyles; override;
    procedure SetSize(const AWidth, AHeight: Single); override;
    class function GetAttribute(const Value: TCanvasAttribute): Integer; override;
    function PtInPath(const APoint: TPointF; const APath: TPathData): Boolean; override;
    procedure DrawTexture(const Dst, Src: TRectF; const Color: TAlphaColor; const Texture: TTexture); override;
  end;

var
  NativeClass: TNativeCanvasClass;

threadvar
  ActiveCanvasQuality: TCanvasQuality;

procedure RegisterVulkanCanvas;
begin
  // FMX selects the first default GPU class. Claim the slot but advertise
  // GPU support only once we have obtained FMX's own concrete class.
  TCanvasManager.RegisterCanvas(TVulkanCanvas, True, False);
  FMX.Canvas.GPU.RegisterCanvasClasses;
  TCanvasManager.EnableSoftwareCanvas(False);
  NativeClass := TNativeCanvasClass(TCanvasManager.DefaultCanvas);
  TCanvasManager.EnableSoftwareCanvas(False);
end;

class function TVulkanCanvas.GetCanvasStyle: TCanvasStyles;
begin
  if NativeClass = nil then
    Exit([]);
  Result := [TCanvasStyle.NeedGPUSurface, TCanvasStyle.SupportClipRects];
end;

constructor TVulkanCanvas.CreateFromWindow(const AParent: TWindowHandle; const AWidth, AHeight: Single; const AQuality: TCanvasQuality);
begin
  inherited;
  FInner := NativeClass.CreateFromWindow(AParent, AWidth, AHeight, AQuality);
  FContext := FInner.Context;
end;

constructor TVulkanCanvas.CreateFromBitmap(const ABitmap: TBitmap; const AQuality: TCanvasQuality);
var
  LayerQuality: TCanvasQuality;
begin
  LayerQuality := AQuality;
  // FMX creates effect caches as ordinary bitmaps during the parent scene.
  // A populated texture must retain its pixels: a new MSAA attachment starts empty.
  if (AQuality = TCanvasQuality.SystemDefault) and (ActiveCanvasQuality <> TCanvasQuality.SystemDefault) and
    ABitmap.HandleAllocated and (TBitmapCtx(ABitmap.Handle).RenderTarget.Handle = 0) then
    LayerQuality := ActiveCanvasQuality;
  inherited CreateFromBitmap(ABitmap, LayerQuality);
  FInner := NativeClass.CreateFromBitmap(ABitmap, LayerQuality);
  FContext := FInner.Context;
end;

destructor TVulkanCanvas.Destroy;
begin
  FStrokeBuilder.Free;
  FContext := nil;
  FInner.Free;
  inherited;
end;

procedure TVulkanCanvas.SetSize(const AWidth, AHeight: Single);
begin
  inherited;
  FInner.SetSize(AWidth, AHeight);
end;

function TVulkanCanvas.GetModulateColor: TAlphaColor;
begin
  Result := TCustomCanvasGpu.ModulateColor;
end;

procedure TVulkanCanvas.SetModulateColor(const AColor: TAlphaColor);
begin
  TCustomCanvasGpu.ModulateColor := AColor;
end;

function TVulkanCanvas.DoBeginScene(AClipRects: PClipRects; AContextHandle: THandle): Boolean;
begin
  FState := nil;
  FExcludedBounds := TRectF.Empty;
  FBackground := TRectF.Empty;
  if (Parent <> nil) and (AClipRects <> nil) and (Length(AClipRects^) = 1) then
    FBackground := AClipRects^[0];
  Result := inherited DoBeginScene(AClipRects, AContextHandle) and FInner.BeginScene(AClipRects, AContextHandle);
  if Result then
  begin
    FPreviousQuality := ActiveCanvasQuality;
    ActiveCanvasQuality := Quality;
  end;
end;

procedure TVulkanCanvas.DoEndScene;
begin
  try
    // The inner canvas sends the bitmap change notification.
    FInner.EndScene;
  finally
    ActiveCanvasQuality := FPreviousQuality;
  end;
end;

procedure TVulkanCanvas.DoFlush;
begin
  FInner.Flush;
end;

procedure TVulkanCanvas.DoSetMatrix(const M: TMatrix);
begin
  FInner.SetMatrix(M);
end;

procedure TVulkanCanvas.DoBlendingChanged;
begin
  FInner.Blending := Blending;
end;

procedure TVulkanCanvas.DoClear(const Color: TAlphaColor);
begin
  FBackground := TRectF.Empty;
  FInner.Clear(Color);
end;

procedure TVulkanCanvas.DoClearRect(const ARect: TRectF; const AColor: TAlphaColor);
begin
  // FMX clears each update rectangle when SupportClipRects is advertised.
  // The Vulkan render area already limits this clear, including the stencil.
  if not FBackground.IsEmpty and (ARect = FBackground) then
    DoClear(AColor)
  else
    FInner.ClearRect(ARect, AColor);
end;

function TVulkanCanvas.CreateSaveState: TCanvasSaveState;
begin
  Result := TVulkanCanvasState.Create;
end;

procedure TVulkanCanvasState.Assign(Source: TPersistent);
begin
  inherited;
  if Source is TVulkanCanvas then
  begin
    Previous := TVulkanCanvas(Source).FState;
    TVulkanCanvas(Source).FState := Self;
    NativeState := nil;
  end;
end;

procedure TVulkanCanvasState.AssignTo(Dest: TPersistent);
begin
  if Dest is TVulkanCanvas then
  begin
    var Canvas := TVulkanCanvas(Dest);
    if NativeState <> nil then
    begin
      // FMX inverts the stencil to exclude a rectangle. Restoring only
      // the drawing mode would invert overlapping pixels a second time
      // when the next control installs its own exclusion.
      var Excluding := Canvas.Helper.DrawingMode = TDrawingMode.ReadStencilInvert;
      Canvas.FInner.RestoreState(NativeState);
      if Excluding and (Canvas.Helper.DrawingMode = TDrawingMode.Normal) then
      begin
        TVulkanContext(Canvas.Context).ClearCanvasStencil(Canvas.FExcludedBounds);
        Canvas.FExcludedBounds := TRectF.Empty;
      end;
    end;
    Canvas.FState := Previous;
  end;
  inherited;
end;

procedure TVulkanCanvas.SaveClip;
begin
  // Restoring a native save state flushes the batch even without a clip
  // change. Save the native clip lazily so adjacent controls can batch.
  if (FState <> nil) and (FState.NativeState = nil) then
    FState.NativeState := FInner.SaveState;
end;

procedure TVulkanCanvas.DoIntersectClipRect(const ARect: TRectF);
begin
  SaveClip;
  FInner.IntersectClipRect(ARect);
end;

procedure TVulkanCanvas.DoExcludeClipRect(const ARect: TRectF);
begin
  SaveClip;
  // Only reset pixels touched by the exclusion when the outer mask ends.
  // Include all four transformed corners, also for rotated controls.
  var A := TRectF.Create(TransformPoint(ARect.TopLeft), TransformPoint(ARect.BottomRight), True);
  var B := TRectF.Create(TransformPoint(PointF(ARect.Right, ARect.Top)),
    TransformPoint(PointF(ARect.Left, ARect.Bottom)), True);
  var R := RectF(Min(A.Left, B.Left), Min(A.Top, B.Top), Max(A.Right, B.Right), Max(A.Bottom, B.Bottom));
  if FExcludedBounds.IsEmpty then
    FExcludedBounds := R
  else
    FExcludedBounds := TRectF.Union(FExcludedBounds, R);
  FInner.ExcludeClipRect(ARect);
end;

class function TVulkanCanvas.DoInitializeBitmap(const Width, Height: Integer; const Scale: Single; var PixelFormat: TPixelFormat): THandle;
begin
  Result := NativeClass.DoInitializeBitmap(Width, Height, Scale, PixelFormat);
end;

class procedure TVulkanCanvas.DoFinalizeBitmap(var Bitmap: THandle);
begin
  NativeClass.DoFinalizeBitmap(Bitmap);
end;

class function TVulkanCanvas.DoMapBitmap(const Bitmap: THandle; const Access: TMapAccess; var Data: TBitmapData): Boolean;
begin
  Result := NativeClass.DoMapBitmap(Bitmap, Access, Data);
end;

class procedure TVulkanCanvas.DoUnmapBitmap(const Bitmap: THandle; var Data: TBitmapData);
begin
  NativeClass.DoUnmapBitmap(Bitmap, Data);
end;

class function TVulkanCanvas.DoCopyImageToBitmap(const Source: THandle; const Dest: TBitmap): Boolean;
begin
  Result := NativeClass.DoCopyImageToBitmap(Source, Dest);
end;

procedure TVulkanCanvas.DoDrawBitmap(const ABitmap: TBitmap; const SrcRect, DstRect: TRectF; const AOpacity: Single; const HighSpeed: Boolean);
begin
  FInner.DoDrawBitmap(ABitmap, SrcRect, DstRect, AOpacity, HighSpeed);
end;

procedure TVulkanCanvas.DrawGradient(const Gradient: TGradient; Opacity: Single; const Vertices, UV: TCanvasHelper.TVertexArray; const Indices: TCanvasHelper.TIndexArray);
const
  BatchSize = 12288;
var
  G: TGradient;
begin
  if (Opacity <= 0) or (Gradient.Points.Count = 0) then
    Exit;
  if Gradient.Points.Count = 1 then
  begin
    var Color := PremultiplyAlpha(MakeColor(Gradient.Points[0].Color, Opacity));
    var Colors: TCanvasHelper.TAlphaColorArray;
    SetLength(Colors, Length(Vertices));
    for var I := 0 to High(Colors) do
      Colors[I] := Color;
    Helper.FillTriangles(Vertices, Colors, Indices, Length(Vertices), Length(Indices) div 3);
    Exit;
  end;
  G := Gradient;
  if Opacity < 1 then
    G := TGradient.Create;
  try
    if G <> Gradient then
    begin
      G.Assign(Gradient);
      G.ApplyOpacity(Opacity);
    end;
    // TGradient.Equal ignores the style in RAD Studio 13.
    Helper.Flush;
    // Unlike FillTriangles, GradientTriangles cannot split oversized meshes.
    if (Length(Vertices) <= 24576) and (Length(Indices) <= 36864) then
      Helper.GradientTriangles(G, Vertices, UV, Indices, Length(Vertices), Length(Indices) div 3)
    else
    begin
      var BatchVertices, BatchUV: TCanvasHelper.TVertexArray;
      var BatchIndices: TCanvasHelper.TIndexArray;
      SetLength(BatchVertices, BatchSize);
      SetLength(BatchUV, BatchSize);
      SetLength(BatchIndices, BatchSize);
      var First := 0;
      while First < Length(Indices) do
      begin
        var Count := Min(BatchSize, Length(Indices) - First);
        for var I := 0 to Count - 1 do
        begin
          BatchIndices[I] := I;
          BatchVertices[I] := Vertices[Indices[First + I]];
          BatchUV[I] := UV[Indices[First + I]];
        end;
        Helper.GradientTriangles(G, BatchVertices, BatchUV, BatchIndices, Count, Count div 3);
        Inc(First, Count);
      end;
    end;
    Helper.Flush;
  finally
    if G <> Gradient then
      G.Free;
  end;
end;

function GradientStroke(const Brush: TStrokeBrush): TStrokeBrush;
var
  Source: TBrush;
begin
  Source := Brush;
  while (Source <> nil) and (Source.Kind = TBrushKind.Resource) do
    Source := Source.Resource.Brush;
  if (Source is TStrokeBrush) and (Source.Kind = TBrushKind.Gradient) then
    Result := TStrokeBrush(Source)
  else
    Result := nil;
end;

procedure TVulkanCanvas.PrepareStroke(const Brush: TStrokeBrush);
begin
  if FStrokeBuilder = nil then
    FStrokeBuilder := TStrokeBuilder.Create;
  FStrokeBuilder.Brush := Brush;
  // FMX's thin path approximates coverage with per-vertex alpha, which
  // GradientTriangles discards. Tessellate at full width in local space
  // and undo the uniform scale before applying the canvas transform.
  var S := Max(1.0, 3.0 / Max(0.001, FStrokeBuilder.Brush.Thickness));
  FStrokeBuilder.Matrix := TMatrix.CreateScaling(S, S);
end;

procedure TVulkanCanvas.DrawStroke(const Bounds: TRectF; Opacity: Single);
var
  Vertices, UV: TCanvasHelper.TVertexArray;
  Origin, Axis, Start, Delta, P: TPointF;
  T, AxisLength2: Single;
begin
  var G := FStrokeBuilder.Brush.Gradient;
  if (Length(FStrokeBuilder.Indices) < 3) or (Opacity <= 0) or (G.Points.Count = 0) then
    Exit;
  Vertices := FStrokeBuilder.Vertices;
  SetLength(UV, Length(Vertices));
  var InvScale := 1 / FStrokeBuilder.Matrix.m11;
  Start := PointF(G.StartPosition.X, G.StartPosition.Y);
  Delta := PointF(G.StopPosition.X, G.StopPosition.Y) - Start;
  Origin := Bounds.TopLeft + PointF(Start.X * Bounds.Width, Start.Y * Bounds.Height);
  Axis := PointF(Delta.X * Bounds.Width, Delta.Y * Bounds.Height);
  AxisLength2 := Axis.X * Axis.X + Axis.Y * Axis.Y;
  for var I := 0 to High(Vertices) do
  begin
    P := Vertices[I] * InvScale;
    Vertices[I] := TransformPoint(P);
    // Cairo anchors the gradient to the unstroked geometry. Project in
    // local units so diagonal gradients survive non-square bounds and rotation.
    if G.Style = TGradientStyle.Linear then
    begin
      if AxisLength2 > 0 then
        T := ((P.X - Origin.X) * Axis.X + (P.Y - Origin.Y) * Axis.Y) / AxisLength2
      else
        T := 0.5;
      UV[I] := Start + Delta * T;
    end
    else
      UV[I] := PointF((P.X - Bounds.Left) / Max(0.001, Bounds.Width),
          (P.Y - Bounds.Top) / Max(0.001, Bounds.Height));
  end;
  DrawGradient(G, Opacity, Vertices, UV, FStrokeBuilder.Indices);
end;

// Supply the actual outline to the fragment shader. Only the supporting
// quad (or four strips for a hollow shape) is rasterized. The 1 px margin
// includes pixel centres just outside the geometric edge.
function TVulkanCanvas.DrawCoverage(const Bounds: TRectF; const Direction: TPointF; Radius, HalfStroke: Single; const Corners: TCorners; Brush: TBrush; Opacity: Single): Boolean;
const
  Ring: array[0..23] of Integer = (0, 1, 5, 0, 5, 4, 1, 2, 6, 1, 6, 5, 2, 3, 7, 2, 7, 6, 3, 0, 4, 3, 4, 7);
var
  Shape: TVulkanCanvasCoverage;
  Vertices, UV: TCanvasHelper.TVertexArray;
  Colors: TCanvasHelper.TAlphaColorArray;
  Indices: TCanvasHelper.TIndexArray;
  Center, XAxis, YAxis: TPointF;
  PixelScale, W, H, Pad, Inset, S: Single;

  procedure Corner(I: Integer; X, Y: Single);
  begin
    Vertices[I] := Center + XAxis * X + YAxis * Y;
    if Length(UV) > 0 then
    begin
      var P := PointF(X / Bounds.Width, Y / Bounds.Height);
      if Brush.Gradient.Style = TGradientStyle.Linear then
      begin
        var G := Brush.Gradient;
        var D := PointF(G.StopPosition.X - G.StartPosition.X, G.StopPosition.Y - G.StartPosition.Y);
        var Axis := PointF(D.X * Bounds.Width, D.Y * Bounds.Height);
        var Denom := Axis.X * Axis.X + Axis.Y * Axis.Y;
        if Denom > 0 then
        begin
          var Start := PointF(G.StartPosition.X, G.StartPosition.Y);
          var Offset := PointF(X + W - Start.X * Bounds.Width, Y + H - Start.Y * Bounds.Height);
          UV[I] := Start + D * ((Offset.X * Axis.X + Offset.Y * Axis.Y) / Denom);
          Exit;
        end;
      end;
      UV[I] := PointF(0.5, 0.5) + P;
    end;
  end;

  procedure Box(I: Integer; DX, DY: Single);
  begin
    Corner(I, -DX, -DY);
    Corner(I + 1, DX, -DY);
    Corner(I + 2, DX, DY);
    Corner(I + 3, -DX, DY);
  end;

begin
  Result := False;
  if (Brush = nil) or not (Brush.Kind in [TBrushKind.Solid, TBrushKind.Gradient]) or
    (Quality = TCanvasQuality.HighPerformance) or AlignToPixels or not Blending or
    not (Helper.DrawingMode in [TDrawingMode.Normal, TDrawingMode.ReadStencilInvert]) or
    not (Context is TVulkanContext) or Bounds.IsEmpty or (HalfStroke < 0) then
    Exit;
  if (Opacity <= 0) or ((Brush.Kind = TBrushKind.Solid) and (Brush.Color shr 24 = 0)) then
    Exit(True);
  // Distances are in device pixels. Leave non-uniform transforms and
  // reflections to the regular path renderer.
  var M := Matrix;
  if not SameValue(M.m11, M.m22, 1E-5) or not SameValue(M.m12, -M.m21, 1E-5) then
    Exit;
  Center := TransformPoint(Bounds.CenterPoint);
  XAxis := PointF(Direction.X * M.m11 + Direction.Y * M.m21,
    Direction.X * M.m12 + Direction.Y * M.m22);
  YAxis := PointF(-XAxis.Y, XAxis.X);
  S := XAxis.Length;
  var VK := TVulkanContext(Context);
  var Factors := VK.CanvasPixelScale;
  PixelScale := S * (Factors.X + Factors.Y) * 0.5;
  if PixelScale < 0.0001 then
    Exit;
  W := Bounds.Width * 0.5;
  H := Bounds.Height * 0.5;
  Radius := Min(Radius, Min(W, H));
  Shape.Box := Vector3D(Center.X * Factors.X, Center.Y * Factors.Y, W * S * Factors.X, H * S * Factors.Y);
  Shape.Radii := Vector3D(Ord(TCorner.TopLeft in Corners) * Radius * PixelScale,
    Ord(TCorner.TopRight in Corners) * Radius * PixelScale,
    Ord(TCorner.BottomLeft in Corners) * Radius * PixelScale,
    Ord(TCorner.BottomRight in Corners) * Radius * PixelScale);
  Shape.Axis := Vector3D(XAxis.X / S, XAxis.Y / S, HalfStroke * PixelScale, 0);
  Pad := HalfStroke + 1 / PixelScale;
  Inset := Pad + Radius;
  if (HalfStroke > 0) and (Min(W, H) > Inset) then
  begin
    SetLength(Vertices, 8);
    SetLength(Indices, Length(Ring));
    Move(Ring[0], Indices[0], SizeOf(Ring));
  end
  else
  begin
    SetLength(Vertices, 4);
    Indices := [0, 1, 2, 0, 2, 3];
  end;
  if Brush.Kind = TBrushKind.Gradient then
    SetLength(UV, Length(Vertices));
  Box(0, W + Pad, H + Pad);
  if Length(Vertices) = 8 then
    Box(4, W - Inset, H - Inset);
  Helper.Flush;
  VK.CanvasCoverage := Shape;
  try
    if Brush.Kind = TBrushKind.Gradient then
      DrawGradient(Brush.Gradient, Opacity, Vertices, UV, Indices)
    else
    begin
      var Color := PremultiplyAlpha(MakeColor(Brush.Color, Opacity));
      SetLength(Colors, Length(Vertices));
      for var I := 0 to High(Colors) do
        Colors[I] := Color;
      Helper.FillTriangles(Vertices, Colors, Indices, Length(Vertices), Length(Indices) div 3);
    end;
    Helper.Flush;
    Inc(VulkanDevice.Counters.AnalyticShapes);
  finally
    VK.CanvasCoverage := Default(TVulkanCanvasCoverage);
  end;
  Result := True;
end;

procedure TVulkanCanvas.DoFillRoundRect(const ARect: TRectF; const XRadius, YRadius: Single; const ACorners: TCorners; const AOpacity: Single; const ABrush: TBrush; const ACornerType: TCornerType);
begin
  if (ACornerType = TCornerType.Round) and (XRadius > 0) and SameValue(XRadius, YRadius) and
    DrawCoverage(ARect, PointF(1, 0), XRadius, 0, ACorners, ABrush, AOpacity) then
    Exit;
  inherited;
end;

procedure TVulkanCanvas.DoDrawRoundRect(const ARect: TRectF; const XRadius, YRadius: Single; const ACorners: TCorners; const AOpacity: Single; const ABrush: TStrokeBrush; const ACornerType: TCornerType);
begin
  if (ACornerType = TCornerType.Round) and (XRadius > 0) and SameValue(XRadius, YRadius) and
    (ABrush.Dash = TStrokeDash.Solid) and (ABrush.Thickness > 0) and
    DrawCoverage(ARect, PointF(1, 0), XRadius, ABrush.Thickness * 0.5, ACorners, ABrush, AOpacity) then
    Exit;
  inherited;
end;

procedure TVulkanCanvas.DoDrawLine(const APt1, APt2: TPointF; const AOpacity: Single; const ABrush: TStrokeBrush);
begin
  if (ABrush.Kind = TBrushKind.Solid) and (ABrush.Dash = TStrokeDash.Solid) and
    (ABrush.Thickness > 0) and (APt1 <> APt2) then
  begin
    var Half := ABrush.Thickness * 0.5;
    var D := APt2 - APt1;
    var C := (APt1 + APt2) * 0.5;
    var W := D.Length * 0.5 + Half;
    if DrawCoverage(RectF(C.X - W, C.Y - Half, C.X + W, C.Y + Half), D.Normalize,
      Ord(ABrush.Cap = TStrokeCap.Round) * Half, 0, AllCorners, ABrush, AOpacity) then
      Exit;
  end;
  var Brush := GradientStroke(ABrush);
  if Brush <> nil then
  begin
    if (Brush.Thickness <= 0) or (AOpacity <= 0) or (APt1 = APt2) then
      Exit;
    PrepareStroke(Brush);
    FStrokeBuilder.BuildLine(APt1, APt2, 1);
    DrawStroke(TRectF.Create(APt1, APt2, True), AOpacity);
  end
  else
    FInner.DoDrawLine(APt1, APt2, AOpacity, ABrush);
end;

procedure TVulkanCanvas.DoDrawPath(const APath: TPathData; const AOpacity: Single; const ABrush: TStrokeBrush);
begin
  var Brush := GradientStroke(ABrush);
  if Brush <> nil then
  begin
    if (Brush.Thickness <= 0) or (AOpacity <= 0) then
      Exit;
    PrepareStroke(Brush);
    if Brush.Dash in [TStrokeDash.Solid, TStrokeDash.Custom] then
      FStrokeBuilder.BuildSolidPath(APath, 1)
    else
      FStrokeBuilder.BuildIntermPath(APath, 1);
    DrawStroke(APath.GetBounds, AOpacity);
  end
  else
    FInner.DoDrawPath(APath, AOpacity, ABrush);
end;

function TVulkanCanvas.DoDrawPolygon(const Points: TPolygon; const AOpacity: Single; const ABrush: TStrokeBrush): Boolean;
begin
  // Let TCanvas build a path so that all contours use the same gradient.
  if GradientStroke(ABrush) <> nil then
    Exit(False);
  Result := FInner.DoDrawPolygon(Points, AOpacity, ABrush);
end;

function TVulkanCanvas.DoFillPolygon(const Points: TPolygon; const AOpacity: Single; const ABrush: TBrush): Boolean;
begin
  Result := FInner.DoFillPolygon(Points, AOpacity, ABrush);
end;

procedure TVulkanCanvas.DoDrawRect(const ARect: TRectF; const AOpacity: Single; const ABrush: TStrokeBrush);
begin
  if (ABrush.Dash = TStrokeDash.Solid) and (ABrush.Join = TStrokeJoin.Miter) and
    (ABrush.Thickness > 0) and DrawCoverage(ARect, PointF(1, 0), 0, ABrush.Thickness * 0.5,
    [], ABrush, AOpacity) then
    Exit;
  if GradientStroke(ABrush) <> nil then
  begin
    var Path := TPathData.Create;
    try
      Path.AddRectangle(ARect, 0, 0, []);
      DoDrawPath(Path, AOpacity, ABrush);
    finally
      Path.Free;
    end;
  end
  else
    FInner.DoDrawRect(ARect, AOpacity, ABrush);
end;

procedure TVulkanCanvas.DoDrawEllipse(const ARect: TRectF; const AOpacity: Single; const ABrush: TStrokeBrush);
begin
  if (ABrush.Dash = TStrokeDash.Solid) and (ABrush.Thickness > 0) and
    SameValue(ARect.Width, ARect.Height) and
    DrawCoverage(ARect, PointF(1, 0), ARect.Width * 0.5, ABrush.Thickness * 0.5, AllCorners, ABrush, AOpacity) then
    Exit;
  if GradientStroke(ABrush) <> nil then
  begin
    var Path := TPathData.Create;
    try
      Path.AddEllipse(ARect);
      DoDrawPath(Path, AOpacity, ABrush);
    finally
      Path.Free;
    end;
  end
  else
    FInner.DoDrawEllipse(ARect, AOpacity, ABrush);
end;

procedure TVulkanCanvas.DoFillRect(const ARect: TRectF; const AOpacity: Single; const ABrush: TBrush);
begin
  // TListViewBase.Paint disables blending even for a null style background.
  // Preserve the parent on window canvases. Bitmap fills and ClearRect keep
  // their source replacement semantics.
  if not Blending and (Parent <> nil) and (ABrush.Kind = TBrushKind.Solid) and
    (ABrush.Color = TAlphaColorRec.Null) then
    Exit;
  FInner.DoFillRect(ARect, AOpacity, ABrush);
end;

procedure TVulkanCanvas.DoFillEllipse(const ARect: TRectF; const AOpacity: Single; const ABrush: TBrush);
begin
  if SameValue(ARect.Width, ARect.Height) and
    DrawCoverage(ARect, PointF(1, 0), ARect.Width * 0.5, 0, AllCorners, ABrush, AOpacity) then
    Exit;
  FInner.DoFillEllipse(ARect, AOpacity, ABrush);
end;

class function TVulkanCanvas.GetAttribute(const Value: TCanvasAttribute): Integer;
begin
  Result := NativeClass.GetAttribute(Value);
end;

function TVulkanCanvas.PtInPath(const APoint: TPointF; const APath: TPathData): Boolean;
begin
  Result := FInner.PtInPath(APoint, APath);
end;

procedure TVulkanCanvas.DrawTexture(const Dst, Src: TRectF; const Color: TAlphaColor; const Texture: TTexture);
begin
  FInner.DrawTexture(Dst, Src, Color, Texture);
end;

function TVulkanCanvas.FillFan(const Points: TPolygon; const Bounds: TRectF; Opacity: Single; Brush: TBrush): Boolean;
var
  Vertices, UV: TCanvasHelper.TVertexArray;
  Colors: TCanvasHelper.TAlphaColorArray;
  Indices: TCanvasHelper.TIndexArray;
  Count, I, Direction: Integer;
  First, Prev, V: TPointF;
  Color: TAlphaColorRec;
  Alpha: Single;

  function Ordered(const A, B: TPointF): Boolean;
  var
    Cross: Double;
  begin
    Cross := Double(A.X) * B.Y - Double(A.Y) * B.X;
    if Cross = 0 then
      Exit(True);
    if Direction = 0 then
      Direction := Sign(Cross);
    Result := Cross * Direction > 0;
  end;

begin
  Result := False;
  if (Brush = nil) or not (Brush.Kind in [TBrushKind.Solid, TBrushKind.Gradient]) or
    (Helper.DrawingMode <> TDrawingMode.Normal) or AlignToPixels or not Blending then
    Exit;
  Count := Length(Points);
  while (Count > 0) and (Points[Count - 1] = PolygonPointBreak) do
    Dec(Count);
  if (Count > 1) and (Points[Count - 1] = Points[0]) then
    Dec(Count);
  if (Count < 3) or (Count > 4096) or Bounds.IsEmpty then
    Exit;
  // Keep the original FMX fan only if the rays from its anchor sweep
  // monotonically through at most half a turn. This excludes overlapping
  // triangles, holes and self-intersections, even in translucent paths.
  SetLength(Vertices, Count);
  Direction := 0;
  for I := 0 to Count - 1 do
  begin
    if (Points[I].X >= $FFFF) or (Points[I].Y >= $FFFF) then
      Exit;
    Vertices[I] := TransformPoint(Points[I]);
    if I = 0 then
      Continue;
    V := Vertices[I] - Vertices[0];
    if (V.X = 0) and (V.Y = 0) then
      Exit;
    if I = 1 then
      First := V
    else
    begin
      if not Ordered(First, V) or not Ordered(Prev, V) then
        Exit;
      if (Double(Prev.X) * V.Y = Double(Prev.Y) * V.X) and
        (Double(Prev.X) * V.X + Double(Prev.Y) * V.Y < 0) then
        Exit;
    end;
    Prev := V;
  end;
  if Direction = 0 then
    Exit;
  SetLength(Indices, (Count - 2) * 3);
  for I := 0 to Count - 3 do
  begin
    Indices[I * 3] := 0;
    Indices[I * 3 + 1] := I + 1;
    Indices[I * 3 + 2] := I + 2;
  end;
  if Brush.Kind = TBrushKind.Solid then
  begin
    if Opacity >= 1 then
      Color := TAlphaColorRec(PremultiplyAlpha(Brush.Color))
    else
    begin
      Color := TAlphaColorRec(Brush.Color);
      Alpha := Color.A / 255;
      Color.R := Round(Color.R * Opacity * Alpha);
      Color.G := Round(Color.G * Opacity * Alpha);
      Color.B := Round(Color.B * Opacity * Alpha);
      Color.A := Round(Color.A * Opacity);
    end;
    SetLength(Colors, Count);
    for I := 0 to Count - 1 do
      Colors[I] := TAlphaColor(Color);
    Helper.FillTriangles(Vertices, Colors, Indices, Count, Count - 2);
  end
  else
  begin
    SetLength(UV, Count);
    for I := 0 to Count - 1 do
      UV[I] := PointF((Points[I].X - Bounds.Left) / Bounds.Width,
          (Points[I].Y - Bounds.Top) / Bounds.Height);
    DrawGradient(Brush.Gradient, Opacity, Vertices, UV, Indices);
  end;
  Inc(VulkanDevice.Counters.DirectFans);
  Result := True;
end;

procedure TVulkanCanvas.DoFillPath(const APath: TPathData; const AOpacity: Single; const ABrush: TBrush);
var
  Points: TPolygon;
begin
  if (ABrush <> nil) and (ABrush.Kind in [TBrushKind.Solid, TBrushKind.Gradient]) then
  begin
    APath.FlattenToPolygon(Points, 1);
    if FillFan(Points, APath.GetBounds, AOpacity, ABrush) then
      Exit;
  end;
  FInner.DoFillPath(APath, AOpacity, ABrush);
end;

end.

