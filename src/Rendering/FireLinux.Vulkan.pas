{ FireLinux: native Vulkan TContext3D for FMX viewports and windows. MIT license. }
unit FireLinux.Vulkan;

interface

uses
  System.SysUtils, System.Types, System.UITypes, System.Math.Vectors,
  System.Generics.Collections, FMX.Types, FMX.Types3D, FMX.Graphics,
  FireLinux.VulkanApi, FireLinux.VulkanDevice, FireLinux.VulkanWSI,
  FireLinux.RasterFrame;

const
  VulkanTextureCount = 3;
  VulkanParameterCount = 16;

type
  TVulkanLight = record
    Opts, Pos, Dir, Color: TVector3D;
  end;

  TVulkanCanvasCoverage = record
    Box, Radii, Axis: TVector3D;
  end;

  TVulkanUniforms = record
    MVP, Model, NormalMatrix: TMatrix3D;
    Color, Diffuse, Specular, Ambient, Emission, Options, Eye, OpacityMod, Params: TVector3D;
    Lights: array[0..7] of TVulkanLight;
    // Keep the viewport ABI prefix intact. Each parameter slot is a std140 vec4.
    Parameters: array[0..VulkanParameterCount - 1] of TVector3D;
  end;

  TVulkanPipelineKey = record
    Vertex, Fragment: VkShaderModule;
    Flags, Samples, Topology: Cardinal;
    Stencil: VkStencilOpState;
  end;

  TVulkanDrawFrame = class
    Work: TVulkanSubmission;
    Readback: TVulkanBuffer;
    ReadbackArea: TRect;
    Pending: Boolean;
    Resources: TObjectList<TVulkanBuffer>;
    ImageRefs: TList<IInterface>;
    DescriptorPools: TList<VkDescriptorPool>;
    DescriptorSets: TList<VkDescriptorSet>;
    constructor Create;
    destructor Destroy; override;
    procedure Retire;
  end;

  TVulkanContext = class(TContext3D)
  private
    FWindowFrame: PRasterFrame;
    FWindowValid: Boolean;
    FWindowPixels: TVulkanBuffer;
    FRenderArea: TRect;
    FSwapchain: TVulkanSwapchain;
    FReadbackValid: Boolean;
    FCmd: VkCommandBuffer;
    FDeviceLocked: Boolean;
    FRenderPass: VkRenderPass;
    FFramebuffer: VkFramebuffer;
    FSamplers: array[0..3] of VkSampler;
    FSetLayout: VkDescriptorSetLayout;
    FPipelineLayout: VkPipelineLayout;
    FFrames: array[0..1] of TVulkanDrawFrame;
    FDraw: TVulkanDrawFrame;
    FSlot: Integer;
    FBoundPipeline: VkPipeline;
    FBoundScissor: TRect;
    FDrawIndex, FSetIndex: Integer;
    FQueuedVertices, FQueuedIndices: Integer;
    FBoundUniforms: Pointer;
    FBoundImages: array[0..VulkanTextureCount - 1] of TVulkanImage;
    FBoundSamplers: array[0..VulkanTextureCount - 1] of VkSampler;
    FPipelines: TDictionary<TVulkanPipelineKey, VkPipeline>;
    FTargetRef: IInterface;
    FTarget, FDepth, FMultisample: TVulkanImage;
    FWhite: TVulkanImage;
    FReadback: TVulkanBuffer;
    FUniforms: TVulkanUniforms;
    FCoverage: TVulkanCanvasCoverage;
    FTextures: array[0..VulkanTextureCount - 1] of TTexture;
    FParameterNames: TArray<string>;
    FStencil: VkStencilOpState;
    FVertexShader, FPixelShader: VkShaderModule;
    FPixelWidth, FPixelHeight, FSamples: Cardinal;
    FScissor: TRectF;
    function SameBindings: Boolean;
    procedure InitializeContext;
    procedure SyncBitmapTarget;
    procedure FlushBatch;
    procedure BeginPass;
    procedure ReadPixels;
    procedure ClearArea(const Area: TRect; const ATarget: TClearTargets; const AColor: TAlphaColor; const ADepth: Single; const AStencil: Cardinal);
    procedure RecordReadback(Cmd: VkCommandBuffer; var Buffer: TVulkanBuffer; const Area: TRect);
    procedure CopyWindow(Slot: TVulkanDrawFrame; Frame: PRasterFrame);
    function WriteParameter(const Name: string; const Data; Count: Integer): Boolean;
    function TextureSampler(const ATexture: TTexture): VkSampler;
    function Pipeline(Kind: TPrimitivesKind): VkPipeline;
    function DescriptorSet(UniformBuffer: TVulkanBuffer): VkDescriptorSet;
  protected
    constructor CreateFromTexture(const ATexture: TTexture; const AMultisample: TMultisample; const ADepthStencil: Boolean); override;
    constructor CreateFromWindow(const AParent: TWindowHandle; const AWidth, AHeight: Single; const AMultisample: TMultisample; const ADepthStencil: Boolean); override;
    procedure DoCreateBuffer; override;
    procedure DoFreeBuffer; override;
    procedure DoResize; override;
    procedure DoCopyToBits(const Bits: Pointer; const Pitch: Integer; const ARect: TRect); override;
    function DoBeginScene: Boolean; override;
    procedure DoEndScene; override;
    procedure DoClear(const ATarget: TClearTargets; const AColor: TAlphaColor; const ADepth: Single; const AStencil: Cardinal); override;
    procedure DoSetContextState(AState: TContextState); override;
    procedure DoSetStencilOp(const Fail, ZFail, ZPass: TStencilOp); override;
    procedure DoSetStencilFunc(const Func: TStencilFunc; Ref, Mask: Cardinal); override;
    procedure DoSetScissorRect(const ScissorRect: TRectF); override;
    procedure DoDrawPrimitivesBatch(const AKind: TPrimitivesKind; const Vertices, Indices: Pointer; const VertexDeclaration: TVertexDeclaration; const VertexSize, VertexCount, IndexSize, IndexCount: Integer); override;
    class function DoBitmapToTexture(const Bitmap: TBitmap): TTexture; override;
    class procedure DoInitializeTexture(const Texture: TTexture); override;
    class procedure DoFinalizeTexture(const Texture: TTexture); override;
    class procedure DoUpdateTexture(const Texture: TTexture; const Bits: Pointer; const Pitch: Integer); override;
    class procedure DoInitializeShader(const Shader: TContextShader); override;
    class procedure DoFinalizeShader(const Shader: TContextShader); override;
    procedure DoSetShaders(const VertexShader, PixelShader: TContextShader); override;
    procedure DoSetShaderVariable(const Name: string; const Data: array of TVector3D); overload; override;
    procedure DoSetShaderVariable(const Name: string; const Texture: TTexture); overload; override;
    procedure DoSetShaderVariable(const Name: string; const Matrix: TMatrix3D); overload; override;
    function GetIndexBufferSupport: TContext3D.TIndexBufferSupport; override;
  public
    destructor Destroy; override;
    class function Valid: Boolean; override;
    class function MaxTextureSize: Integer; override;
    class function TextureUnitCount: Integer; override;
    class function PixelFormat: TPixelFormat; override;
    class function Style: TContextStyles; override;
    // Append to a previously unused area of an atlas. Never overwrite texels
    // referenced by a draw in the current scene.
    class procedure UploadAtlasTile(const Texture: TTexture; Bits: Pointer; const Tile: TRect); static;
    // UI thread: a raster copy is still queued or waiting for the window's next poll.
    function WindowReadbackPending: Boolean;
    function ResolveWindow(Frame: PRasterFrame): Boolean;
    procedure PaintWindow(Frame: PRasterFrame; var Dirty: TRectF; CanvasForm: Boolean; const Paint: TProc);
    property PixelWidth: Cardinal read FPixelWidth;
    property PixelHeight: Cardinal read FPixelHeight;
    function CanvasPixelScale: TPointF;
    procedure ClearCanvasStencil(const Bounds: TRectF);
    property CanvasCoverage: TVulkanCanvasCoverage read FCoverage write FCoverage;
    property ActualSamples: Cardinal read FSamples;
  end;

// Select before creating any context, material or texture. Backend changes during
// rendering are intentionally unsupported: FMX texture/shader handles are global.
procedure RegisterVulkanContext;

procedure RegisterOpenGLContext;

procedure InstallDefault3D;
// Custom shaders use the descriptor/vertex ABI documented in shaders/viewport.*.

procedure RegisterVulkanShader(const Shader: TContextShader; const SPIRV: array of Cardinal); overload;

procedure RegisterVulkanShader(const Shader: TContextShader; const SPIRV: array of Cardinal; const ParameterNames: array of string); overload;

function VulkanRendererName: string;

implementation

uses
  System.Math, FMX.Materials, FMX.Canvas.GPU, FMX.Platform, FMX.Context.Linux,
  FireLinux.Log;

{$I FireLinux.VulkanShaders.inc}
{$I FireLinux.FilterShader.inc}
{$I FireLinux.TransitionShader.inc}
{$I FireLinux.CanvasShader.inc}

type
  TVulkanVertex = packed record
    Position, Normal: TPoint3D;
    Color: TVector3D;
    UV: TPointF;
  end;

  PVulkanVertex = ^TVulkanVertex;

  TVulkanContextService = class(TInterfacedObject, IFMXContextService)
    Backend: string;
    UsingGL: Boolean;
  public
    procedure RegisterContextClasses;
    procedure UnregisterContextClasses;
  end;

  TVulkanShaderEntry = record
    Handle: VkShaderModule;
    Names: TArray<string>;
  end;

  TVulkanFilterInfo = record
    Name, Parameters: string;
  end;

// Each module numbers its operations from 1. Parameters occupy vec4 slots.
const
  FirstTransition = 42;
  Filters: array[1..64] of TVulkanFilterInfo = (
    (Name: 'gaussianblurh.fps'; Parameters: 'Width'),
    (Name: 'gaussianblurv.fps'; Parameters: 'Width'),
    (Name: 'glowh.fps'; Parameters: 'Width'),
    (Name: 'glowv.fps'; Parameters: 'Width,FillColor'),
    (Name: 'innerglowh.fps'; Parameters: 'Width'),
    (Name: 'innerglowv.fps'; Parameters: 'Width,FillColor'),
    (Name: 'reflection.fps'; Parameters: 'Opacity,Length'),
    (Name: 'boxblur.fps'; Parameters: 'BlurAmount'),
    (Name: 'directionalblur.fps'; Parameters: 'Angle,BlurAmount'),
    (Name: 'radialblur.fps'; Parameters: 'Center,BlurAmount'),
    (Name: 'colorkeyalpha.fps'; Parameters: 'ColorKey,Tolerance'),
    (Name: 'invert.fps'; Parameters: ''),
    (Name: 'masktoalpha.fps'; Parameters: ''),
    (Name: 'monochrome.fps'; Parameters: ''),
    (Name: 'bloom.fps'; Parameters: 'BloomIntensity,BaseIntensity,BloomSaturation,BaseSaturation'),
    (Name: 'gloom.fps'; Parameters: 'GloomIntensity,BaseIntensity,GloomSaturation,BaseSaturation'),
    (Name: 'contrast.fps'; Parameters: 'Brightness,Contrast'),
    (Name: 'hueadjust.fps'; Parameters: 'Hue'),
    (Name: 'fill.fps'; Parameters: 'Color'),
    (Name: 'fillrgb.fps'; Parameters: 'Color'),
    (Name: 'sepia.fps'; Parameters: 'Amount'),
    (Name: 'normalblend.fps'; Parameters: ''),
    (Name: 'affine.fps'; Parameters: 'Matrix1,Matrix2'),
    (Name: 'projective.fps'; Parameters: 'Matrix1,Matrix2,Matrix3'),
    (Name: 'crop.fps'; Parameters: 'LeftTop,RightBottom'),
    (Name: 'bandedswirl.fps'; Parameters: 'Center,Bands,Strength,AspectRatio'),
    (Name: 'bands.fps'; Parameters: 'BandDensity,BandIntensity'),
    (Name: 'magnify.fps'; Parameters: 'Center,Radius,Magnification,AspectRatio'),
    (Name: 'pinch.fps'; Parameters: 'Center,Radius,Strength,AspectRatio'),
    (Name: 'ripple.fps'; Parameters: 'Center,Amplitude,Frequency,Phase,AspectRatio'),
    (Name: 'smoothmagnify.fps'; Parameters: 'Center,InnerRadius,OuterRadius,Magnification,AspectRatio'),
    (Name: 'swirl.fps'; Parameters: 'Center,SpiralStrength,AspectRatio'),
    (Name: 'wave.fps'; Parameters: 'Time,WaveSize'),
    (Name: 'wrap.fps'; Parameters: 'LeftStart,LeftControl1,LeftControl2,LeftEnd,RightStart,RightControl1,RightControl2,RightEnd'),
    (Name: 'emboss.fps'; Parameters: 'Amount,Width'),
    (Name: 'papersketch.fps'; Parameters: 'brushSize'),
    (Name: 'pencilstroke.fps'; Parameters: 'brushSize'),
    (Name: 'pixelate.fps'; Parameters: 'BlockCount'),
    (Name: 'sharpen.fps'; Parameters: 'Amount'),
    (Name: 'toon.fps'; Parameters: 'Levels'),
    (Name: 'tiler.fps'; Parameters: 'VerticalTileCount,HorizontalTileCount,HorizontalOffset,VerticalOffset'),
    // shaders/transition.frag
    (Name: 'bandedswirltransition.fps'; Parameters: 'Progress,Strength,Frequency,Center'),
    (Name: 'blindtransition.fps'; Parameters: 'Progress,NumberOfBlinds'),
    (Name: 'bloodtransition.fps'; Parameters: 'Progress,RandomSeed'),
    (Name: 'blurtransition.fps'; Parameters: 'Progress'),
    (Name: 'brighttransition.fps'; Parameters: 'Progress'),
    (Name: 'circletransition.fps'; Parameters: 'Progress,FuzzyAmount,CircleSize,Center'),
    (Name: 'crumpletransition.fps'; Parameters: 'Progress,RandomSeed'),
    (Name: 'dissolvetransition.fps'; Parameters: 'Progress,RandomSeed'),
    (Name: 'droptransition.fps'; Parameters: 'Progress,RandomSeed'),
    (Name: 'fadetransition.fps'; Parameters: 'Progress'),
    (Name: 'linetransition.fps'; Parameters: 'Progress,Origin,Normal,Offset,FuzzyAmount'),
    (Name: 'magnifytransition.fps'; Parameters: 'Progress,Center'),
    (Name: 'pixelatetransition.fps'; Parameters: 'Progress'),
    (Name: 'rippletransition.fps'; Parameters: 'Progress'),
    (Name: 'rotatecrumpletransition.fps'; Parameters: 'Progress,RandomSeed'),
    (Name: 'saturatetransition.fps'; Parameters: 'Progress'),
    (Name: 'shapetransition.fps'; Parameters: 'Progress,RandomSeed'),
    (Name: 'slidetransition.fps'; Parameters: 'Progress,SlideAmount'),
    (Name: 'swipeflattransition.fps'; Parameters: 'APoint,A1Point,BPoint,CPoint,LineAB,LineAB1,K,Len,MousePoint,CornerPoint,Deep'),
    (Name: 'swirltransition.fps'; Parameters: 'Progress,Strength'),
    (Name: 'watertransition.fps'; Parameters: 'Progress,RandomSeed'),
    (Name: 'wavetransition.fps'; Parameters: 'Progress'),
    (Name: 'wiggletransition.fps'; Parameters: 'Progress,RandomSeed'));

  // Operation in shaders/canvas.frag. Linear 2..4 and radial 5..7.
  CanvasPixels: array[0..7] of string = (
    'solid.fps', 'cnv_texture.fps',
    'gradient_linear2.fps', 'gradient_linear3.fps', 'gradient_linear4.fps',
    'gradient_radial2.fps', 'gradient_radial3.fps', 'gradient_radial4.fps');
  GradientParameters = 'StartPoint,StopPoint,RotationCenter,' +
    'Points[0].Pos,Points[0].Color,Points[1].Pos,Points[1].Color,' +
    'Points[2].Pos,Points[2].Color,Points[3].Pos,Points[3].Color';

var
  GCanvasModule: VkShaderModule;
  GCanvasPipelines: TDictionary<TVulkanPipelineKey, VkPipeline>;
  GGradientNames: TArray<string>;
  GFilterNames: array[Low(Filters)..High(Filters)] of TArray<string>;
  GVertexModule, GPixelModule, GFilterModule, GTransitionModule: VkShaderModule;
  GCustomShaders: TDictionary<string, TVulkanShaderEntry>;

function ShaderKey(const Shader: TContextShader): string;
begin
  Result := IntToStr(Ord(Shader.Kind)) + ':' + Shader.Name;
end;

function NewShader(const Code: array of Cardinal): VkShaderModule;
var
  Info: VkShaderModuleCreateInfo;
begin
  if (Length(Code) < 5) or (Code[0] <> $07230203) then
    raise EContext3DException.Create('Vulkan: invalid SPIR-V shader');
  Info := Default(VkShaderModuleCreateInfo);
  Info.sType := VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
  Info.codeSize := Length(Code) * SizeOf(Cardinal);
  Info.pCode := @Code[0];
  Result := 0;
  CheckVk(vkCreateShaderModule(VulkanDevice.Handle, @Info, nil, @Result), 'create shader module');
end;

procedure InitShaders;
begin
  if GVertexModule = 0 then
    GVertexModule := NewShader(ViewportVertSPV);
  if GPixelModule = 0 then
    GPixelModule := NewShader(ViewportFragSPV);
end;

function VulkanRendererName: string;
begin
  Result := string(PAnsiChar(@VulkanDevice.Properties.deviceName[0]));
end;

procedure TVulkanContextService.RegisterContextClasses;
begin
  if Backend <> 'opengl' then
  try
    // Probe lazily, before FMX allocates global texture and shader handles.
    var Name := VulkanRendererName;
    WlLog(TWlLogLevel.Debug, '3D backend: Vulkan, ' + Name);
    TContextManager.RegisterContext(TVulkanContext, True);
    Exit;
  except
    on E: Exception do
    begin
      if Backend = 'vulkan' then
        raise;
      WlLog(TWlLogLevel.Warning, E.Message + ', falling back to OpenGL');
    end;
  end;
  WlLog(TWlLogLevel.Debug, '3D backend: OpenGL');
  FMX.Context.Linux.RegisterContextClasses;
  UsingGL := True;
end;

procedure TVulkanContextService.UnregisterContextClasses;
begin
  if UsingGL then
    FMX.Context.Linux.UnregisterContextClasses;
  UsingGL := False;
end;

procedure SelectContext(const Backend: string);
var
  Service: TVulkanContextService;
begin
  TContextManager.UnInitialize;
  TPlatformServices.Current.RemovePlatformService(IFMXContextService);
  Service := TVulkanContextService.Create;
  Service.Backend := Backend;
  TPlatformServices.Current.AddPlatformService(IFMXContextService, Service);
end;

var
  DefaultInstalled: Boolean;

procedure InstallDefault3D;
begin
  // FMXLinux registers the stock service after FmuxInit, then queries
  // the primary screen scale to register the desktop device.
  if not DefaultInstalled and TPlatformServices.Current.SupportsPlatformService(IFMXContextService) then
  begin
    DefaultInstalled := True;
    SelectContext(GetEnvironmentVariable('FIRELINUX_3D_BACKEND').Trim.ToLower);
  end;
end;

procedure RegisterVulkanContext;
begin
  SelectContext('vulkan');
end;

procedure RegisterOpenGLContext;
begin
  SelectContext('opengl');
end;

procedure RegisterVulkanShader(const Shader: TContextShader; const SPIRV: array of Cardinal);
begin
  RegisterVulkanShader(Shader, SPIRV, []);
end;

procedure RegisterVulkanShader(const Shader: TContextShader; const SPIRV: array of Cardinal; const ParameterNames: array of string);
var
  Entry: TVulkanShaderEntry;
begin
  if (Shader = nil) or (Shader.Handle <> 0) then
    raise EContext3DException.Create('Vulkan: register SPIR-V before initializing the shader');
  if GCustomShaders = nil then
    GCustomShaders := TDictionary<string, TVulkanShaderEntry>.Create;
  if GCustomShaders.ContainsKey(ShaderKey(Shader)) then
    raise EContext3DException.Create('Vulkan: shader already registered');
  if (Length(ParameterNames) > VulkanParameterCount) or
    ((Length(ParameterNames) > 0) and (Shader.Kind <> TContextShaderKind.PixelShader)) then
    raise EContext3DException.Create('Vulkan: invalid pixel shader parameter layout');
  SetLength(Entry.Names, Length(ParameterNames));
  for var I := 0 to High(ParameterNames) do
  begin
    if ParameterNames[I] <> '' then
      for var J := 0 to I - 1 do
        if ParameterNames[J] = ParameterNames[I] then
          raise EContext3DException.Create('Vulkan: duplicate parameter ' + ParameterNames[I]);
    Entry.Names[I] := ParameterNames[I];
  end;
  Entry.Handle := NewShader(SPIRV);
  GCustomShaders.Add(ShaderKey(Shader), Entry);
end;

function TextureImage(const Texture: TTexture): TVulkanImage;
begin
  if Texture.Handle = 0 then
    Texture.Initialize;
  Result := TVulkanImage(Pointer(Texture.Handle));
end;

class function TVulkanContext.PixelFormat: TPixelFormat;
begin
  Result := TPixelFormat.BGRA;
end;

class function TVulkanContext.TextureUnitCount: Integer;
begin
  Result := VulkanTextureCount;
end;

class function TVulkanContext.Style: TContextStyles;
begin
  Result := [];
end;

class function TVulkanContext.Valid: Boolean;
begin
  Result := VulkanDevice.Handle <> 0;
end;

class function TVulkanContext.MaxTextureSize: Integer;
begin
  Result := VulkanDevice.Properties.limits.maxImageDimension2D;
end;

function TVulkanContext.GetIndexBufferSupport: TContext3D.TIndexBufferSupport;
begin
  Result := TIndexBufferSupport.Int32;
end;

constructor TVulkanContext.CreateFromWindow(const AParent: TWindowHandle; const AWidth, AHeight: Single; const AMultisample: TMultisample; const ADepthStencil: Boolean);
begin
  inherited;
  InitializeContext;
end;

constructor TVulkanContext.CreateFromTexture(const ATexture: TTexture; const AMultisample: TMultisample; const ADepthStencil: Boolean);
begin
  inherited;
  InitializeContext;
end;

constructor TVulkanDrawFrame.Create;
begin
  inherited;
  Resources := TObjectList<TVulkanBuffer>.Create(True);
  ImageRefs := TList<IInterface>.Create;
  DescriptorPools := TList<VkDescriptorPool>.Create;
  DescriptorSets := TList<VkDescriptorSet>.Create;
end;

procedure TVulkanDrawFrame.Retire;
begin
  VulkanDevice.Finish(Work);
  ImageRefs.Clear;
end;

destructor TVulkanDrawFrame.Destroy;
begin
  if Work.Fence <> 0 then
    Retire;
  if DescriptorPools <> nil then
    for var Pool in DescriptorPools do
      vkDestroyDescriptorPool(VulkanDevice.Handle, Pool, nil);
  Readback.Free;
  DescriptorPools.Free;
  DescriptorSets.Free;
  Resources.Free;
  ImageRefs.Free;
  inherited;
end;

var
  WhiteImage: TVulkanImage;
  WhiteRef: IInterface;

procedure TVulkanContext.InitializeContext;
var
  Info: VkDescriptorSetLayoutCreateInfo;
  Bindings: array[0..VulkanTextureCount] of VkDescriptorSetLayoutBinding;
  LayoutInfo: VkPipelineLayoutCreateInfo;
  WhitePixel: Cardinal;
begin
  FPipelines := TDictionary<TVulkanPipelineKey, VkPipeline>.Create;
  FUniforms := Default(TVulkanUniforms);
  FUniforms.MVP := TMatrix3D.Identity;
  FUniforms.Model := TMatrix3D.Identity;
  FUniforms.NormalMatrix := TMatrix3D.Identity;
  FUniforms.Color := Vector3D(1, 1, 1, 1);
  FUniforms.Diffuse := FUniforms.Color;
  FUniforms.OpacityMod := Vector3D(1, 0, 0, 0);
  FStencil.compareOp := VK_COMPARE_OP_ALWAYS;
  FStencil.compareMask := High(Cardinal);
  FStencil.writeMask := High(Cardinal);
  FillChar(Bindings, SizeOf(Bindings), 0);
  Bindings[0].binding := 0;
  Bindings[0].descriptorType := VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
  Bindings[0].descriptorCount := 1;
  Bindings[0].stageFlags := VK_SHADER_STAGE_VERTEX_BIT or VK_SHADER_STAGE_FRAGMENT_BIT;
  for var I := 1 to High(Bindings) do
  begin
    Bindings[I].binding := I;
    Bindings[I].descriptorType := VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
    Bindings[I].descriptorCount := 1;
    Bindings[I].stageFlags := VK_SHADER_STAGE_FRAGMENT_BIT;
  end;
  Info := Default(VkDescriptorSetLayoutCreateInfo);
  Info.sType := VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
  Info.bindingCount := Length(Bindings);
  Info.pBindings := @Bindings[0];
  CheckVk(vkCreateDescriptorSetLayout(VulkanDevice.Handle, @Info, nil, @FSetLayout), 'create descriptor layout');
  LayoutInfo := Default(VkPipelineLayoutCreateInfo);
  LayoutInfo.sType := VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
  LayoutInfo.setLayoutCount := 1;
  LayoutInfo.pSetLayouts := @FSetLayout;
  CheckVk(vkCreatePipelineLayout(VulkanDevice.Handle, @LayoutInfo, nil, @FPipelineLayout), 'create pipeline layout');
  InitShaders;
  FVertexShader := GVertexModule;
  FPixelShader := GPixelModule;
  TMonitor.Enter(VulkanDevice);
  try
    if WhiteImage = nil then
    begin
      FWhite := TVulkanImage.Create(1, 1, VK_FORMAT_B8G8R8A8_UNORM,
        VK_IMAGE_USAGE_TRANSFER_DST_BIT or VK_IMAGE_USAGE_SAMPLED_BIT, 1, VK_IMAGE_ASPECT_COLOR_BIT);
      WhiteRef := FWhite as IInterface;
      WhitePixel := $FFFFFFFF;
      FWhite.Upload(@WhitePixel, 4);
      WhiteImage := FWhite;
    end
    else
      FWhite := WhiteImage;
  finally
    TMonitor.Exit(VulkanDevice);
  end;
  CreateBuffer;
end;

destructor TVulkanContext.Destroy;
var
  Sampler: VkSampler;
begin
  FreeBuffer;
  if FSwapchain <> nil then
  begin
    TMonitor.Enter(VulkanDevice);
    try
      FreeAndNil(FSwapchain);
    finally
      TMonitor.Exit(VulkanDevice);
    end;
  end;
  for Sampler in FSamplers do
    if Sampler <> 0 then
      vkDestroySampler(VulkanDevice.Handle, Sampler, nil);
  if FPipelineLayout <> 0 then
    vkDestroyPipelineLayout(VulkanDevice.Handle, FPipelineLayout, nil);
  if FSetLayout <> 0 then
    vkDestroyDescriptorSetLayout(VulkanDevice.Handle, FSetLayout, nil);
  FreeAndNil(FPipelines);
  inherited;
end;

procedure TVulkanContext.DoCreateBuffer;
var
  Attachments: array[0..2] of VkAttachmentDescription;
  Views: array[0..2] of VkImageView;
  ColorRef, DepthRef, ResolveRef: VkAttachmentReference;
  Subpass: VkSubpassDescription;
  Info: VkRenderPassCreateInfo;
  FrameInfo: VkFramebufferCreateInfo;
  Dependencies: array[0..1] of VkSubpassDependency;
  Count, Requested: Cardinal;
begin
  DoFreeBuffer;
  if Texture <> nil then
  begin
    if (Texture.Width <= 0) or (Texture.Height <= 0) then
      Exit;
    FPixelWidth := Texture.Width;
    FPixelHeight := Texture.Height;
    FTarget := TextureImage(Texture);
  end
  else
  begin
    if FWindowFrame <> nil then
    begin
      FPixelWidth := FWindowFrame.Width;
      FPixelHeight := FWindowFrame.Height;
    end
    else
    begin
      FPixelWidth := Max(1, Round(Width * Scale));
      FPixelHeight := Max(1, Round(Height * Scale));
    end;
    FTarget := TVulkanImage.Create(FPixelWidth, FPixelHeight, VK_FORMAT_B8G8R8A8_UNORM,
      VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT or VK_IMAGE_USAGE_TRANSFER_SRC_BIT or VK_IMAGE_USAGE_SAMPLED_BIT,
      1, VK_IMAGE_ASPECT_COLOR_BIT);
  end;
  FTargetRef := FTarget as IInterface;
  case Multisample of
    TMultisample.TwoSamples:
      Requested := 2;
    TMultisample.FourSamples:
      Requested := 4;
  else
    Requested := 1;
  end;
  FSamples := VulkanDevice.SampleCount(Requested);
  FDepth := TVulkanImage.Create(FPixelWidth, FPixelHeight, VulkanDevice.DepthFormat,
    VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT, FSamples, VK_IMAGE_ASPECT_DEPTH_BIT or VK_IMAGE_ASPECT_STENCIL_BIT);
  FillChar(Attachments, SizeOf(Attachments), 0);
  Attachments[0].format := FTarget.Format;
  Attachments[0].samples := FSamples;
  Attachments[0].loadOp := VK_ATTACHMENT_LOAD_OP_LOAD;
  Attachments[0].storeOp := VK_ATTACHMENT_STORE_OP_STORE;
  Attachments[0].stencilLoadOp := VK_ATTACHMENT_LOAD_OP_DONT_CARE;
  Attachments[0].stencilStoreOp := VK_ATTACHMENT_STORE_OP_DONT_CARE;
  Attachments[0].initialLayout := VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
  Attachments[0].finalLayout := VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
  Attachments[1].format := FDepth.Format;
  Attachments[1].samples := FSamples;
  Attachments[1].loadOp := VK_ATTACHMENT_LOAD_OP_LOAD;
  Attachments[1].storeOp := VK_ATTACHMENT_STORE_OP_STORE;
  Attachments[1].stencilLoadOp := VK_ATTACHMENT_LOAD_OP_LOAD;
  Attachments[1].stencilStoreOp := VK_ATTACHMENT_STORE_OP_STORE;
  Attachments[1].initialLayout := VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
  Attachments[1].finalLayout := VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
  ColorRef.attachment := 0;
  ColorRef.layout := VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
  DepthRef.attachment := 1;
  DepthRef.layout := VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
  Subpass := Default(VkSubpassDescription);
  Subpass.pipelineBindPoint := VK_PIPELINE_BIND_POINT_GRAPHICS;
  Subpass.colorAttachmentCount := 1;
  Subpass.pColorAttachments := @ColorRef;
  Subpass.pDepthStencilAttachment := @DepthRef;
  Views[0] := FTarget.View;
  Views[1] := FDepth.View;
  Count := 2;
  if FSamples > 1 then
  begin
    FMultisample := TVulkanImage.Create(FPixelWidth, FPixelHeight, FTarget.Format,
      VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT, FSamples, VK_IMAGE_ASPECT_COLOR_BIT);
    Views[0] := FMultisample.View;
    Views[2] := FTarget.View;
    Attachments[2] := Attachments[0];
    Attachments[2].samples := 1;
    Attachments[2].loadOp := VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    ResolveRef.attachment := 2;
    ResolveRef.layout := VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    Subpass.pResolveAttachments := @ResolveRef;
    Count := 3;
  end;
  FillChar(Dependencies, SizeOf(Dependencies), 0);
  Dependencies[0].srcSubpass := VK_SUBPASS_EXTERNAL;
  Dependencies[0].dstSubpass := 0;
  Dependencies[0].srcStageMask := VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
  Dependencies[0].dstStageMask := VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT or
    VK_PIPELINE_STAGE_EARLY_FRAGMENT_TESTS_BIT or VK_PIPELINE_STAGE_LATE_FRAGMENT_TESTS_BIT;
  Dependencies[0].srcAccessMask := VK_ACCESS_MEMORY_WRITE_BIT;
  Dependencies[0].dstAccessMask := VK_ACCESS_COLOR_ATTACHMENT_READ_BIT or VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT
    or VK_ACCESS_DEPTH_STENCIL_ATTACHMENT_READ_BIT or VK_ACCESS_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT;
  Dependencies[1].srcSubpass := 0;
  Dependencies[1].dstSubpass := VK_SUBPASS_EXTERNAL;
  Dependencies[1].srcStageMask := Dependencies[0].dstStageMask;
  Dependencies[1].dstStageMask := VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
  Dependencies[1].srcAccessMask := VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT or VK_ACCESS_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT;
  Dependencies[1].dstAccessMask := VK_ACCESS_MEMORY_READ_BIT;
  Info := Default(VkRenderPassCreateInfo);
  Info.sType := VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO;
  Info.attachmentCount := Count;
  Info.pAttachments := @Attachments[0];
  Info.subpassCount := 1;
  Info.pSubpasses := @Subpass;
  Info.dependencyCount := 2;
  Info.pDependencies := @Dependencies[0];
  CheckVk(vkCreateRenderPass(VulkanDevice.Handle, @Info, nil, @FRenderPass), 'create render pass');
  FrameInfo := Default(VkFramebufferCreateInfo);
  FrameInfo.sType := VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO;
  FrameInfo.renderPass := FRenderPass;
  FrameInfo.attachmentCount := Count;
  FrameInfo.pAttachments := @Views[0];
  FrameInfo.width := FPixelWidth;
  FrameInfo.height := FPixelHeight;
  FrameInfo.layers := 1;
  CheckVk(vkCreateFramebuffer(VulkanDevice.Handle, @FrameInfo, nil, @FFramebuffer), 'create framebuffer');
  FReadbackValid := False;
  FWindowValid := False;
  FRenderArea := Rect(0, 0, FPixelWidth, FPixelHeight);
end;

procedure TVulkanContext.DoFreeBuffer;
var
  P: VkPipeline;
begin
  if FCmd <> 0 then
  begin
    vkFreeCommandBuffers(VulkanDevice.Handle, VulkanDevice.Pool, 1, @FCmd);
    FCmd := 0;
  end;
  if FDeviceLocked then
  begin
    FDeviceLocked := False;
    TMonitor.Exit(VulkanDevice);
  end;
  if (FFrames[0] <> nil) or (FFrames[1] <> nil) then
  begin
    TMonitor.Enter(VulkanDevice);
    try
      for var I := 0 to High(FFrames) do
        FreeAndNil(FFrames[I]);
      FDraw := nil;
    finally
      TMonitor.Exit(VulkanDevice);
    end;
  end;
  if FPipelines <> nil then
  begin
    for P in FPipelines.Values do
      vkDestroyPipeline(VulkanDevice.Handle, P, nil);
    FPipelines.Clear;
  end;
  if FFramebuffer <> 0 then
    vkDestroyFramebuffer(VulkanDevice.Handle, FFramebuffer, nil);
  if FRenderPass <> 0 then
    vkDestroyRenderPass(VulkanDevice.Handle, FRenderPass, nil);
  FFramebuffer := 0;
  FRenderPass := 0;
  FreeAndNil(FDepth);
  FreeAndNil(FMultisample);
  FreeAndNil(FReadback);
  FreeAndNil(FWindowPixels);
  FTarget := nil;
  FTargetRef := nil;
end;

procedure TVulkanContext.DoResize;
begin
  // TContext3D.SetSize calls CreateBuffer immediately after Resize.
end;

procedure TVulkanContext.CopyWindow(Slot: TVulkanDrawFrame; Frame: PRasterFrame);
begin
  Slot.Pending := False;
  if (Frame = nil) or (Frame.Bits = nil) or Frame.Drawn or
    (Frame.Width <> Integer(FPixelWidth)) or (Frame.Height <> Integer(FPixelHeight)) then
    Exit;
  // Presentation buffers rotate, so a dirty copy must be applied to a
  // retained image in submission order, never to an arbitrary old buffer.
  var Area := Slot.ReadbackArea;
  var Pitch := NativeInt(Frame.Width) * 4;
  if (Area.Width = Frame.Width) and (Area.Height = Frame.Height) then
  begin
    // Keep ownership of the completed full transfer instead of making
    // another CPU copy. The slot can recycle the previous backing buffer.
    var Previous := FWindowPixels;
    FWindowPixels := Slot.Readback;
    Slot.Readback := Previous;
  end
  else
  begin
    if FWindowPixels = nil then
    begin
      FWindowValid := False;
      Exit;
    end;
    for var Y := 0 to Area.Height - 1 do
      Move(PByte(NativeInt(Slot.Readback.Data) + NativeInt(Y) * Area.Width * 4)^,
        PByte(NativeInt(FWindowPixels.Data) + (Area.Top + Y) * Pitch + Area.Left * 4)^, Area.Width * 4);
  end;
  if Frame.Stride = Pitch then
    Move(FWindowPixels.Data^, Frame.Bits^, Pitch * Frame.Height)
  else
    for var Y := 0 to Frame.Height - 1 do
      Move(PByte(NativeInt(FWindowPixels.Data) + Y * Pitch)^,
        PByte(NativeInt(Frame.Bits) + NativeInt(Y) * Frame.Stride)^, Pitch);
  Frame.Drawn := True;
end;

function TVulkanContext.WindowReadbackPending: Boolean;
begin
  for var Slot in FFrames do
    if (Slot <> nil) and Slot.Pending then
      Exit(True);
  Result := False;
end;

function TVulkanContext.ResolveWindow(Frame: PRasterFrame): Boolean;
var
  Slot: TVulkanDrawFrame;
  Status: VkResult;
begin
  Result := False;
  if (Frame.Bits = nil) or (Frame.Width <> Integer(FPixelWidth)) or
    (Frame.Height <> Integer(FPixelHeight)) then
    Exit;
  // Resolve at most one frame, oldest first. The backend polls even after
  // animation stops, so a final frame needs no extra FMX paint callback.
  for var I := 0 to 1 do
  begin
    Slot := FFrames[(1 - FSlot + I) mod 2];
    if (Slot = nil) or not Slot.Pending then
      Continue;
    Result := True;
    if not Frame.Drawn then
    begin
      Status := vkWaitForFences(VulkanDevice.Handle, 1, @Slot.Work.Fence, VK_TRUE, 0);
      if Status <> VK_TIMEOUT then
      begin
        CheckVk(Status, 'poll raster transfer');
        CopyWindow(Slot, Frame);
      end;
    end;
    if Slot.Pending then
    begin
      Frame.Pending := True;
      Exit;
    end;
  end;
end;

procedure TVulkanContext.PaintWindow(Frame: PRasterFrame; var Dirty: TRectF; CanvasForm: Boolean; const Paint: TProc);
begin
  if FWindowFrame <> nil then
    Exit;
  FWindowFrame := Frame;
  try
    if (Frame.Width <> Integer(FPixelWidth)) or (Frame.Height <> Integer(FPixelHeight)) then
      CreateBuffer;
    if Frame.Bits = nil then
      FreeAndNil(FWindowPixels);
    if CanvasForm and (Frame.Scale > 0) then
    begin
      var S := Frame.Scale;
      var Full := Rect(0, 0, Frame.Width, Frame.Height);
      var Damage := TRect.Intersect(Full, Rect(Floor(Dirty.Left * S), Floor(Dirty.Top * S),
          Ceil(Dirty.Right * S), Ceil(Dirty.Bottom * S)));
      // FMX's clipping and the Vulkan render area must cover the same physical
      // pixels. New targets have no retained contents, even after a small invalidation.
      if not FWindowValid or Damage.IsEmpty or ((Frame.Bits <> nil) and (FWindowPixels = nil)) then
        Damage := Full;
      FRenderArea := Damage;
      Dirty := RectF(Damage.Left / S, Damage.Top / S, Damage.Right / S, Damage.Bottom / S);
      if Damage <> Full then
        Inc(VulkanDevice.Counters.PartialFrames);
      Inc(VulkanDevice.Counters.RenderPixels, UInt64(Damage.Width) * Cardinal(Damage.Height));
    end;
    FWindowValid := False;
    Paint();
    if Frame.Bits <> nil then
      ResolveWindow(Frame);
  finally
    FRenderArea := Rect(0, 0, FPixelWidth, FPixelHeight);
    FWindowFrame := nil;
  end;
end;

procedure TVulkanContext.BeginPass;
var
  Info: VkRenderPassBeginInfo;
begin
  FCmd := VulkanDevice.BeginCommands;
  FQueuedVertices := 0;
  FQueuedIndices := 0;
  FBoundPipeline := 0;
  FBoundUniforms := nil;
  FBoundScissor := TRect.Empty;
  FTarget.Barrier(FCmd, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL);
  FDepth.Barrier(FCmd, VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL);
  if FMultisample <> nil then
    FMultisample.Barrier(FCmd, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL);
  Info := Default(VkRenderPassBeginInfo);
  Info.sType := VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO;
  Info.renderPass := FRenderPass;
  Info.framebuffer := FFramebuffer;
  Info.renderArea.offset.x := FRenderArea.Left;
  Info.renderArea.offset.y := FRenderArea.Top;
  Info.renderArea.extent.width := FRenderArea.Width;
  Info.renderArea.extent.height := FRenderArea.Height;
  vkCmdBeginRenderPass(FCmd, @Info, VK_SUBPASS_CONTENTS_INLINE);
end;

procedure TVulkanContext.SyncBitmapTarget;
begin
  // A CPU write through TBitmap.Map can replace a GPU bitmap's texture
  // while its canvas survives. Rebind before drawing or reading it again.
  if (Texture <> nil) and (FCmd = 0) and (Pointer(Texture.Handle) <> Pointer(FTarget)) then
    CreateBuffer;
end;

function TVulkanContext.DoBeginScene: Boolean;
begin
  SyncBitmapTarget;
  Result := FFramebuffer <> 0;
  if not Result then
    Exit;
  TMonitor.Enter(VulkanDevice);
  FDeviceLocked := True;
  try
    // Retire only the slot about to be reused. The previous scene can
    // still execute while FMX prepares this one on the same graphics queue.
    FSlot := 1 - FSlot;
    if FFrames[FSlot] = nil then
      FFrames[FSlot] := TVulkanDrawFrame.Create;
    FDraw := FFrames[FSlot];
    FDraw.Retire;
    // Backpressure: preserve the oldest completed frame before its slot
    // is reused when FMX invalidates faster than raster output can drain.
    if FDraw.Pending then
      CopyWindow(FDraw, FWindowFrame);
    FDrawIndex := 0;
    FSetIndex := 0;
    BeginPass;
    Result := inherited DoBeginScene;
  except
    if FCmd <> 0 then
      vkFreeCommandBuffers(VulkanDevice.Handle, VulkanDevice.Pool, 1, @FCmd);
    FCmd := 0;
    FDeviceLocked := False;
    TMonitor.Exit(VulkanDevice);
    raise;
  end;
end;

procedure TVulkanContext.RecordReadback(Cmd: VkCommandBuffer; var Buffer: TVulkanBuffer; const Area: TRect);
var
  Region: VkBufferImageCopy;
  Barrier: VkBufferMemoryBarrier;
begin
  if Buffer = nil then
  begin
    Buffer := TVulkanBuffer.Create(UInt64(FPixelWidth) * FPixelHeight * 4, VK_BUFFER_USAGE_TRANSFER_DST_BIT);
    WlLog(TWlLogLevel.Debug, 'Vulkan: allocate readback %dx%d', [FPixelWidth, FPixelHeight]);
  end;
  FTarget.Barrier(Cmd, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL);
  Region := Default(VkBufferImageCopy);
  Region.imageSubresource.aspectMask := VK_IMAGE_ASPECT_COLOR_BIT;
  Region.imageSubresource.layerCount := 1;
  Region.imageOffset.x := Area.Left;
  Region.imageOffset.y := Area.Top;
  Region.imageExtent.width := Area.Width;
  Region.imageExtent.height := Area.Height;
  Region.imageExtent.depth := 1;
  vkCmdCopyImageToBuffer(Cmd, FTarget.Image, FTarget.Layout, Buffer.Buffer, 1, @Region);
  Barrier := Default(VkBufferMemoryBarrier);
  Barrier.sType := VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER;
  Barrier.srcAccessMask := VK_ACCESS_TRANSFER_WRITE_BIT;
  Barrier.dstAccessMask := VK_ACCESS_HOST_READ_BIT;
  Barrier.srcQueueFamilyIndex := VK_QUEUE_FAMILY_IGNORED;
  Barrier.dstQueueFamilyIndex := VK_QUEUE_FAMILY_IGNORED;
  Barrier.buffer := Buffer.Buffer;
  Barrier.size := UInt64(Area.Width) * Cardinal(Area.Height) * 4;
  vkCmdPipelineBarrier(Cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0,
    0, nil, 1, @Barrier, 0, nil);
end;

procedure TVulkanContext.ReadPixels;
var
  Cmd: VkCommandBuffer;
  Resume: Boolean;
begin
  Resume := FCmd <> 0;
  if not Resume and FReadbackValid then
    Exit;
  TMonitor.Enter(VulkanDevice);
  try
    // In-scene snapshots (e.g. form effects) resolve MSAA, then resume
    // with LOAD for color, depth and stencil.
    if Resume then
    begin
      FlushBatch;
      vkCmdEndRenderPass(FCmd);
    end
    else
      FCmd := VulkanDevice.BeginCommands;
    try
      RecordReadback(FCmd, FReadback, Rect(0, 0, FPixelWidth, FPixelHeight));
      FTarget.Barrier(FCmd, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
      Cmd := FCmd;
      FCmd := 0;
      VulkanDevice.Submit(Cmd);
      FReadbackValid := True;
    finally
      if FCmd <> 0 then
        vkFreeCommandBuffers(VulkanDevice.Handle, VulkanDevice.Pool, 1, @FCmd);
      FCmd := 0;
      if Resume then
        BeginPass;
    end;
  finally
    TMonitor.Exit(VulkanDevice);
  end;
end;

procedure TVulkanContext.DoEndScene;
var
  Cmd: VkCommandBuffer;
  Wait, Signal: UInt64;
  Frame: PRasterFrame;

  procedure DisableWSI(const Reason: string);
  begin
    FreeAndNil(FSwapchain);
    WlLog(TWlLogLevel.Warning, 'Vulkan WSI: ' + Reason + ', using raster output');
  end;

begin
  Frame := FWindowFrame;
  Wait := 0;
  Signal := 0;
  try
    FlushBatch;
    vkCmdEndRenderPass(FCmd);
    FReadbackValid := False;
    if (Frame <> nil) and (Frame.NativeWindow <> nil) then
    try
      if FSwapchain = nil then
        FSwapchain := TVulkanSwapchain.Create(Frame.NativeDisplay, Frame.NativeWindow);
      if FSwapchain.Acquire(FPixelWidth, FPixelHeight, FSlot) then
      begin
        Wait := FSwapchain.Available;
        Signal := FSwapchain.Ready;
        FTarget.Barrier(FCmd, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL);
        FSwapchain.Transfer(FCmd, FTarget.Image);
      end
      else
        Frame.Retry := True;
    except
      on E: Exception do
        DisableWSI(E.Message);
    end
    else if (Frame <> nil) and (Frame.Bits <> nil) then
    begin
      FDraw.ReadbackArea := FRenderArea;
      RecordReadback(FCmd, FDraw.Readback, FRenderArea);
    end;
    FTarget.Barrier(FCmd, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    Cmd := FCmd;
    FCmd := 0;
    VulkanDevice.Enqueue(Cmd, Wait, Signal, FDraw.Work);
    FWindowValid := Frame <> nil;
    if Wait <> 0 then
    try
      Frame.Drawn := FSwapchain.Present;
      Frame.Retry := not Frame.Drawn;
    except
      on E: Exception do
        DisableWSI(E.Message);
    end
    else if (Frame <> nil) and (Frame.Bits <> nil) then
    begin
      FDraw.Pending := True;
    end;
  finally
    if FCmd <> 0 then
      vkFreeCommandBuffers(VulkanDevice.Handle, VulkanDevice.Pool, 1, @FCmd);
    FCmd := 0;
    FDeviceLocked := False;
    TMonitor.Exit(VulkanDevice);
  end;
  inherited;
end;

procedure TVulkanContext.DoCopyToBits(const Bits: Pointer; const Pitch: Integer; const ARect: TRect);
var
  Y: Integer;
  R: TRect;
begin
  SyncBitmapTarget;
  if (Bits = nil) or (FTarget = nil) then
    Exit;
  R := TRect.Intersect(ARect, Rect(0, 0, FPixelWidth, FPixelHeight));
  if R.IsEmpty then
    Exit;
  if Abs(Pitch) < R.Right * 4 then
    raise EContext3DException.Create('Vulkan: readback pitch is too small');
  ReadPixels;
  if (R.Left = 0) and (R.Width = Integer(FPixelWidth)) and (Pitch = R.Width * 4) then
  begin
    Move(PByte(NativeUInt(FReadback.Data) + NativeUInt(R.Top) * Cardinal(Pitch))^,
      PByte(NativeInt(Bits) + NativeInt(R.Top) * Pitch)^, NativeInt(Pitch) * R.Height);
    Exit;
  end;
  for Y := 0 to R.Height - 1 do
    Move(PByte(NativeUInt(FReadback.Data) + (NativeUInt(R.Top + Y) * FPixelWidth + Cardinal(R.Left)) * 4)^,
      PByte(NativeInt(Bits) + NativeInt(R.Top + Y) * Pitch + NativeInt(R.Left) * 4)^, R.Width * 4);
end;

function TVulkanContext.CanvasPixelScale: TPointF;
begin
  // Match FMX's 2D screen projection, including rounding of fractional
  // window sizes and the extra texture scale applied to bitmap targets.
  if Texture <> nil then
  begin
    var S := Max(1.0, Texture.TextureScale);
    Result := PointF(S, S);
  end
  else
    Result := PointF(FPixelWidth / Max(Width, 1.0), FPixelHeight / Max(Height, 1.0));
end;

procedure TVulkanContext.ClearCanvasStencil(const Bounds: TRectF);
begin
  var S := CanvasPixelScale;
  var Area := TRect.Intersect(FRenderArea, Rect(Floor(Bounds.Left * S.X) - 1,
      Floor(Bounds.Top * S.Y) - 1, Ceil(Bounds.Right * S.X) + 1, Ceil(Bounds.Bottom * S.Y) + 1));
  if not Area.IsEmpty then
    ClearArea(Area, [TClearTarget.Stencil], 0, 1, 0);
end;

procedure TVulkanContext.DoClear(const ATarget: TClearTargets; const AColor: TAlphaColor; const ADepth: Single; const AStencil: Cardinal);
begin
  ClearArea(FRenderArea, ATarget, AColor, ADepth, AStencil);
end;

procedure TVulkanContext.ClearArea(const Area: TRect; const ATarget: TClearTargets; const AColor: TAlphaColor; const ADepth: Single; const AStencil: Cardinal);
var
  Attachments: array[0..1] of VkClearAttachment;
  R: VkClearRect;
  Count: Cardinal;
  C: TAlphaColorF;
begin
  if FCmd = 0 then
    Exit;
  FillChar(Attachments, SizeOf(Attachments), 0);
  Count := 0;
  if TClearTarget.Color in ATarget then
  begin
    C := TAlphaColorF.Create(AColor);
    Attachments[Count].aspectMask := VK_IMAGE_ASPECT_COLOR_BIT;
    Attachments[Count].clearValue.color.float32[0] := C.R * C.A;
    Attachments[Count].clearValue.color.float32[1] := C.G * C.A;
    Attachments[Count].clearValue.color.float32[2] := C.B * C.A;
    Attachments[Count].clearValue.color.float32[3] := C.A;
    Inc(Count);
  end;
  if (TClearTarget.Depth in ATarget) or (TClearTarget.Stencil in ATarget) then
  begin
    if TClearTarget.Depth in ATarget then
      Attachments[Count].aspectMask := VK_IMAGE_ASPECT_DEPTH_BIT;
    if TClearTarget.Stencil in ATarget then
      Attachments[Count].aspectMask := Attachments[Count].aspectMask or VK_IMAGE_ASPECT_STENCIL_BIT;
    Attachments[Count].clearValue.depthStencil.depth := ADepth;
    Attachments[Count].clearValue.depthStencil.stencil := AStencil;
    Inc(Count);
  end;
  R := Default(VkClearRect);
  R.rect.offset.x := Area.Left;
  R.rect.offset.y := Area.Top;
  R.rect.extent.width := Area.Width;
  R.rect.extent.height := Area.Height;
  R.layerCount := 1;
  if Count <> 0 then
  begin
    FlushBatch;
    vkCmdClearAttachments(FCmd, Count, @Attachments[0], 1, @R);
  end;
end;

procedure TVulkanContext.DoSetContextState(AState: TContextState);
begin
  // Pipeline() snapshots FMX's complete current state at each draw.
end;

procedure TVulkanContext.DoSetScissorRect(const ScissorRect: TRectF);
begin
  FScissor := ScissorRect;
end;

procedure TVulkanContext.DoSetStencilOp(const Fail, ZFail, ZPass: TStencilOp);
const
  Ops: array[TStencilOp] of Cardinal = (VK_STENCIL_OP_KEEP, VK_STENCIL_OP_ZERO,
    VK_STENCIL_OP_REPLACE, VK_STENCIL_OP_INCREMENT_AND_CLAMP, VK_STENCIL_OP_DECREMENT_AND_CLAMP, VK_STENCIL_OP_INVERT);
begin
  FStencil.failOp := Ops[Fail];
  FStencil.depthFailOp := Ops[ZFail];
  FStencil.passOp := Ops[ZPass];
end;

procedure TVulkanContext.DoSetStencilFunc(const Func: TStencilFunc; Ref, Mask: Cardinal);
const
  Ops: array[TStencilFunc] of Cardinal = (VK_COMPARE_OP_NEVER, VK_COMPARE_OP_LESS,
    VK_COMPARE_OP_LESS_OR_EQUAL, VK_COMPARE_OP_GREATER, VK_COMPARE_OP_GREATER_OR_EQUAL,
    VK_COMPARE_OP_EQUAL, VK_COMPARE_OP_NOT_EQUAL, VK_COMPARE_OP_ALWAYS);
begin
  FStencil.compareOp := Ops[Func];
  FStencil.reference := Ref;
  FStencil.compareMask := Mask;
end;

function TVulkanContext.Pipeline(Kind: TPrimitivesKind): VkPipeline;
var
  Info: VkGraphicsPipelineCreateInfo;
  Stages: array[0..1] of VkPipelineShaderStageCreateInfo;
  Binding: VkVertexInputBindingDescription;
  Attributes: array[0..3] of VkVertexInputAttributeDescription;
  VertexInfo: VkPipelineVertexInputStateCreateInfo;
  Assembly: VkPipelineInputAssemblyStateCreateInfo;
  ViewportInfo: VkPipelineViewportStateCreateInfo;
  Raster: VkPipelineRasterizationStateCreateInfo;
  MS: VkPipelineMultisampleStateCreateInfo;
  Depth: VkPipelineDepthStencilStateCreateInfo;
  Blend: VkPipelineColorBlendStateCreateInfo;
  ColorBlend: VkPipelineColorBlendAttachmentState;
  dynamic: VkPipelineDynamicStateCreateInfo;
  States: array[0..1] of Cardinal;
  Key: TVulkanPipelineKey;
  Cache: TDictionary<TVulkanPipelineKey, VkPipeline>;
  I: Integer;
begin
  // Only immutable pipeline state contributes to the key. Projection and
  // scissor changes are uniform data and dynamic state, respectively.
  Key := Default(TVulkanPipelineKey);
  Key.Vertex := FVertexShader;
  Key.Fragment := FPixelShader;
  Key.Topology := Ord(Kind);
  Key.Samples := FSamples;
  Key.Flags := Ord(CurrentStates[TContextState.csFrontFace]) or
    (Ord(CurrentStates[TContextState.csBackFace]) shl 1) or
    (Ord(CurrentStates[TContextState.csAlphaBlendOn]) shl 2) or
    (Ord(CurrentStates[TContextState.csColorWriteOff]) shl 3) or
    (Ord(DepthStencil and CurrentStates[TContextState.csZTestOn]) shl 4) or
    (Ord(DepthStencil and CurrentStates[TContextState.csZWriteOn]) shl 5);
  if DepthStencil and CurrentStates[TContextState.csStencilOn] then
  begin
    Key.Flags := Key.Flags or 64;
    Key.Stencil := FStencil;
  end;
  Cache := FPipelines;
  if (FPixelShader = GCanvasModule) and (FVertexShader = GVertexModule) then
  begin
    // All canvas contexts on this device use identical descriptor layouts,
    // BGRA8, the device depth format and the same subpass for each sample count.
    if GCanvasPipelines = nil then
      GCanvasPipelines := TDictionary<TVulkanPipelineKey, VkPipeline>.Create;
    Cache := GCanvasPipelines;
  end;
  if Cache.TryGetValue(Key, Result) then
    Exit;
  FillChar(Stages, SizeOf(Stages), 0);
  Stages[0].sType := VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
  Stages[0].stage := VK_SHADER_STAGE_VERTEX_BIT;
  Stages[0].Module := FVertexShader;
  Stages[0].pName := PAnsiChar('main');
  Stages[1].sType := VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
  Stages[1].stage := VK_SHADER_STAGE_FRAGMENT_BIT;
  Stages[1].Module := FPixelShader;
  Stages[1].pName := PAnsiChar('main');
  Binding := Default(VkVertexInputBindingDescription);
  Binding.stride := SizeOf(TVulkanVertex);
  Binding.inputRate := VK_VERTEX_INPUT_RATE_VERTEX;
  FillChar(Attributes, SizeOf(Attributes), 0);
  for I := 0 to 3 do
    Attributes[I].location := I;
  Attributes[0].format := VK_FORMAT_R32G32B32_SFLOAT;
  Attributes[0].offset := 0;
  Attributes[1].format := VK_FORMAT_R32G32B32_SFLOAT;
  Attributes[1].offset := 12;
  Attributes[2].format := VK_FORMAT_R32G32B32A32_SFLOAT;
  Attributes[2].offset := 24;
  Attributes[3].format := VK_FORMAT_R32G32_SFLOAT;
  Attributes[3].offset := 40;
  VertexInfo := Default(VkPipelineVertexInputStateCreateInfo);
  VertexInfo.sType := VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO;
  VertexInfo.vertexBindingDescriptionCount := 1;
  VertexInfo.pVertexBindingDescriptions := @Binding;
  VertexInfo.vertexAttributeDescriptionCount := 4;
  VertexInfo.pVertexAttributeDescriptions := @Attributes[0];
  Assembly := Default(VkPipelineInputAssemblyStateCreateInfo);
  Assembly.sType := VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO;
  case Kind of
    TPrimitivesKind.Points:
      Assembly.topology := VK_PRIMITIVE_TOPOLOGY_POINT_LIST;
    TPrimitivesKind.Lines:
      Assembly.topology := VK_PRIMITIVE_TOPOLOGY_LINE_LIST;
  else
    Assembly.topology := VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
  end;
  ViewportInfo := Default(VkPipelineViewportStateCreateInfo);
  ViewportInfo.sType := VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO;
  ViewportInfo.viewportCount := 1;
  ViewportInfo.scissorCount := 1;
  Raster := Default(VkPipelineRasterizationStateCreateInfo);
  Raster.sType := VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO;
  Raster.polygonMode := VK_POLYGON_MODE_FILL;
  Raster.lineWidth := 1;
  Raster.frontFace := VK_FRONT_FACE_CLOCKWISE;
  if CurrentStates[TContextState.csFrontFace] then
    Raster.cullMode := VK_CULL_MODE_BACK_BIT
  else if CurrentStates[TContextState.csBackFace] then
    Raster.cullMode := VK_CULL_MODE_FRONT_BIT;
  MS := Default(VkPipelineMultisampleStateCreateInfo);
  MS.sType := VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO;
  MS.rasterizationSamples := FSamples;
  Depth := Default(VkPipelineDepthStencilStateCreateInfo);
  Depth.sType := VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO;
  Depth.depthTestEnable := Ord(DepthStencil and CurrentStates[TContextState.csZTestOn]);
  Depth.depthWriteEnable := Ord(DepthStencil and CurrentStates[TContextState.csZWriteOn]);
  Depth.depthCompareOp := VK_COMPARE_OP_LESS_OR_EQUAL;
  Depth.stencilTestEnable := Ord(DepthStencil and CurrentStates[TContextState.csStencilOn]);
  Depth.front := FStencil;
  Depth.back := FStencil;
  ColorBlend := Default(VkPipelineColorBlendAttachmentState);
  ColorBlend.blendEnable := Ord(CurrentStates[TContextState.csAlphaBlendOn]);
  ColorBlend.srcColorBlendFactor := VK_BLEND_FACTOR_ONE;
  ColorBlend.dstColorBlendFactor := VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
  ColorBlend.colorBlendOp := VK_BLEND_OP_ADD;
  ColorBlend.srcAlphaBlendFactor := VK_BLEND_FACTOR_ONE;
  ColorBlend.dstAlphaBlendFactor := VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
  ColorBlend.alphaBlendOp := VK_BLEND_OP_ADD;
  if not CurrentStates[TContextState.csColorWriteOff] then
    ColorBlend.colorWriteMask := $F;
  Blend := Default(VkPipelineColorBlendStateCreateInfo);
  Blend.sType := VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO;
  Blend.attachmentCount := 1;
  Blend.pAttachments := @ColorBlend;
  States[0] := VK_DYNAMIC_STATE_VIEWPORT;
  States[1] := VK_DYNAMIC_STATE_SCISSOR;
  dynamic := Default(VkPipelineDynamicStateCreateInfo);
  dynamic.sType := VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO;
  dynamic.dynamicStateCount := 2;
  dynamic.pDynamicStates := @States[0];
  Info := Default(VkGraphicsPipelineCreateInfo);
  Info.sType := VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO;
  Info.stageCount := 2;
  Info.pStages := @Stages[0];
  Info.pVertexInputState := @VertexInfo;
  Info.pInputAssemblyState := @Assembly;
  Info.pViewportState := @ViewportInfo;
  Info.pRasterizationState := @Raster;
  Info.pMultisampleState := @MS;
  Info.pDepthStencilState := @Depth;
  Info.pColorBlendState := @Blend;
  Info.pDynamicState := @dynamic;
  Info.layout := FPipelineLayout;
  Info.renderPass := FRenderPass;
  Info.basePipelineIndex := -1;
  Result := 0;
  CheckVk(vkCreateGraphicsPipelines(VulkanDevice.Handle, 0, 1, @Info, nil, @Result), 'create graphics pipeline');
  Cache.Add(Key, Result);
end;

function TVulkanContext.TextureSampler(const ATexture: TTexture): VkSampler;
var
  Index: Integer;
  Info: VkSamplerCreateInfo;
begin
  if ATexture = nil then
    Exit(FWhite.Sampler);
  Index := Ord(ATexture.MinFilter) * 2 + Ord(ATexture.MagFilter);
  if FSamplers[Index] = 0 then
  begin
    Info := Default(VkSamplerCreateInfo);
    Info.sType := VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO;
    Info.minFilter := Ord(ATexture.MinFilter);
    Info.magFilter := Ord(ATexture.MagFilter);
    Info.mipmapMode := Ord(ATexture.MinFilter);
    Info.addressModeU := VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    Info.addressModeV := VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    Info.addressModeW := VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    Info.maxLod := 1000;
    CheckVk(vkCreateSampler(VulkanDevice.Handle, @Info, nil, @FSamplers[Index]), 'create texture sampler');
  end;
  Result := FSamplers[Index];
end;

function TVulkanContext.SameBindings: Boolean;
begin
  if (FBoundUniforms = nil) or not CompareMem(FBoundUniforms, @FUniforms, SizeOf(FUniforms)) then
    Exit(False);
  // Compare retained image identities. FMX can recycle a TTexture address
  // or replace the underlying VkImage after Map without changing the object.
  for var I := 0 to High(FTextures) do
  begin
    var Image := FWhite;
    if FTextures[I] <> nil then
      Image := TextureImage(FTextures[I]);
    if (Image <> FBoundImages[I]) or (TextureSampler(FTextures[I]) <> FBoundSamplers[I]) then
      Exit(False);
  end;
  Result := True;
end;

function TVulkanContext.DescriptorSet(UniformBuffer: TVulkanBuffer): VkDescriptorSet;
const
  BatchSize = 32;
var
  PoolInfo: VkDescriptorPoolCreateInfo;
  Sizes: array[0..1] of VkDescriptorPoolSize;
  Allocate: VkDescriptorSetAllocateInfo;
  Pool: VkDescriptorPool;
  Writes: array[0..VulkanTextureCount] of VkWriteDescriptorSet;
  BufferInfo: VkDescriptorBufferInfo;
  ImageInfo: array[0..VulkanTextureCount - 1] of VkDescriptorImageInfo;
  Image: TVulkanImage;
begin
  if FSetIndex < FDraw.DescriptorSets.Count then
    Result := FDraw.DescriptorSets[FSetIndex]
  else
  begin
    if FSetIndex div BatchSize >= FDraw.DescriptorPools.Count then
    begin
      FillChar(Sizes, SizeOf(Sizes), 0);
      Sizes[0].&type := VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
      Sizes[0].descriptorCount := BatchSize;
      Sizes[1].&type := VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
      Sizes[1].descriptorCount := BatchSize * VulkanTextureCount;
      PoolInfo := Default(VkDescriptorPoolCreateInfo);
      PoolInfo.sType := VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
      PoolInfo.maxSets := BatchSize;
      PoolInfo.poolSizeCount := 2;
      PoolInfo.pPoolSizes := @Sizes[0];
      Pool := 0;
      CheckVk(vkCreateDescriptorPool(VulkanDevice.Handle, @PoolInfo, nil, @Pool), 'create descriptor pool');
      FDraw.DescriptorPools.Add(Pool);
    end;
    Allocate := Default(VkDescriptorSetAllocateInfo);
    Allocate.sType := VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
    Allocate.descriptorPool := FDraw.DescriptorPools[FSetIndex div BatchSize];
    Allocate.descriptorSetCount := 1;
    Allocate.pSetLayouts := @FSetLayout;
    CheckVk(vkAllocateDescriptorSets(VulkanDevice.Handle, @Allocate, @Result), 'allocate descriptor set');
    FDraw.DescriptorSets.Add(Result);
  end;
  Inc(FSetIndex);
  BufferInfo := Default(VkDescriptorBufferInfo);
  BufferInfo.buffer := UniformBuffer.Buffer;
  BufferInfo.range := SizeOf(TVulkanUniforms);
  FillChar(Writes, SizeOf(Writes), 0);
  Writes[0].sType := VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
  Writes[0].dstSet := Result;
  Writes[0].dstBinding := 0;
  Writes[0].descriptorType := VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
  Writes[0].descriptorCount := 1;
  Writes[0].pBufferInfo := @BufferInfo;
  // Always overwrite all bindings, including unused slots on recycled sets.
  for var I := 0 to High(FTextures) do
  begin
    Image := FWhite;
    if FTextures[I] <> nil then
    begin
      Image := TextureImage(FTextures[I]);
      if Image = FTarget then
        raise EContext3DException.Create('Vulkan: cannot sample the active render target');
      if (Image = nil) or (Image.Layout <> VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL) then
        raise EContext3DException.Create('Vulkan: sampled texture has not been uploaded or rendered');
      FDraw.ImageRefs.Add(Image as IInterface);
    end;
    ImageInfo[I] := Default(VkDescriptorImageInfo);
    ImageInfo[I].Sampler := TextureSampler(FTextures[I]);
    FBoundImages[I] := Image;
    FBoundSamplers[I] := ImageInfo[I].Sampler;
    ImageInfo[I].imageView := Image.View;
    ImageInfo[I].imageLayout := VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    Writes[I + 1].sType := VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    Writes[I + 1].dstSet := Result;
    Writes[I + 1].dstBinding := I + 1;
    Writes[I + 1].descriptorType := VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER;
    Writes[I + 1].descriptorCount := 1;
    Writes[I + 1].pImageInfo := @ImageInfo[I];
  end;
  vkUpdateDescriptorSets(VulkanDevice.Handle, Length(Writes), @Writes[0], 0, nil);
end;

procedure TVulkanContext.FlushBatch;
begin
  if FQueuedIndices = 0 then
    Exit;
  vkCmdDrawIndexed(FCmd, FQueuedIndices, 1, 0, 0, 0);
  FQueuedVertices := 0;
  FQueuedIndices := 0;
end;

procedure TVulkanContext.DoDrawPrimitivesBatch(const AKind: TPrimitivesKind; const Vertices, Indices: Pointer; const VertexDeclaration: TVertexDeclaration; const VertexSize, VertexCount, IndexSize, IndexCount: Integer);
const
  BatchVertices = 128;
  BatchIndices = 384;
var
  Stream: TVulkanBuffer;
  IndexOffset, Required: UInt64;
  V: PVulkanVertex;
  Source, Attribute: Pointer;
  Element: TVertexElement;
  I: Integer;
  Offset: UInt64;
  SetHandle: VkDescriptorSet;
  Viewport: VkViewport;
  Scissor: VkRect2D;
  R: TRect;
  C: TAlphaColorF;
  IndexType: Cardinal;
begin
  if (VertexCount <= 0) or (IndexCount <= 0) then
    Exit;
  if FCmd = 0 then
    raise EContext3DException.Create('Vulkan: draw requires BeginScene');
  if not (IndexSize in [2, 4]) then
    raise EContext3DException.Create('Vulkan: unsupported index size');
  R := FRenderArea;
  if CurrentStates[TContextState.csScissorOn] then
  begin
    var PixelScale := Scale;
    if FWindowFrame <> nil then
      PixelScale := FWindowFrame.Scale;
    R := TRect.Intersect(R, Rect(Floor(FScissor.Left * PixelScale), Floor(FScissor.Top * PixelScale),
        Ceil(FScissor.Right * PixelScale), Ceil(FScissor.Bottom * PixelScale)));
  end;
  if R.IsEmpty then
    Exit;
  FUniforms.Params.Y := Ord(FTextures[0] <> nil);
  if (FPixelShader = GCanvasModule) and (GCanvasModule <> 0) then
  begin
    // Slots 0..10 belong to FMX gradient materials. Coverage participates
    // in the usual binding comparison so different shapes cannot batch.
    FUniforms.Params.Z := Ord(FCoverage.Box.Z > 0);
    FUniforms.Parameters[11] := FCoverage.Box;
    FUniforms.Parameters[12] := FCoverage.Radii;
    FUniforms.Parameters[13] := FCoverage.Axis;
  end;
  var NextPipeline := Pipeline(AKind);
  var Reuse := SameBindings;
  // Only consecutive canvas triangles may share a draw. Keep the existing
  // primitive order and flush before changing any recorded Vulkan state.
  var CanBatch := (FPixelShader = GCanvasModule) and (GCanvasModule <> 0) and
    (FVertexShader = GVertexModule) and (AKind = TPrimitivesKind.Triangles) and
    not CurrentStates[TContextState.csStencilOn] and (IndexSize = 2) and
    (IndexCount mod 3 = 0) and (VertexCount <= BatchVertices) and (IndexCount <= BatchIndices);
  var Append := CanBatch and (FQueuedIndices > 0) and Reuse and
    (FBoundPipeline = NextPipeline) and (R = FBoundScissor) and
    (FQueuedVertices + VertexCount <= BatchVertices) and (FQueuedIndices + IndexCount <= BatchIndices);
  if not Append then
    FlushBatch;

  // Reserve independent vertex and index ranges in a coherent, per-slot
  // allocation. Appending never moves data referenced by an earlier draw.
  Offset := SizeOf(TVulkanUniforms);
  if CanBatch then
  begin
    IndexOffset := Offset + BatchVertices * SizeOf(TVulkanVertex);
    Required := IndexOffset + BatchIndices * SizeOf(Word);
  end
  else
  begin
    IndexOffset := Offset + UInt64(VertexCount) * SizeOf(TVulkanVertex);
    Required := IndexOffset + UInt64(IndexCount) * Cardinal(IndexSize);
  end;
  if Append then
    Stream := FDraw.Resources[FDrawIndex - 1]
  else if (FDrawIndex >= FDraw.Resources.Count) or (FDraw.Resources[FDrawIndex].Size < Required) then
  begin
    Stream := TVulkanBuffer.Create(Required, VK_BUFFER_USAGE_VERTEX_BUFFER_BIT or
      VK_BUFFER_USAGE_INDEX_BUFFER_BIT or VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT);
    if FDrawIndex >= FDraw.Resources.Count then
      FDraw.Resources.Add(Stream)
    else
      FDraw.Resources[FDrawIndex] := Stream;
  end
  else
    Stream := FDraw.Resources[FDrawIndex];
  V := PVulkanVertex(NativeUInt(Stream.Data) + Offset + NativeUInt(FQueuedVertices) * SizeOf(TVulkanVertex));
  for I := 0 to VertexCount - 1 do
  begin
    V^ := Default(TVulkanVertex);
    V.Normal := Point3D(0, 0, -1);
    V.Color := Vector3D(1, 1, 1, 1);
    Source := PByte(NativeUInt(Vertices) + NativeUInt(I) * Cardinal(VertexSize));
    for Element in VertexDeclaration do
    begin
      Attribute := PByte(NativeUInt(Source) + Cardinal(Element.Offset));
      case Element.Format of
        TVertexFormat.Vertex:
          Move(Attribute^, V.Position, SizeOf(TPoint3D));
        TVertexFormat.Normal:
          Move(Attribute^, V.Normal, SizeOf(TPoint3D));
        TVertexFormat.TexCoord0:
          Move(Attribute^, V.UV, SizeOf(TPointF));
        TVertexFormat.Color0:
          begin
            C := TAlphaColorF.Create(PCardinal(Attribute)^);
            V.Color := Vector3D(C.R, C.G, C.B, C.A);
          end;
        TVertexFormat.ColorF0:
          Move(Attribute^, V.Color, SizeOf(TVector3D));
      end;
    end;
    Inc(V);
  end;
  if Append then
  begin
    for I := 0 to IndexCount - 1 do
      PWord(NativeUInt(Stream.Data) + IndexOffset + NativeUInt(FQueuedIndices + I) * 2)^ :=
        FQueuedVertices + PWord(NativeUInt(Indices) + NativeUInt(I) * 2)^;
    Inc(FQueuedVertices, VertexCount);
    Inc(FQueuedIndices, IndexCount);
    Inc(VulkanDevice.Counters.MergedDraws);
    Exit;
  end;
  Move(Indices^, PByte(NativeUInt(Stream.Data) + IndexOffset)^, NativeInt(IndexCount) * IndexSize);
  Inc(FDrawIndex);
  SetHandle := 0;
  if not Reuse then
  begin
    Move(FUniforms, Stream.Data^, SizeOf(FUniforms));
    SetHandle := DescriptorSet(Stream);
    FBoundUniforms := Stream.Data;
  end;
  var Dev := VulkanDevice;
  Inc(Dev.Counters.Draws);
  if CurrentStates[TContextState.csStencilOn] then
    Inc(Dev.Counters.StencilDraws);
  if FBoundPipeline <> NextPipeline then
  begin
    vkCmdBindPipeline(FCmd, VK_PIPELINE_BIND_POINT_GRAPHICS, NextPipeline);
    Inc(Dev.Counters.PipelineBinds);
    FBoundPipeline := NextPipeline;
  end;
  if FBoundScissor.IsEmpty then
  begin
    Viewport := Default(VkViewport);
    Viewport.width := FPixelWidth;
    Viewport.height := FPixelHeight;
    Viewport.maxDepth := 1;
    vkCmdSetViewport(FCmd, 0, 1, @Viewport);
  end;
  if FBoundScissor <> R then
  begin
    FBoundScissor := R;
    Scissor := Default(VkRect2D);
    Scissor.offset.x := R.Left;
    Scissor.offset.y := R.Top;
    Scissor.extent.width := R.Width;
    Scissor.extent.height := R.Height;
    vkCmdSetScissor(FCmd, 0, 1, @Scissor);
  end;
  vkCmdBindVertexBuffers(FCmd, 0, 1, @Stream.Buffer, @Offset);
  if IndexSize = 2 then
    IndexType := VK_INDEX_TYPE_UINT16
  else
    IndexType := VK_INDEX_TYPE_UINT32;
  vkCmdBindIndexBuffer(FCmd, Stream.Buffer, IndexOffset, IndexType);
  if SetHandle <> 0 then
    vkCmdBindDescriptorSets(FCmd, VK_PIPELINE_BIND_POINT_GRAPHICS, FPipelineLayout, 0, 1, @SetHandle, 0, nil);
  if CanBatch then
  begin
    FQueuedVertices := VertexCount;
    FQueuedIndices := IndexCount;
  end
  else
    vkCmdDrawIndexed(FCmd, IndexCount, 1, 0, 0, 0);
end;

class function TVulkanContext.DoBitmapToTexture(const Bitmap: TBitmap): TTexture;
begin
  // The GPU canvas owns both the sampled bitmap and its optional render target.
  // FMX filters borrow this texture and do not release it.
  if (Bitmap <> nil) and Bitmap.CanvasClass.InheritsFrom(TCustomCanvasGpu) then
  begin
    if Bitmap.IsEmpty then
      Exit(nil);
    Exit(TBitmapCtx(Bitmap.Handle).PaintingTexture);
  end;
  Result := inherited;
end;

class procedure TVulkanContext.DoInitializeTexture(const Texture: TTexture);
var
  Image: TVulkanImage;
  Levels, Dimension: Cardinal;
  Features: VkFormatProperties;
begin
  if Texture.Handle <> 0 then
    Exit;
  if Texture.PixelFormat <> TPixelFormat.BGRA then
    raise EContext3DException.Create('Vulkan: texture pixel format must be BGRA');
  if (Texture.Width <= 0) or (Texture.Height <= 0) then
    Exit;
  Levels := 1;
  if (TTextureStyle.MipMaps in Texture.Style) and not (TTextureStyle.RenderTarget in Texture.Style) then
  begin
    vkGetPhysicalDeviceFormatProperties(VulkanDevice.Physical, VK_FORMAT_B8G8R8A8_UNORM, @Features);
    if (Features.optimalTilingFeatures and (VK_FORMAT_FEATURE_BLIT_SRC_BIT or
      VK_FORMAT_FEATURE_BLIT_DST_BIT or VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT)) =
      (VK_FORMAT_FEATURE_BLIT_SRC_BIT or VK_FORMAT_FEATURE_BLIT_DST_BIT or VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT) then
    begin
      Dimension := Max(Texture.Width, Texture.Height);
      while Dimension > 1 do
      begin
        Inc(Levels);
        Dimension := Dimension shr 1;
      end;
    end;
  end;
  Image := TVulkanImage.Create(Texture.Width, Texture.Height, VK_FORMAT_B8G8R8A8_UNORM,
    VK_IMAGE_USAGE_TRANSFER_SRC_BIT or VK_IMAGE_USAGE_TRANSFER_DST_BIT or VK_IMAGE_USAGE_SAMPLED_BIT
    or VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT, 1, VK_IMAGE_ASPECT_COLOR_BIT, Levels);
  Image.Retain; // FMX's opaque texture handle owns one interface reference.
  ITextureAccess(Texture).Handle := TTextureHandle(Image);
end;

class procedure TVulkanContext.DoFinalizeTexture(const Texture: TTexture);
var
  Image: TVulkanImage;
begin
  if Texture.Handle = 0 then
    Exit;
  Image := TVulkanImage(Pointer(Texture.Handle));
  ITextureAccess(Texture).Handle := 0;
  Image.Release;
end;

class procedure TVulkanContext.DoUpdateTexture(const Texture: TTexture; const Bits: Pointer; const Pitch: Integer);
var
  Image: TVulkanImage;
begin
  if Bits = nil then
    Exit;
  // Replace instead of mutating an image referenced by earlier draws in a frame.
  // Per-draw interface references keep the previous image alive through its fence.
  if (Texture.Handle <> 0) and
    (TextureImage(Texture).Layout <> VK_IMAGE_LAYOUT_UNDEFINED) then
    DoFinalizeTexture(Texture);
  Image := TextureImage(Texture);
  Image.Upload(Bits, Pitch);
end;

class procedure TVulkanContext.UploadAtlasTile(const Texture: TTexture; Bits: Pointer; const Tile: TRect);
begin
  Inc(VulkanDevice.Counters.AtlasTiles);
  TextureImage(Texture).UploadRegion(Bits, Tile.Width * 4, Tile.Left, Tile.Top, Tile.Width, Tile.Height);
end;

function FilterIndex(const Name: string): Integer;
begin
  for Result := Low(Filters) to High(Filters) do
    if Filters[Result].Name = Name then
      Exit;
  Result := 0;
end;

function CanvasPixelIndex(const Name: string): Integer;
begin
  for Result := Low(CanvasPixels) to High(CanvasPixels) do
    if CanvasPixels[Result] = Name then
      Exit;
  Result := -1;
end;

function IsBuiltinShader(const Shader: TContextShader): Boolean;
var
  Name: string;
begin
  Name := Shader.Name.ToLower;
  if Shader.Kind = TContextShaderKind.VertexShader then
    // The viewport vertex module already transforms positions and passes
    // through the vertex colors and UVs used by all three canvas materials.
    Result := (Name = 'solid.fvs') or (Name = 'cnv_texture.fvs') or (Name = 'gradient.fvs') or
      (Name = 'filter.fvs') or (Name = 'color.fvs') or (Name = 'texture.fvs') or (Name = 'nolight.fvs') or
      (Name = 'gouraud1.fvs') or (Name = 'gouraud2.fvs') or (Name = 'gouraud4.fvs') or (Name = 'gouraud8.fvs')
  else
    Result := (CanvasPixelIndex(Name) >= 0) or (FilterIndex(Name) <> 0) or
      (Name = 'color.fps') or (Name = 'texture.fps') or (Name = 'texture_flip.fps') or
      (Name = 'gouraud.fps') or (Name = 'gouraud_flip.fps');
end;

class procedure TVulkanContext.DoInitializeShader(const Shader: TContextShader);
begin
  if not IsBuiltinShader(Shader) and ((GCustomShaders = nil) or not GCustomShaders.ContainsKey(ShaderKey(Shader))) then
    raise EContext3DException.CreateFmt('Vulkan: shader "%s" needs SPIR-V registered with RegisterVulkanShader', [Shader.Name]);
  Shader.Handle := 1;
end;

class procedure TVulkanContext.DoFinalizeShader(const Shader: TContextShader);
begin
  Shader.Handle := 0;
end;

procedure TVulkanContext.DoSetShaders(const VertexShader, PixelShader: TContextShader);
var
  Entry: TVulkanShaderEntry;
begin
  InitShaders;
  var PreviousModule := FPixelShader;
  var PreviousOperation := FUniforms.Params.X;
  FVertexShader := GVertexModule;
  FPixelShader := GPixelModule;
  FParameterNames := nil;
  if (VertexShader <> nil) and (GCustomShaders <> nil) and
    GCustomShaders.TryGetValue(ShaderKey(VertexShader), Entry) then
    FVertexShader := Entry.Handle;
  if PixelShader <> nil then
  begin
    var Name := PixelShader.Name.ToLower;
    var CanvasOp := CanvasPixelIndex(Name);
    var Index := 0;
    if CanvasOp < 0 then
      Index := FilterIndex(Name);
    if (GCustomShaders <> nil) and GCustomShaders.TryGetValue(ShaderKey(PixelShader), Entry) then
    begin
      FPixelShader := Entry.Handle;
      FParameterNames := Entry.Names;
    end
    else if CanvasOp >= 0 then
    begin
      if GCanvasModule = 0 then
        GCanvasModule := NewShader(CanvasFragSPV);
      FPixelShader := GCanvasModule;
      FUniforms.Params := Vector3D(CanvasOp, 0, 0, 0);
      if CanvasOp >= 2 then
      begin
        if GGradientNames = nil then
          GGradientNames := string(GradientParameters).Split([',']);
        FParameterNames := GGradientNames;
      end;
    end
    else if Index <> 0 then
    begin
      var Operation := Index;
      if Index >= FirstTransition then
      begin
        if GTransitionModule = 0 then
          GTransitionModule := NewShader(TransitionFragSPV);
        FPixelShader := GTransitionModule;
        Operation := Index - FirstTransition + 1;
      end
      else
      begin
        if GFilterModule = 0 then
          GFilterModule := NewShader(FilterFragSPV);
        FPixelShader := GFilterModule;
      end;
      if (GFilterNames[Index] = nil) and (Filters[Index].Parameters <> '') then
        GFilterNames[Index] := Filters[Index].Parameters.Split([',']);
      FParameterNames := GFilterNames[Index];
      // The FMX filter context can reuse a taller target for a smaller image.
      FUniforms.Params := Vector3D(Operation, 0, 0, FPixelHeight);
    end;
    if (FPixelShader <> GCanvasModule) and (FPixelShader <> GFilterModule) and
      (FPixelShader <> GTransitionModule) then
    begin
      if Name.StartsWith('color.') then
        FUniforms.Params.X := 0
      else if Name.StartsWith('texture') then
        FUniforms.Params.X := 1
      else
        FUniforms.Params.X := 2;
      FUniforms.Params.Z := Ord(Name.Contains('_flip'));
    end;
  end;
  // TSwipeFilter binds the same shader twice. Its first bind supplies the
  // fold geometry, and the inherited LoadShaders adds the public values.
  if (FPixelShader <> GTransitionModule) or (PreviousModule <> FPixelShader) or
    (PreviousOperation <> FUniforms.Params.X) then
    FillChar(FUniforms.Parameters, SizeOf(FUniforms.Parameters), 0);
  FillChar(FTextures, SizeOf(FTextures), 0);
  FillChar(FUniforms.Lights, SizeOf(FUniforms.Lights), 0);
end;

function TVulkanContext.WriteParameter(const Name: string; const Data; Count: Integer): Boolean;
begin
  // Empty slots following a name reserve space for arrays and matrix columns.
  for var I := 0 to High(FParameterNames) do
    if (Name <> '') and (FParameterNames[I] = Name) then
    begin
      var Limit := I + 1;
      while (Limit < Length(FParameterNames)) and (FParameterNames[Limit] = '') do
        Inc(Limit);
      if Count > Limit - I then
        raise EContext3DException.Create('Vulkan: parameter exceeds reserved slots: ' + Name);
      Move(Data, FUniforms.Parameters[I], Count * SizeOf(TVector3D));
      Exit(True);
    end;
  Result := False;
end;

procedure TVulkanContext.DoSetShaderVariable(const Name: string; const Matrix: TMatrix3D);
begin
  if WriteParameter(Name, Matrix, 4) then
    Exit;
  // Delphi matrices store row vectors; the same bytes form the transposed,
  // column-vector GLSL mat4. No extra CPU transpose is necessary.
  if Name = 'MVPMatrix' then
    FUniforms.MVP := Matrix
  else if Name = 'ModelView' then
    FUniforms.Model := Matrix
  else if Name = 'ModelViewIT' then
    FUniforms.NormalMatrix := Matrix
  else
    raise EContext3DException.Create('Vulkan: unknown matrix uniform ' + Name);
end;

procedure TVulkanContext.DoSetShaderVariable(const Name: string; const Texture: TTexture);
begin
  if (Name = 'texture0') or (Name = 'Input') then
    FTextures[0] := Texture
  else if (Name = 'texture1') or (Name = 'Target') or (Name = 'Original') then
    FTextures[1] := Texture
  else if (Name = 'texture2') or (Name = 'Second') or (Name = 'Back') then
    FTextures[2] := Texture
  else
    raise EContext3DException.Create('Vulkan: unknown texture uniform ' + Name);
end;

procedure TVulkanContext.DoSetShaderVariable(const Name: string; const Data: array of TVector3D);
var
  Value: TVector3D;
  Index, Closing: Integer;
  Field: string;
begin
  if Length(Data) = 0 then
    Exit;
  if WriteParameter(Name, Data[0], Length(Data)) then
    Exit;
  Value := Data[0];
  if Name = 'VulkanParams' then
    FUniforms.Params := Value
  else if Name = 'MaterialColor' then
    FUniforms.Color := Value
  else if Name = 'MaterialDiffuse' then
    FUniforms.Diffuse := Value
  else if Name = 'MaterialSpecular' then
    FUniforms.Specular := Value
  else if Name = 'MaterialAmbient' then
    FUniforms.Ambient := Value
  else if Name = 'MaterialEmission' then
    FUniforms.Emission := Value
  else if Name = 'MaterialOpts' then
    FUniforms.Options := Value
  else if Name = 'EyePos' then
    FUniforms.Eye := Value
  else if Name = 'Opacity' then
    FUniforms.OpacityMod.X := Value.X
  else if Name = 'Modulation' then
    FUniforms.OpacityMod.Y := Value.X
  else if Name.StartsWith('Lights[') then
  begin
    Closing := Name.IndexOf(']');
    Index := StrToIntDef(Name.Substring(7, Closing - 7), -1);
    if (Index < 0) or (Index > 7) then
      raise EContext3DException.Create('Vulkan: invalid light uniform ' + Name);
    Field := Name.Substring(Closing + 2);
    if Field = 'Opts' then
      FUniforms.Lights[Index].Opts := Value
    else if Field = 'Pos' then
      FUniforms.Lights[Index].Pos := Value
    else if Field = 'Dir' then
      FUniforms.Lights[Index].Dir := Value
    else if Field = 'Color' then
      FUniforms.Lights[Index].Color := Value
    else
      raise EContext3DException.Create('Vulkan: invalid light uniform ' + Name);
  end
  else
    raise EContext3DException.Create('Vulkan: unknown vector uniform ' + Name);
end;

procedure FreeShaders;
var
  Entry: TVulkanShaderEntry;
begin
  if GCanvasPipelines <> nil then
  begin
    for var Pipeline in GCanvasPipelines.Values do
      vkDestroyPipeline(VulkanDevice.Handle, Pipeline, nil);
    FreeAndNil(GCanvasPipelines);
  end;
  if GCustomShaders <> nil then
  begin
    for Entry in GCustomShaders.Values do
      vkDestroyShaderModule(VulkanDevice.Handle, Entry.Handle, nil);
    FreeAndNil(GCustomShaders);
  end;
  if GVertexModule <> 0 then
    vkDestroyShaderModule(VulkanDevice.Handle, GVertexModule, nil);
  if GCanvasModule <> 0 then
    vkDestroyShaderModule(VulkanDevice.Handle, GCanvasModule, nil);
  if GTransitionModule <> 0 then
    vkDestroyShaderModule(VulkanDevice.Handle, GTransitionModule, nil);
  if GFilterModule <> 0 then
    vkDestroyShaderModule(VulkanDevice.Handle, GFilterModule, nil);
  if GPixelModule <> 0 then
    vkDestroyShaderModule(VulkanDevice.Handle, GPixelModule, nil);
end;

initialization
  InstallDefault3D;

finalization
  WhiteRef := nil;
  FreeShaders;

end.

