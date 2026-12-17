{ FireLinux: Linux64 Vulkan WSI for FMX window contexts. MIT license. }
unit FireLinux.VulkanWSI;

interface

uses
  FireLinux.VulkanApi;

type
  TVulkanSwapchain = class
  private
    FSurface, FChain, FAvailable: UInt64;
    FAcquire: array[0..1] of UInt64;
    FReady: TArray<UInt64>;
    FImages: TArray<VkImage>;
    FWidth, FHeight, FIndex: Cardinal;
    FRecreate: Boolean;
    FPendingWidth, FPendingHeight, FSizeRetries: Cardinal;
    procedure ReleaseChain;
    function CreateChain(W, H: Cardinal): Boolean;
  public
    constructor Create(Display, Window: Pointer);
    destructor Destroy; override;
    function Acquire(W, H, Slot: Cardinal): Boolean;
    function Ready: UInt64;
    procedure Transfer(Cmd: VkCommandBuffer; Source: VkImage);
    function Present: Boolean;
    property Available: UInt64 read FAvailable;
  end;

function CreateWSIInstance(var Info: VkInstanceCreateInfo; out Instance: VkInstance): Boolean;

procedure CreateWSIDevice(Physical: VkPhysicalDevice; var Info: VkDeviceCreateInfo; out Device: VkDevice; var Enabled: Boolean);

implementation

uses
  System.SysUtils, System.Math, Posix.Dlfcn, FMUX.Api, FireLinux.Log,
  FireLinux.VulkanDevice;

type
  // Linux64: Xlib Window and wl_surface* are both one native word.
  TSurfaceInfo = record
    Kind: Cardinal;
    Next: Pointer;
    Flags: Cardinal;
    Display, Window: Pointer;
  end;

  TCapabilities = record
    MinCount, MaxCount: Cardinal;
    Current, MinSize, MaxSize: VkExtent2D;
    MaxLayers, Transforms, Transform, Alpha, Usage: Cardinal;
  end;

  TSurfaceFormat = record
    Format, Space: Cardinal;
  end;

  TChainInfo = record
    Kind: Cardinal;
    Next: Pointer;
    Flags: Cardinal;
    Surface: UInt64;
    Count, Format, Space: Cardinal;
    Extent: VkExtent2D;
    Layers, Usage, Sharing, FamilyCount: Cardinal;
    Families: Pointer;
    Transform, Alpha, Mode, Clipped: Cardinal;
    Old: UInt64;
  end;

  TPresentInfo = record
    Kind: Cardinal;
    Next: Pointer;
    WaitCount: Cardinal;
    Waits: Pointer;
    Count: Cardinal;
    Chains, Indices, Results: Pointer;
  end;

  TImageCopy = record
    Src: VkImageSubresourceLayers;
    SrcOffset: VkOffset3D;
    Dst: VkImageSubresourceLayers;
    DstOffset: VkOffset3D;
    Extent: VkExtent3D;
  end;

var
  GetProc: function(Instance: VkInstance; Name: PAnsiChar): Pointer; cdecl;
  CreateSurface: function(I: VkInstance; Info, Allocator, Surface: Pointer): VkResult; cdecl;
  DestroySurface: procedure(I: VkInstance; Surface: UInt64; Allocator: Pointer); cdecl;
  SurfaceSupport: function(P: VkPhysicalDevice; Family: Cardinal; Surface: UInt64; Supported: Pointer): VkResult; cdecl;
  Capabilities: function(P: VkPhysicalDevice; Surface: UInt64; Caps: Pointer): VkResult; cdecl;
  Formats: function(P: VkPhysicalDevice; Surface: UInt64; Count, Items: Pointer): VkResult; cdecl;
  NewChain: function(D: VkDevice; Info, Allocator, Chain: Pointer): VkResult; cdecl;
  DestroyChain: procedure(D: VkDevice; Chain: UInt64; Allocator: Pointer); cdecl;
  Images: function(D: VkDevice; Chain: UInt64; Count, Items: Pointer): VkResult; cdecl;
  NextImage: function(D: VkDevice; Chain, Timeout, Semaphore, Fence: UInt64; Index: Pointer): VkResult; cdecl;
  QueuePresent: function(Q: VkQueue; Info: Pointer): VkResult; cdecl;
  NewSemaphore: function(D: VkDevice; Info, Allocator, Semaphore: Pointer): VkResult; cdecl;
  DestroySemaphore: procedure(D: VkDevice; Semaphore: UInt64; Allocator: Pointer); cdecl;
  CopyImage: procedure(Cmd: VkCommandBuffer; Src: VkImage; SrcLayout: Cardinal; Dst: VkImage; DstLayout, Count: Cardinal; Regions: Pointer); cdecl;

function CreateWSIInstance(var Info: VkInstanceCreateInfo; out Instance: VkInstance): Boolean;
var
  Names: array[0..1] of PAnsiChar;
  Code: VkResult;
  Lib: NativeUInt;
begin
  Result := False;
  Names[0] := 'VK_KHR_surface';
  if IsWayland() then
    Names[1] := 'VK_KHR_wayland_surface'
  else
    Names[1] := 'VK_KHR_xlib_surface';
  Info.enabledExtensionCount := 2;
  Info.ppEnabledExtensionNames := @Names[0];
  Code := vkCreateInstance(@Info, nil, @Instance);
  Info.enabledExtensionCount := 0;
  Info.ppEnabledExtensionNames := nil;
  if Code = VK_ERROR_EXTENSION_NOT_PRESENT then
  begin
    CheckVk(vkCreateInstance(@Info, nil, @Instance), 'create offscreen instance');
    Exit;
  end;
  CheckVk(Code, 'create instance');
  // The generated core binding keeps the same Vulkan loader resident.
  Lib := dlopen('libvulkan.so.1', RTLD_NOW or RTLD_LOCAL);
  if Lib = 0 then
    Exit;
  @GetProc := dlsym(Lib, 'vkGetInstanceProcAddr');
  dlclose(Lib);
  if not Assigned(GetProc) then
    Exit;
  if IsWayland() then
    @CreateSurface := GetProc(Instance, 'vkCreateWaylandSurfaceKHR')
  else
    @CreateSurface := GetProc(Instance, 'vkCreateXlibSurfaceKHR');
  @DestroySurface := GetProc(Instance, 'vkDestroySurfaceKHR');
  @SurfaceSupport := GetProc(Instance, 'vkGetPhysicalDeviceSurfaceSupportKHR');
  @Capabilities := GetProc(Instance, 'vkGetPhysicalDeviceSurfaceCapabilitiesKHR');
  @Formats := GetProc(Instance, 'vkGetPhysicalDeviceSurfaceFormatsKHR');
  @NewChain := GetProc(Instance, 'vkCreateSwapchainKHR');
  @DestroyChain := GetProc(Instance, 'vkDestroySwapchainKHR');
  @Images := GetProc(Instance, 'vkGetSwapchainImagesKHR');
  @NextImage := GetProc(Instance, 'vkAcquireNextImageKHR');
  @QueuePresent := GetProc(Instance, 'vkQueuePresentKHR');
  @NewSemaphore := GetProc(Instance, 'vkCreateSemaphore');
  @DestroySemaphore := GetProc(Instance, 'vkDestroySemaphore');
  @CopyImage := GetProc(Instance, 'vkCmdCopyImage');
  Result := Assigned(CreateSurface) and Assigned(DestroySurface) and Assigned(SurfaceSupport) and
    Assigned(Capabilities) and Assigned(Formats) and Assigned(NewChain) and Assigned(DestroyChain) and
    Assigned(Images) and Assigned(NextImage) and Assigned(QueuePresent) and Assigned(NewSemaphore) and
    Assigned(DestroySemaphore) and Assigned(CopyImage);
end;

procedure CreateWSIDevice(Physical: VkPhysicalDevice; var Info: VkDeviceCreateInfo; out Device: VkDevice; var Enabled: Boolean);
var
  Extension: PAnsiChar;
  Code: VkResult;
begin
  if Enabled then
  begin
    Extension := 'VK_KHR_swapchain';
    Info.enabledExtensionCount := 1;
    Info.ppEnabledExtensionNames := @Extension;
  end;
  Code := vkCreateDevice(Physical, @Info, nil, @Device);
  Info.enabledExtensionCount := 0;
  Info.ppEnabledExtensionNames := nil;
  if Enabled and (Code = VK_ERROR_EXTENSION_NOT_PRESENT) then
  begin
    Enabled := False;
    Code := vkCreateDevice(Physical, @Info, nil, @Device);
  end;
  CheckVk(Code, 'create logical device');
end;

constructor TVulkanSwapchain.Create(Display, Window: Pointer);
var
  D: TVulkanDevice;
  Info: TSurfaceInfo;
  Supported: Cardinal;
begin
  inherited Create;
  D := VulkanDevice;
  if not D.WSI then
    raise Exception.Create('Vulkan surface extensions unavailable');
  Info := Default(TSurfaceInfo);
  if IsWayland() then
    Info.Kind := VK_STRUCTURE_TYPE_WAYLAND_SURFACE_CREATE_INFO_KHR
  else
    Info.Kind := VK_STRUCTURE_TYPE_XLIB_SURFACE_CREATE_INFO_KHR;
  Info.Display := Display;
  Info.Window := Window;
  CheckVk(CreateSurface(D.Instance, @Info, nil, @FSurface), 'create window surface');
  CheckVk(SurfaceSupport(D.Physical, D.QueueFamily, FSurface, @Supported), 'query presentation support');
  if Supported = 0 then
    raise Exception.Create('Vulkan graphics queue cannot present on this display');
  Info := Default(TSurfaceInfo);
  Info.Kind := VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO;
  for var I := 0 to High(FAcquire) do
    CheckVk(NewSemaphore(D.Handle, @Info, nil, @FAcquire[I]), 'create acquire semaphore');
end;

procedure TVulkanSwapchain.ReleaseChain;
begin
  if FChain <> 0 then
  begin
    vkDeviceWaitIdle(VulkanDevice.Handle);
    DestroyChain(VulkanDevice.Handle, FChain, nil);
    FChain := 0;
    FImages := nil;
    for var S in FReady do
      if S <> 0 then
        DestroySemaphore(VulkanDevice.Handle, S, nil);
    FReady := nil;
  end;
end;

destructor TVulkanSwapchain.Destroy;
begin
  ReleaseChain;
  for var S in FAcquire do
    if S <> 0 then
      DestroySemaphore(VulkanDevice.Handle, S, nil);
  if FSurface <> 0 then
    DestroySurface(VulkanDevice.Instance, FSurface, nil);
  inherited;
end;

function TVulkanSwapchain.CreateChain(W, H: Cardinal): Boolean;
var
  D: TVulkanDevice;
  Caps: TCapabilities;
  Info: TChainInfo;
  Choices: TArray<TSurfaceFormat>;
  Choice: TSurfaceFormat;
  Count: Cardinal;
begin
  Result := False;
  D := VulkanDevice;
  CheckVk(Capabilities(D.Physical, FSurface, @Caps), 'query surface capabilities');
  if (Caps.Usage and VK_IMAGE_USAGE_TRANSFER_DST_BIT) = 0 then
    raise Exception.Create('Vulkan surface does not support transfer destinations');
  if ((Caps.Current.width <> High(Cardinal)) and ((Caps.Current.width <> W) or (Caps.Current.height <> H))) or
    (W < Caps.MinSize.width) or (W > Caps.MaxSize.width) or (H < Caps.MinSize.height) or (H > Caps.MaxSize.height) then
  begin
    // Allow ConfigureNotify to catch up with X11. A permanently unsupported
    // extent must eventually use the raster path instead of repainting forever.
    if (FPendingWidth <> W) or (FPendingHeight <> H) then
    begin
      FPendingWidth := W;
      FPendingHeight := H;
      FSizeRetries := 0;
    end;
    Inc(FSizeRetries);
    if FSizeRetries > 4 then
      raise Exception.CreateFmt('Vulkan surface cannot accept %dx%d', [W, H]);
    Exit;
  end;
  FSizeRetries := 0;
  Count := 0;
  CheckVk(Formats(D.Physical, FSurface, @Count, nil), 'count surface formats');
  SetLength(Choices, Count);
  if Count > 0 then
    CheckVk(Formats(D.Physical, FSurface, @Count, @Choices[0]), 'query surface formats');
  Info := Default(TChainInfo);
  Info.Kind := VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR;
  Info.Surface := FSurface;
  for Choice in Choices do
    if (Choice.Space = 0) and (Choice.Format in [VK_FORMAT_UNDEFINED, VK_FORMAT_B8G8R8A8_UNORM, VK_FORMAT_B8G8R8A8_SRGB]) then
    begin
      Info.Format := Choice.Format;
      if Info.Format = VK_FORMAT_UNDEFINED then
        Info.Format := VK_FORMAT_B8G8R8A8_UNORM;
      if Info.Format = VK_FORMAT_B8G8R8A8_UNORM then
        Break;
    end;
  if Info.Format = VK_FORMAT_UNDEFINED then
    raise Exception.Create('Vulkan surface has no compatible BGRA format');
  Info.Count := Max(Cardinal(3), Caps.MinCount);
  if Caps.MaxCount > 0 then
    Info.Count := Min(Info.Count, Caps.MaxCount);
  Info.Extent.width := W;
  Info.Extent.height := H;
  Info.Layers := 1;
  Info.Usage := VK_IMAGE_USAGE_TRANSFER_DST_BIT;
  Info.Transform := Caps.Transform;
  Info.Alpha := Caps.Alpha and (not Caps.Alpha + 1);
  Info.Mode := VK_PRESENT_MODE_FIFO_KHR;
  Info.Clipped := VK_TRUE;
  ReleaseChain;
  CheckVk(NewChain(D.Handle, @Info, nil, @FChain), 'create swapchain');
  CheckVk(Images(D.Handle, FChain, @Count, nil), 'count swapchain images');
  if Count = 0 then
    raise Exception.Create('Vulkan swapchain has no images');
  SetLength(FImages, Count);
  CheckVk(Images(D.Handle, FChain, @Count, @FImages[0]), 'get swapchain images');
  // The presentation engine may still be waiting after the graphics fence.
  // Reuse a present semaphore only after reacquiring that swapchain image.
  SetLength(FReady, Count);
  var Sem := Default(TSurfaceInfo);
  Sem.Kind := VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO;
  for var I := 0 to High(FReady) do
    CheckVk(NewSemaphore(D.Handle, @Sem, nil, @FReady[I]), 'create present semaphore');
  FWidth := W;
  FHeight := H;
  FRecreate := False;
  WlLog(TWlLogLevel.Debug, 'Vulkan WSI: %dx%d, %d images, FIFO', [W, H, Count]);
  Result := True;
end;

function TVulkanSwapchain.Ready: UInt64;
begin
  Result := FReady[FIndex];
end;

function TVulkanSwapchain.Acquire(W, H, Slot: Cardinal): Boolean;
var
  Code: VkResult;
begin
  Result := False;
  if (FChain = 0) or FRecreate or (FWidth <> W) or (FHeight <> H) then
    if not CreateChain(W, H) then
      Exit;
  FAvailable := FAcquire[Slot];
  Code := NextImage(VulkanDevice.Handle, FChain, 16000000, FAvailable, 0, @FIndex);
  if (Code = VK_TIMEOUT) or (Code = VK_NOT_READY) then
    Exit;
  FRecreate := (Code = VK_ERROR_OUT_OF_DATE_KHR) or (Code = VK_SUBOPTIMAL_KHR);
  if Code = VK_ERROR_OUT_OF_DATE_KHR then
    Exit;
  if Code <> VK_SUBOPTIMAL_KHR then
    CheckVk(Code, 'acquire image');
  Result := True;
end;

procedure TVulkanSwapchain.Transfer(Cmd: VkCommandBuffer; Source: VkImage);
var
  B: VkImageMemoryBarrier;
  R: TImageCopy;
begin
  B := Default(VkImageMemoryBarrier);
  B.sType := VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
  B.srcQueueFamilyIndex := VK_QUEUE_FAMILY_IGNORED;
  B.dstQueueFamilyIndex := VK_QUEUE_FAMILY_IGNORED;
  B.image := FImages[FIndex];
  B.subresourceRange.aspectMask := VK_IMAGE_ASPECT_COLOR_BIT;
  B.subresourceRange.levelCount := 1;
  B.subresourceRange.layerCount := 1;
  B.newLayout := VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
  B.dstAccessMask := VK_ACCESS_TRANSFER_WRITE_BIT;
  vkCmdPipelineBarrier(Cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
    0, nil, 0, nil, 1, @B);
  R := Default(TImageCopy);
  R.Src.aspectMask := VK_IMAGE_ASPECT_COLOR_BIT;
  R.Src.layerCount := 1;
  R.Dst := R.Src;
  R.Extent.width := FWidth;
  R.Extent.height := FHeight;
  R.Extent.depth := 1;
  CopyImage(Cmd, Source, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, B.image, B.newLayout, 1, @R);
  B.oldLayout := B.newLayout;
  B.newLayout := VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
  B.srcAccessMask := VK_ACCESS_TRANSFER_WRITE_BIT;
  B.dstAccessMask := 0;
  vkCmdPipelineBarrier(Cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0,
    0, nil, 0, nil, 1, @B);
end;

function TVulkanSwapchain.Present: Boolean;
var
  Info: TPresentInfo;
  Code: VkResult;
begin
  Info := Default(TPresentInfo);
  Info.Kind := VK_STRUCTURE_TYPE_PRESENT_INFO_KHR;
  Info.Count := 1;
  Info.WaitCount := 1;
  Info.Waits := @FReady[FIndex];
  Info.Chains := @FChain;
  Info.Indices := @FIndex;
  Code := QueuePresent(VulkanDevice.Queue, @Info);
  if (Code = VK_SUBOPTIMAL_KHR) or (Code = VK_ERROR_OUT_OF_DATE_KHR) then
    FRecreate := True
  else
    CheckVk(Code, 'present');
  Result := Code <> VK_ERROR_OUT_OF_DATE_KHR;
end;

end.

