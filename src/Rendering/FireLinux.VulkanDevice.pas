{ FireLinux: Vulkan 1.0 graphics device and resources. MIT license. }
unit FireLinux.VulkanDevice;

interface

uses
  System.SysUtils, System.Generics.Collections, FireLinux.VulkanApi;

type
  TVulkanDevice = class;

  TVulkanBuffer = class
  public
    Buffer: VkBuffer;
    Memory: VkDeviceMemory;
    Data: Pointer;
    Size: UInt64;
    constructor Create(ASize: UInt64; Usage: Cardinal);
    destructor Destroy; override;
  end;

  TVulkanImage = class(TInterfacedObject)
  public
    Image: VkImage;
    Memory: VkDeviceMemory;
    View: VkImageView;
    Sampler: VkSampler;
    Width, Height, Format, Samples, Aspect, Layout, Levels: Cardinal;
    constructor Create(AWidth, AHeight, AFormat, Usage, ASamples, AAspect: Cardinal; ALevels: Cardinal = 1);
    destructor Destroy; override;
    procedure Retain;
    procedure Release;
    procedure BarrierRange(Cmd: VkCommandBuffer; OldLayout, NewLayout, BaseLevel, LevelCount: Cardinal);
    procedure Barrier(Cmd: VkCommandBuffer; NewLayout: Cardinal);
    procedure Upload(Bits: Pointer; Pitch: Integer);
    procedure UploadRegion(Bits: Pointer; Pitch, X, Y, W, H: Integer);
  end;

  // A transfer command buffer is submitted before the scene which consumes
  // its images. The submission owns all staging memory until its fence signals.
  TVulkanTransfers = class
    Cmd: VkCommandBuffer;
    Buffers: TObjectList<TVulkanBuffer>;
    Images: TList<IInterface>;
    Used, Allocated: UInt64;
    constructor Create;
    destructor Destroy; override;
    function Reserve(Size: UInt64; out Offset: UInt64): TVulkanBuffer;
  end;

  TVulkanSubmission = record
    Fence: VkFence;
    Cmd: VkCommandBuffer;
    Transfers: TVulkanTransfers;
  end;

  TVulkanCounters = record
    Submissions, Synchronous, Uploads, UploadBytes, AtlasTiles, Draws, PipelineBinds: UInt64;
    DirectFans, StencilDraws, PartialFrames, RenderPixels, MergedDraws, AnalyticShapes: UInt64;
  end;

  TVulkanDevice = class
  private
    FMemory: VkPhysicalDeviceMemoryProperties;
    FTransfers: TVulkanTransfers;
    function MemoryType(Bits, Flags: Cardinal): Cardinal;
  public
    Counters: TVulkanCounters;
    Instance: VkInstance;
    Physical: VkPhysicalDevice;
    Handle: VkDevice;
    Queue: VkQueue;
    QueueFamily: Cardinal;
    Pool: VkCommandPool;
    Properties: VkPhysicalDeviceProperties;
    DepthFormat: Cardinal;
    WSI: Boolean;
    constructor Create;
    destructor Destroy; override;
    function BeginCommands: VkCommandBuffer;
    procedure Enqueue(Cmd: VkCommandBuffer; Wait, Signal: UInt64; var Work: TVulkanSubmission);
    procedure Finish(var Work: TVulkanSubmission);
    procedure Submit(Cmd: VkCommandBuffer);
    function SampleCount(Requested: Cardinal): Cardinal;
  end;

function VulkanDevice: TVulkanDevice;

procedure CheckVk(ResultCode: VkResult; const Operation: string);

implementation

uses
  System.Math, FireLinux.VulkanWSI;

var
  GDevice: TVulkanDevice;
  GDeviceLock: TObject;

procedure CheckVk(ResultCode: VkResult; const Operation: string);
begin
  if ResultCode <> VK_SUCCESS then
    raise Exception.CreateFmt('Vulkan: %s failed (%d)', [Operation, ResultCode]);
end;

function VulkanDevice: TVulkanDevice;
begin
  TMonitor.Enter(GDeviceLock);
  try
    if GDevice = nil then
      GDevice := TVulkanDevice.Create;
    Result := GDevice;
  finally
    TMonitor.Exit(GDeviceLock);
  end;
end;

constructor TVulkanDevice.Create;
var
  App: VkApplicationInfo;
  Info: VkInstanceCreateInfo;
  DeviceInfo: VkDeviceCreateInfo;
  QueueInfo: VkDeviceQueueCreateInfo;
  PoolInfo: VkCommandPoolCreateInfo;
  Devices: TArray<VkPhysicalDevice>;
  Families: TArray<VkQueueFamilyProperties>;
  Count, FamilyCount, I, J: Cardinal;
  Candidate: VkPhysicalDevice;
  Priority: Single;
  Fmt: VkFormatProperties;
  Layer: PAnsiChar;
  Layers: array[0..0] of PAnsiChar;
begin
  inherited;
  LoadVulkan;
  App := Default(VkApplicationInfo);
  App.sType := VK_STRUCTURE_TYPE_APPLICATION_INFO;
  App.pApplicationName := PAnsiChar('FireLinux');
  App.apiVersion := $00400000; // Vulkan 1.0, WSI is optional.
  Info := Default(VkInstanceCreateInfo);
  Info.sType := VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
  Info.pApplicationInfo := @App;
  if GetEnvironmentVariable('FIRELINUX_VULKAN_VALIDATION') = '1' then
  begin
    Layer := 'VK_LAYER_KHRONOS_validation';
    Layers[0] := Layer;
    Info.enabledLayerCount := 1;
    Info.ppEnabledLayerNames := @Layers[0];
  end;
  WSI := CreateWSIInstance(Info, Instance);
  Count := 0;
  CheckVk(vkEnumeratePhysicalDevices(Instance, @Count, nil), 'enumerate devices');
  if Count = 0 then
    raise Exception.Create('Vulkan: no physical device');
  SetLength(Devices, Count);
  CheckVk(vkEnumeratePhysicalDevices(Instance, @Count, @Devices[0]), 'enumerate devices');
  // Prefer a hardware adapter, retain CPU Vulkan implementations for headless testing.
  for I := 0 to Count - 1 do
  begin
    vkGetPhysicalDeviceProperties(Devices[I], @Properties);
    FamilyCount := 0;
    vkGetPhysicalDeviceQueueFamilyProperties(Devices[I], @FamilyCount, nil);
    SetLength(Families, FamilyCount);
    if FamilyCount = 0 then
      Continue;
    vkGetPhysicalDeviceQueueFamilyProperties(Devices[I], @FamilyCount, @Families[0]);
    Candidate := 0;
    for J := 0 to FamilyCount - 1 do
      if (Families[J].queueCount > 0) and ((Families[J].queueFlags and VK_QUEUE_GRAPHICS_BIT) <> 0) then
      begin
        Candidate := Devices[I];
        QueueFamily := J;
        Break;
      end;
    if Candidate <> 0 then
      Physical := Candidate;
    if (Candidate <> 0) and (Properties.deviceType <> VK_PHYSICAL_DEVICE_TYPE_CPU) then
      Break;
  end;
  if Physical = 0 then
    raise Exception.Create('Vulkan: no graphics queue');
  vkGetPhysicalDeviceProperties(Physical, @Properties);
  vkGetPhysicalDeviceMemoryProperties(Physical, @FMemory);
  vkGetPhysicalDeviceFormatProperties(Physical, VK_FORMAT_D24_UNORM_S8_UINT, @Fmt);
  DepthFormat := VK_FORMAT_D24_UNORM_S8_UINT;
  if (Fmt.optimalTilingFeatures and VK_FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT) = 0 then
  begin
    DepthFormat := VK_FORMAT_D32_SFLOAT_S8_UINT;
    vkGetPhysicalDeviceFormatProperties(Physical, DepthFormat, @Fmt);
    if (Fmt.optimalTilingFeatures and VK_FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT) = 0 then
      raise Exception.Create('Vulkan: no depth/stencil format');
  end;
  QueueInfo := Default(VkDeviceQueueCreateInfo);
  QueueInfo.sType := VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
  QueueInfo.queueFamilyIndex := QueueFamily;
  QueueInfo.queueCount := 1;
  Priority := 1;
  QueueInfo.pQueuePriorities := @Priority;
  DeviceInfo := Default(VkDeviceCreateInfo);
  DeviceInfo.sType := VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
  DeviceInfo.queueCreateInfoCount := 1;
  DeviceInfo.pQueueCreateInfos := @QueueInfo;
  CreateWSIDevice(Physical, DeviceInfo, Handle, WSI);
  vkGetDeviceQueue(Handle, QueueFamily, 0, @Queue);
  PoolInfo := Default(VkCommandPoolCreateInfo);
  PoolInfo.sType := VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
  PoolInfo.flags := VK_COMMAND_POOL_CREATE_TRANSIENT_BIT;
  PoolInfo.queueFamilyIndex := QueueFamily;
  CheckVk(vkCreateCommandPool(Handle, @PoolInfo, nil, @Pool), 'create command pool');
end;

destructor TVulkanDevice.Destroy;
begin
  if Handle <> 0 then
  begin
    vkDeviceWaitIdle(Handle);
    FreeAndNil(FTransfers);
    if Pool <> 0 then
      vkDestroyCommandPool(Handle, Pool, nil);
    vkDestroyDevice(Handle, nil);
  end;
  if Instance <> 0 then
    vkDestroyInstance(Instance, nil);
  inherited;
end;

function TVulkanDevice.MemoryType(Bits, Flags: Cardinal): Cardinal;
var
  I: Cardinal;
begin
  for I := 0 to FMemory.memoryTypeCount - 1 do
    if ((Bits and (Cardinal(1) shl I)) <> 0) and
      ((FMemory.memoryTypes[I].propertyFlags and Flags) = Flags) then
      Exit(I);
  raise Exception.Create('Vulkan: no compatible memory type');
end;

function TVulkanDevice.BeginCommands: VkCommandBuffer;
var
  Allocate: VkCommandBufferAllocateInfo;
  BeginInfo: VkCommandBufferBeginInfo;
begin
  Allocate := Default(VkCommandBufferAllocateInfo);
  Allocate.sType := VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
  Allocate.commandPool := Pool;
  Allocate.level := VK_COMMAND_BUFFER_LEVEL_PRIMARY;
  Allocate.commandBufferCount := 1;
  CheckVk(vkAllocateCommandBuffers(Handle, @Allocate, @Result), 'allocate commands');
  BeginInfo := Default(VkCommandBufferBeginInfo);
  BeginInfo.sType := VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
  BeginInfo.flags := VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
  try
    CheckVk(vkBeginCommandBuffer(Result, @BeginInfo), 'begin commands');
  except
    vkFreeCommandBuffers(Handle, Pool, 1, @Result);
    raise;
  end;
end;

constructor TVulkanTransfers.Create;
begin
  inherited;
  Images := TList<IInterface>.Create;
  Buffers := TObjectList<TVulkanBuffer>.Create(True);
  Cmd := VulkanDevice.BeginCommands;
end;

destructor TVulkanTransfers.Destroy;
begin
  if Cmd <> 0 then
    vkFreeCommandBuffers(GDevice.Handle, GDevice.Pool, 1, @Cmd);
  Images.Free;
  Buffers.Free;
  inherited;
end;

function TVulkanTransfers.Reserve(Size: UInt64; out Offset: UInt64): TVulkanBuffer;
begin
  if (Buffers.Count = 0) or (Used + Size > Buffers.Last.Size) then
  begin
    Result := TVulkanBuffer.Create(Max(UInt64(65536), Size), VK_BUFFER_USAGE_TRANSFER_SRC_BIT);
    Buffers.Add(Result);
    Inc(Allocated, Result.Size);
    Used := 0;
  end
  else
    Result := Buffers.Last;
  Offset := Used;
  Inc(Used, Size);
end;

procedure TVulkanDevice.Finish(var Work: TVulkanSubmission);
begin
  if Work.Fence = 0 then
    Exit;
  CheckVk(vkWaitForFences(Handle, 1, @Work.Fence, VK_TRUE, High(UInt64)), 'wait for commands');
  vkDestroyFence(Handle, Work.Fence, nil);
  Work.Fence := 0;
  vkFreeCommandBuffers(Handle, Pool, 1, @Work.Cmd);
  Work.Cmd := 0;
  FreeAndNil(Work.Transfers);
end;

procedure TVulkanDevice.Enqueue(Cmd: VkCommandBuffer; Wait, Signal: UInt64; var Work: TVulkanSubmission);
var
  Stage: Cardinal;
  Info: VkSubmitInfo;
  FenceInfo: VkFenceCreateInfo;
  Fence: VkFence;
  Commands: array[0..1] of VkCommandBuffer;
begin
  Assert(Work.Fence = 0);
  Fence := 0;
  try
    CheckVk(vkEndCommandBuffer(Cmd), 'end commands');
    FenceInfo := Default(VkFenceCreateInfo);
    FenceInfo.sType := VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
    CheckVk(vkCreateFence(Handle, @FenceInfo, nil, @Fence), 'create fence');
    Info := Default(VkSubmitInfo);
    Info.sType := VK_STRUCTURE_TYPE_SUBMIT_INFO;
    if Wait <> 0 then
    begin
      Stage := VK_PIPELINE_STAGE_TRANSFER_BIT;
      Info.waitSemaphoreCount := 1;
      Info.pWaitSemaphores := @Wait;
      Info.pWaitDstStageMask := @Stage;
    end;
    if Signal <> 0 then
    begin
      Info.signalSemaphoreCount := 1;
      Info.pSignalSemaphores := @Signal;
    end;
    if FTransfers <> nil then
    begin
      CheckVk(vkEndCommandBuffer(FTransfers.Cmd), 'end uploads');
      Commands[0] := FTransfers.Cmd;
      Inc(Info.commandBufferCount);
    end;
    Commands[Info.commandBufferCount] := Cmd;
    Inc(Info.commandBufferCount);
    Info.pCommandBuffers := @Commands[0];
    CheckVk(vkQueueSubmit(Queue, 1, @Info, Fence), 'submit commands');
    Inc(Counters.Submissions);
    Work.Fence := Fence;
    Work.Cmd := Cmd;
    Work.Transfers := FTransfers;
    FTransfers := nil;
  except
    if Fence <> 0 then
      vkDestroyFence(Handle, Fence, nil);
    vkFreeCommandBuffers(Handle, Pool, 1, @Cmd);
    FreeAndNil(FTransfers);
    raise;
  end;
end;

procedure TVulkanDevice.Submit(Cmd: VkCommandBuffer);
var
  Work: TVulkanSubmission;
begin
  Inc(Counters.Synchronous);
  Work := Default(TVulkanSubmission);
  Enqueue(Cmd, 0, 0, Work);
  Finish(Work);
end;

function TVulkanDevice.SampleCount(Requested: Cardinal): Cardinal;
var
  Flags: Cardinal;
  ColorProperties, DepthProperties: VkImageFormatProperties;
begin
  CheckVk(vkGetPhysicalDeviceImageFormatProperties(Physical, VK_FORMAT_B8G8R8A8_UNORM,
      VK_IMAGE_TYPE_2D, VK_IMAGE_TILING_OPTIMAL, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT, 0,
      @ColorProperties), 'query color sample counts');
  CheckVk(vkGetPhysicalDeviceImageFormatProperties(Physical, DepthFormat,
      VK_IMAGE_TYPE_2D, VK_IMAGE_TILING_OPTIMAL, VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT, 0,
      @DepthProperties), 'query depth sample counts');
  Flags := Properties.limits.framebufferColorSampleCounts and Properties.limits.framebufferDepthSampleCounts
    and Properties.limits.framebufferStencilSampleCounts and ColorProperties.sampleCounts and DepthProperties.sampleCounts;
  Result := Requested;
  while (Result > 1) and ((Flags and Result) = 0) do
    Result := Result shr 1;
end;

constructor TVulkanBuffer.Create(ASize: UInt64; Usage: Cardinal);
var
  Info: VkBufferCreateInfo;
  Requirements: VkMemoryRequirements;
  Allocate: VkMemoryAllocateInfo;
  Dev: TVulkanDevice;
begin
  inherited Create;
  Dev := VulkanDevice;
  Size := ASize;
  Info := Default(VkBufferCreateInfo);
  Info.sType := VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
  Info.size := Max(UInt64(4), Size);
  Info.usage := Usage;
  Info.sharingMode := VK_SHARING_MODE_EXCLUSIVE;
  CheckVk(vkCreateBuffer(Dev.Handle, @Info, nil, @Buffer), 'create buffer');
  vkGetBufferMemoryRequirements(Dev.Handle, Buffer, @Requirements);
  Allocate := Default(VkMemoryAllocateInfo);
  Allocate.sType := VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
  Allocate.allocationSize := Requirements.size;
  Allocate.memoryTypeIndex := Dev.MemoryType(Requirements.memoryTypeBits,
    VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT or VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
  CheckVk(vkAllocateMemory(Dev.Handle, @Allocate, nil, @Memory), 'allocate buffer memory');
  CheckVk(vkBindBufferMemory(Dev.Handle, Buffer, Memory, 0), 'bind buffer memory');
  CheckVk(vkMapMemory(Dev.Handle, Memory, 0, Requirements.size, 0, @Data), 'map buffer');
end;

destructor TVulkanBuffer.Destroy;
begin
  if GDevice <> nil then
  begin
    if Data <> nil then
      vkUnmapMemory(GDevice.Handle, Memory);
    if Buffer <> 0 then
      vkDestroyBuffer(GDevice.Handle, Buffer, nil);
    if Memory <> 0 then
      vkFreeMemory(GDevice.Handle, Memory, nil);
  end;
  inherited;
end;

constructor TVulkanImage.Create(AWidth, AHeight, AFormat, Usage, ASamples, AAspect, ALevels: Cardinal);
var
  Info: VkImageCreateInfo;
  Requirements: VkMemoryRequirements;
  Allocate: VkMemoryAllocateInfo;
  ViewInfo: VkImageViewCreateInfo;
  SamplerInfo: VkSamplerCreateInfo;
  Dev: TVulkanDevice;
begin
  inherited Create;
  Dev := VulkanDevice;
  Width := AWidth;
  Height := AHeight;
  Format := AFormat;
  Samples := ASamples;
  Aspect := AAspect;
  Levels := ALevels;
  Info := Default(VkImageCreateInfo);
  Info.sType := VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
  Info.imageType := VK_IMAGE_TYPE_2D;
  Info.format := Format;
  Info.extent.width := Width;
  Info.extent.height := Height;
  Info.extent.depth := 1;
  Info.mipLevels := Levels;
  Info.arrayLayers := 1;
  Info.samples := Samples;
  Info.tiling := VK_IMAGE_TILING_OPTIMAL;
  Info.usage := Usage;
  CheckVk(vkCreateImage(Dev.Handle, @Info, nil, @Image), 'create image');
  vkGetImageMemoryRequirements(Dev.Handle, Image, @Requirements);
  Allocate := Default(VkMemoryAllocateInfo);
  Allocate.sType := VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
  Allocate.allocationSize := Requirements.size;
  Allocate.memoryTypeIndex := Dev.MemoryType(Requirements.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
  CheckVk(vkAllocateMemory(Dev.Handle, @Allocate, nil, @Memory), 'allocate image memory');
  CheckVk(vkBindImageMemory(Dev.Handle, Image, Memory, 0), 'bind image memory');
  ViewInfo := Default(VkImageViewCreateInfo);
  ViewInfo.sType := VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
  ViewInfo.image := Image;
  ViewInfo.viewType := VK_IMAGE_VIEW_TYPE_2D;
  ViewInfo.format := Format;
  ViewInfo.subresourceRange.aspectMask := Aspect;
  ViewInfo.subresourceRange.levelCount := Levels;
  ViewInfo.subresourceRange.layerCount := 1;
  CheckVk(vkCreateImageView(Dev.Handle, @ViewInfo, nil, @View), 'create image view');
  if (Usage and VK_IMAGE_USAGE_SAMPLED_BIT) <> 0 then
  begin
    SamplerInfo := Default(VkSamplerCreateInfo);
    SamplerInfo.sType := VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO;
    SamplerInfo.magFilter := VK_FILTER_LINEAR;
    SamplerInfo.minFilter := VK_FILTER_LINEAR;
    SamplerInfo.mipmapMode := VK_SAMPLER_MIPMAP_MODE_NEAREST;
    SamplerInfo.addressModeU := VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    SamplerInfo.addressModeV := VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    SamplerInfo.addressModeW := VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    SamplerInfo.maxLod := Levels - 1;
    CheckVk(vkCreateSampler(Dev.Handle, @SamplerInfo, nil, @Sampler), 'create sampler');
  end;
end;

destructor TVulkanImage.Destroy;
begin
  if GDevice <> nil then
  begin
    if Sampler <> 0 then
      vkDestroySampler(GDevice.Handle, Sampler, nil);
    if View <> 0 then
      vkDestroyImageView(GDevice.Handle, View, nil);
    if Image <> 0 then
      vkDestroyImage(GDevice.Handle, Image, nil);
    if Memory <> 0 then
      vkFreeMemory(GDevice.Handle, Memory, nil);
  end;
  inherited;
end;

procedure TVulkanImage.Retain;
begin
  _AddRef;
end;

procedure TVulkanImage.Release;
begin
  _Release;
end;

procedure TVulkanImage.BarrierRange(Cmd: VkCommandBuffer; OldLayout, NewLayout, BaseLevel, LevelCount: Cardinal);
var
  B: VkImageMemoryBarrier;
begin
  B := Default(VkImageMemoryBarrier);
  B.sType := VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
  B.oldLayout := OldLayout;
  B.newLayout := NewLayout;
  B.srcQueueFamilyIndex := VK_QUEUE_FAMILY_IGNORED;
  B.dstQueueFamilyIndex := VK_QUEUE_FAMILY_IGNORED;
  B.image := Image;
  B.subresourceRange.aspectMask := Aspect;
  B.subresourceRange.baseMipLevel := BaseLevel;
  B.subresourceRange.levelCount := LevelCount;
  B.subresourceRange.layerCount := 1;
  if OldLayout <> VK_IMAGE_LAYOUT_UNDEFINED then
    B.srcAccessMask := VK_ACCESS_MEMORY_WRITE_BIT or VK_ACCESS_MEMORY_READ_BIT;
  B.dstAccessMask := VK_ACCESS_MEMORY_WRITE_BIT or VK_ACCESS_MEMORY_READ_BIT;
  vkCmdPipelineBarrier(Cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
    0, 0, nil, 0, nil, 1, @B);
end;

procedure TVulkanImage.Barrier(Cmd: VkCommandBuffer; NewLayout: Cardinal);
begin
  BarrierRange(Cmd, Layout, NewLayout, 0, Levels);
  Layout := NewLayout;
end;

procedure TVulkanImage.Upload(Bits: Pointer; Pitch: Integer);
begin
  UploadRegion(Bits, Pitch, 0, 0, Width, Height);
end;

procedure TVulkanImage.UploadRegion(Bits: Pointer; Pitch, X, Y, W, H: Integer);
var
  Staging: TVulkanBuffer;
  Cmd: VkCommandBuffer;
  Region: VkBufferImageCopy;
  Row, Level, NextW, NextH: Cardinal;
  Blit: VkImageBlit;
  D: TVulkanDevice;
  Offset: UInt64;
begin
  if (W <= 0) or (H <= 0) or (X < 0) or (Y < 0) or
    (Int64(X) + W > Width) or (Int64(Y) + H > Height) or
    ((Levels > 1) and ((W <> Integer(Width)) or (H <> Integer(Height)))) then
    raise EArgumentException.Create('Vulkan: invalid texture region');
  D := VulkanDevice;
  TMonitor.Enter(D);
  try
    // Bound temporary memory even when a client loads many textures before drawing.
    if (D.FTransfers <> nil) and (D.FTransfers.Allocated >= 8 * 1024 * 1024) then
      D.Submit(D.BeginCommands);
    if D.FTransfers = nil then
      D.FTransfers := TVulkanTransfers.Create;
    Staging := D.FTransfers.Reserve(UInt64(W) * Cardinal(H) * 4, Offset);
    D.FTransfers.Images.Add(Self as IInterface);
    Inc(D.Counters.Uploads);
    Inc(D.Counters.UploadBytes, UInt64(W) * Cardinal(H) * 4);
    for Row := 0 to H - 1 do
      Move(PByte(NativeInt(Bits) + NativeInt(Row) * Pitch)^,
        PByte(NativeUInt(Staging.Data) + Offset + NativeUInt(Row) * Cardinal(W) * 4)^, W * 4);
    Cmd := D.FTransfers.Cmd;
    Barrier(Cmd, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
    Region := Default(VkBufferImageCopy);
    Region.bufferOffset := Offset;
    Region.imageOffset.x := X;
    Region.imageOffset.y := Y;
    Region.imageSubresource.aspectMask := VK_IMAGE_ASPECT_COLOR_BIT;
    Region.imageSubresource.layerCount := 1;
    Region.imageExtent.width := W;
    Region.imageExtent.height := H;
    Region.imageExtent.depth := 1;
    vkCmdCopyBufferToImage(Cmd, Staging.Buffer, Image, Layout, 1, @Region);
    W := Width;
    H := Height;
    for Level := 1 to Levels - 1 do
    begin
      NextW := Max(1, W shr 1);
      NextH := Max(1, H shr 1);
      BarrierRange(Cmd, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, Level - 1, 1);
      Blit := Default(VkImageBlit);
      Blit.srcSubresource.aspectMask := VK_IMAGE_ASPECT_COLOR_BIT;
      Blit.srcSubresource.mipLevel := Level - 1;
      Blit.srcSubresource.layerCount := 1;
      Blit.srcOffsets[1].X := W;
      Blit.srcOffsets[1].Y := H;
      Blit.srcOffsets[1].z := 1;
      Blit.dstSubresource.aspectMask := VK_IMAGE_ASPECT_COLOR_BIT;
      Blit.dstSubresource.mipLevel := Level;
      Blit.dstSubresource.layerCount := 1;
      Blit.dstOffsets[1].X := NextW;
      Blit.dstOffsets[1].Y := NextH;
      Blit.dstOffsets[1].z := 1;
      vkCmdBlitImage(Cmd, Image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
        Image, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, @Blit, VK_FILTER_LINEAR);
      BarrierRange(Cmd, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, Level - 1, 1);
      W := NextW;
      H := NextH;
    end;
    BarrierRange(Cmd, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, Levels - 1, 1);
    Layout := VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
  finally
    TMonitor.Exit(D);
  end;
end;

initialization
  GDeviceLock := TObject.Create;

finalization
  GDevice.Free;
  GDevice := nil;
  GDeviceLock.Free;

end.

