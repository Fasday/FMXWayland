{ FireLinux: desktop OpenGL contexts over EGL on Wayland and X11. }
unit FireLinux.OpenGL;

interface

uses
  System.Types, FMUX.Api, FireLinux.RasterFrame;

{$SCOPEDENUMS ON}
type
  TEglPlatform = (X11, Wayland);

  TEglNativeDisplay = function: Pointer;

  IGLReadback = interface
    function Present(Frame: PRasterFrame; Texture: Cardinal; W, H: Integer): Boolean;
    function Capture: Pointer;
    function Submit(Frame: PRasterFrame; W, H: Integer; TopDown: Boolean): Boolean;
    function Resolve(Frame: PRasterFrame): Boolean;
    function Pending: Boolean;
  end;
{$SCOPEDENUMS OFF}

procedure ConfigureOpenGL(APlatform: TEglPlatform; AGetNativeDisplay: TEglNativeDisplay);

// FMX.Context.Linux owns rendering, shaders and FBOs. FireLinux manages
// EGL context lifetime and presents the resolved textures of OpenGL forms.
function CreateSharedOpenGLContext: Pointer; cdecl;

function CreateThreadOpenGLContext: Pointer; cdecl;

procedure MakeOpenGLContextCurrent(Context: Pointer); cdecl;

procedure ShutdownOpenGL;

// A form context calls FmuxFlushBuffer synchronously inside its paint callback.
function PaintOpenGLForm(Window: Pointer; const Info: TFmuxCreateStruct; Frame: PRasterFrame; const Dirty: TRectF; var Readback: IGLReadback): Boolean;

procedure FlushOpenGLBuffer(Window: Pointer; Texture: Integer); cdecl;

implementation

uses
  System.SysUtils, System.Generics.Collections, Posix.Dlfcn, Linuxapi.OpenGL,
  FMX.Forms3D, FMX.Types3D, FMX.Context.Linux, FireLinux.Posix, FireLinux.Log,
  FireLinux.Cairo;

type
  TEGLContext = class
    Handle: Pointer;
    BlitFBO: Cardinal;
    Readback: TArray<Cardinal>;
    CheckedReadback, PackInvert, UsePBO: Boolean;
    FenceSync: function(Condition, Flags: Cardinal): Pointer; cdecl;
    ClientWaitSync: function(Fence: Pointer; Flags: Cardinal; Timeout: UInt64): Cardinal; cdecl;
    DeleteSync: procedure(Fence: Pointer); cdecl;
    procedure CheckReadback;
  end;

  TPackSlot = record
    Buffer: Cardinal;
    Fence: Pointer;
    Deadline: Int64;
  end;

  // Linux64 wayland-egl-backend.h, wl_egl_window version 3.
  // Stable storage for the driver callbacks until eglDestroySurface.
  TWlEglWindow = record
    Version: NativeInt;
    Width, Height, DX, DY, AttachedWidth, AttachedHeight: Integer;
    Driver: Pointer;
    Resize: procedure(Window, Driver: Pointer); cdecl;
    Detach: procedure(Driver: Pointer); cdecl;
    Surface: Pointer;
  end;

  TReadback = class(TInterfacedObject, IGLReadback)
  private
    FOwner: TEGLContext;
    FSurface: Pointer;
    FPresentedContext: TEGLContext;
    FPresentedTexture: Cardinal;
    FNative: TWlEglWindow;
    FSlots: array[0..1] of TPackSlot;
    FHead, FCount, FTextureWidth, FTextureHeight, FWidth, FHeight: Integer;
    FTopDown, FDisabled: Boolean;
    procedure ReleaseSurface;
    procedure Clear;
    function Fail: Boolean;
  public
    destructor Destroy; override;
    function Present(Frame: PRasterFrame; Texture: Cardinal; W, H: Integer): Boolean;
    function Capture: Pointer;
    function Submit(Frame: PRasterFrame; W, H: Integer; TopDown: Boolean): Boolean;
    function Resolve(Frame: PRasterFrame): Boolean;
    function Pending: Boolean;
  end;

  TGetPlatformDisplay = function(platform: Cardinal; NativeDisplay: Pointer; Attributes: PInteger): Pointer; cdecl;

const
  GL_PACK_INVERT_MESA = $8758;
  GL_SYNC_GPU_COMMANDS_COMPLETE = $9117;
  GL_ALREADY_SIGNALED = $911A;
  GL_TIMEOUT_EXPIRED = $911B;
  GL_CONDITION_SATISFIED = $911C;
  EGL_NONE = $3038;
  EGL_OPENGL_API = $30A2;
  EGL_PLATFORM_X11_EXT = $31D5;
  EGL_PLATFORM_WAYLAND_EXT = $31D8;
  CEglPlatform: array[TEglPlatform] of Cardinal = (EGL_PLATFORM_X11_EXT, EGL_PLATFORM_WAYLAND_EXT);
  ConfigAttributes: array[0..12] of Integer = (
    $3033, $0004, // EGL_SURFACE_TYPE, EGL_WINDOW_BIT (Wayland configs)
    $3040, $0008, // EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT (desktop compatibility GL)
    $3024, 8, $3023, 8, $3022, 8, $3021, 8, EGL_NONE);
  // A 16-bit X server may lack RGBA8 window configs. Our render targets
  // are FMX textures, independent of the default framebuffer's visual.
  OffscreenAttributes: array[0..4] of Integer = ($3033, 0, $3040, $0008, EGL_NONE);
  ContextAttributes: array[0..0] of Integer = (EGL_NONE);

var
  LibraryHandle: NativeUInt;
  GPlatform: TEglPlatform;
  GGetNativeDisplay: TEglNativeDisplay;
  Display, Config: Pointer;
  Shared: TEGLContext;
  Contexts: TObjectList<TEGLContext>;
  Lock: TObject;
  eglGetProcAddress: function(Name: PAnsiChar): Pointer; cdecl;
  eglInitialize: function(Dpy: Pointer; Major, Minor: PInteger): Cardinal; cdecl;
  eglBindAPI: function(Api: Cardinal): Cardinal; cdecl;
  eglChooseConfig: function(Dpy: Pointer; Attributes: PInteger; Configs: PPointer; ConfigSize: Integer; Count: PInteger): Cardinal; cdecl;
  eglCreateContext: function(Dpy, Cfg, Share: Pointer; Attributes: PInteger): Pointer; cdecl;
  eglMakeCurrent: function(Dpy, Draw, ReadSurface, Ctx: Pointer): Cardinal; cdecl;
  eglDestroyContext: function(Dpy, Ctx: Pointer): Cardinal; cdecl;
  eglCreateWindowSurface: function(Dpy, Cfg, NativeWindow, Attributes: Pointer): Pointer; cdecl;
  eglDestroySurface: function(Dpy, Surface: Pointer): Cardinal; cdecl;
  eglSwapBuffers: function(Dpy, Surface: Pointer): Cardinal; cdecl;
  eglSwapInterval: function(Dpy: Pointer; Interval: Integer): Cardinal; cdecl;
  eglTerminate: function(Dpy: Pointer): Cardinal; cdecl;
  eglGetError: function: Integer; cdecl;
  eglQueryString: function(Dpy: Pointer; Name: Integer): PAnsiChar; cdecl;

type
  TPaintTarget = record
    Window: Pointer;
    Frame: PRasterFrame;
    Queue: IGLReadback;
  end;

threadvar
  Target: TPaintTarget;
  ActiveContext: TEGLContext;

procedure MatchDepthBuffer;
var
  Kind, Name, OldBuffer, W, H, Samples: Integer;
  View: array[0..3] of Integer;
begin
  // FMXLinux 1.82 allocates a non-MSAA window's depth/stencil buffer
  // in logical units. The smaller attachment clips the entire framebuffer.
  glGetFramebufferAttachmentParameterivEXT(GL_FRAMEBUFFER_EXT, GL_DEPTH_ATTACHMENT_EXT,
    GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, @Kind);
  if Kind <> GL_RENDERBUFFER_EXT then
    Exit;
  glGetFramebufferAttachmentParameterivEXT(GL_FRAMEBUFFER_EXT, GL_DEPTH_ATTACHMENT_EXT,
    GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, @Name);
  glGetIntegerv(GL_VIEWPORT, @View[0]);
  glGetIntegerv(GL_RENDERBUFFER_BINDING_EXT, @OldBuffer);
  glBindRenderbufferEXT(GL_RENDERBUFFER_EXT, Name);
  try
    glGetRenderbufferParameterivEXT(GL_RENDERBUFFER_EXT, GL_RENDERBUFFER_WIDTH_EXT, @W);
    glGetRenderbufferParameterivEXT(GL_RENDERBUFFER_EXT, GL_RENDERBUFFER_HEIGHT_EXT, @H);
    glGetRenderbufferParameterivEXT(GL_RENDERBUFFER_EXT, GL_RENDERBUFFER_SAMPLES, @Samples);
    if (Samples = 0) and (View[2] > 0) and (View[3] > 0) and ((W <> View[2]) or (H <> View[3])) then
      glRenderbufferStorageEXT(GL_RENDERBUFFER_EXT, GL_DEPTH24_STENCIL8_EXT, View[2], View[3]);
  finally
    glBindRenderbufferEXT(GL_RENDERBUFFER_EXT, OldBuffer);
  end;
end;

function PaintOpenGLForm(Window: Pointer; const Info: TFmuxCreateStruct; Frame: PRasterFrame; const Dirty: TRectF; var Readback: IGLReadback): Boolean;
var
  Saved: TPaintTarget;
  Context: TContext3D;
  R: TRectF;
begin
  Result := ((Frame.Bits <> nil) or (Frame.NativeWindow <> nil)) and Info.OpenGL and (TObject(Info.Data) is TCustomForm3D) and
    (TCustomForm3D(Info.Data).Context is TCustomContextOpenGL);
  if not Result then
    Exit;
  if Readback = nil then
    Readback := TReadback.Create;
  if Dirty.IsEmpty and Readback.Resolve(Frame) then
    Exit;
  Saved := Target;
  Target.Queue := Readback;
  Target.Window := Window;
  Target.Frame := Frame;
  try
    if Dirty.IsEmpty then
      R := RectF(0, 0, Frame.Width / Frame.Scale, Frame.Height / Frame.Scale)
    else
      R := Dirty;
    Context := TCustomForm3D(Info.Data).Context;
    // BeginScene is nestable. Only the outer EndScene resolves and flushes.
    if (Frame.Scale > 1) and (Context <> nil) and Context.BeginScene then
    try
      MatchDepthBuffer;
      Info.PaintCallback(Info.Data, Frame, PRectFArray(@R), 1);
    finally
      Context.EndScene;
    end
    else
      Info.PaintCallback(Info.Data, Frame, PRectFArray(@R), 1);
  finally
    Target := Saved;
  end;
end;

{$POINTERMATH ON}
procedure CopyPixels(Frame: PRasterFrame; Pixels: PCardinal; W, H: Integer; TopDown: Boolean);
var
  X, Y: Integer;
  Src, Dest: PCardinal;
begin
  if TopDown then
  begin
    Move(Pixels^, Frame.Bits^, NativeInt(W) * H * 4);
    Exit;
  end;
  // GL origin is bottom left. Fractional scaling may round the surface
  // and the form texture to slightly different device dimensions.
  for Y := 0 to Frame.Height - 1 do
  begin
    Src := @Pixels[(H - 1 - NativeInt(Y) * H div Frame.Height) * W];
    Dest := PCardinal(PByte(Frame.Bits) + NativeInt(Y) * Frame.Stride);
    if W = Frame.Width then
      Move(Src^, Dest^, W * SizeOf(Cardinal))
    else
      for X := 0 to Frame.Width - 1 do
        Dest[X] := Src[NativeInt(X) * W div Frame.Width];
  end;
end;

procedure TReadback.Clear;
var
  I: Integer;
  Saved: TEGLContext;
begin
  if (FOwner <> nil) and (Display <> nil) then
  begin
    Saved := ActiveContext;
    if Saved <> FOwner then
      MakeOpenGLContextCurrent(FOwner);
    try
      for I := Low(FSlots) to High(FSlots) do
      begin
        if FSlots[I].Fence <> nil then
          FOwner.DeleteSync(FSlots[I].Fence);
        if FSlots[I].Buffer <> 0 then
          glDeleteBuffers(1, @FSlots[I].Buffer);
      end;
    finally
      if Saved <> FOwner then
        MakeOpenGLContextCurrent(Saved);
    end;
  end;
  FillChar(FSlots, SizeOf(FSlots), 0);
  FOwner := nil;
  FHead := 0;
  FCount := 0;
end;

procedure TReadback.ReleaseSurface;
begin
  if (FSurface <> nil) and (Display <> nil) then
    eglDestroySurface(Display, FSurface);
  FSurface := nil;
  if Assigned(FNative.Detach) and (Display <> nil) then
    FNative.Detach(FNative.Driver);
  FNative := Default(TWlEglWindow);
end;

function TReadback.Present(Frame: PRasterFrame; Texture: Cardinal; W, H: Integer): Boolean;
var
  Native: Pointer;
  FBO: Cardinal;
  OldRead, OldDraw: Integer;
  Scissor, First: Boolean;
begin
  Result := False;
  if not Assigned(glBlitFramebuffer) then
    Exit;
  First := FSurface = nil;
  if First then
  begin
    Native := Frame.NativeWindow;
    if GPlatform = TEglPlatform.Wayland then
    begin
      FNative.Version := 3;
      FNative.Surface := Native;
      FNative.Width := Frame.Width;
      FNative.Height := Frame.Height;
      Native := @FNative;
    end;
    FSurface := eglCreateWindowSurface(Display, Config, Native, nil);
    if FSurface = nil then
      Exit;
  end
  else if (GPlatform = TEglPlatform.Wayland) and
    ((FNative.Width <> Frame.Width) or (FNative.Height <> Frame.Height)) then
  begin
    FNative.Width := Frame.Width;
    FNative.Height := Frame.Height;
    if Assigned(FNative.Resize) then
      FNative.Resize(@FNative, FNative.Driver);
  end;
  if eglMakeCurrent(Display, FSurface, FSurface, ActiveContext.Handle) = 0 then
    Exit;
  try
    if First and (GPlatform = TEglPlatform.Wayland) then
      eglSwapInterval(Display, 0); // wl_surface.frame paces the form.
    glGetIntegerv($8CAA, @OldRead); // GL_READ_FRAMEBUFFER_BINDING
    glGetIntegerv($8CA6, @OldDraw); // GL_DRAW_FRAMEBUFFER_BINDING
    Scissor := glIsEnabled(GL_SCISSOR_TEST) <> 0;
    if ActiveContext.BlitFBO = 0 then
      glGenFramebuffersEXT(1, @ActiveContext.BlitFBO);
    FBO := ActiveContext.BlitFBO;
    if FBO = 0 then
      Exit;
    try
      glBindFramebufferEXT(GL_READ_FRAMEBUFFER_EXT, FBO);
      glFramebufferTexture2DEXT(GL_READ_FRAMEBUFFER_EXT, GL_COLOR_ATTACHMENT0_EXT, GL_TEXTURE_2D, Texture, 0);
      if glCheckFramebufferStatusEXT(GL_READ_FRAMEBUFFER_EXT) <> GL_FRAMEBUFFER_COMPLETE_EXT then
        Exit;
      glBindFramebufferEXT(GL_DRAW_FRAMEBUFFER_EXT, 0);
      glDisable(GL_SCISSOR_TEST);
      glBlitFramebuffer(0, 0, W, H, 0, 0, Frame.Width, Frame.Height, GL_COLOR_BUFFER_BIT, GL_NEAREST);
      Result := eglSwapBuffers(Display, FSurface) <> 0;
      if Result then
      begin
        FPresentedContext := ActiveContext;
        FPresentedTexture := Texture;
        FWidth := Frame.Width;
        FHeight := Frame.Height;
      end;
      if First and Result then
        WlLog(TWlLogLevel.Debug, 'OpenGL: EGL window %dx%d', [Frame.Width, Frame.Height]);
    finally
      if Scissor then
        glEnable(GL_SCISSOR_TEST);
      glFramebufferTexture2DEXT(GL_READ_FRAMEBUFFER_EXT, GL_COLOR_ATTACHMENT0_EXT, GL_TEXTURE_2D, 0, 0);
      glBindFramebufferEXT(GL_READ_FRAMEBUFFER_EXT, OldRead);
      glBindFramebufferEXT(GL_DRAW_FRAMEBUFFER_EXT, OldDraw);
    end;
  finally
    if eglMakeCurrent(Display, nil, nil, ActiveContext.Handle) = 0 then
      raise Exception.Create('OpenGL: cannot restore offscreen context');
  end;
end;

function TReadback.Capture: Pointer;
var
  Previous: TEGLContext;
  Saved: TPaintTarget;
  Frame: TRasterFrame;
  B: PFmuxBitmap;
begin
  Result := nil;
  if (FPresentedContext = nil) or (Display = nil) then
    Exit;
  Previous := ActiveContext;
  Saved := Target;
  try
    if Previous <> FPresentedContext then
      MakeOpenGLContextCurrent(FPresentedContext);
    Frame := Default(TRasterFrame);
    Frame.Width := FWidth;
    Frame.Height := FHeight;
    Frame.Stride := FWidth * 4;
    B := FmuxBitmapCreate(FWidth, FHeight, nil);
    try
      Frame.Bits := B.Data;
      Target := Default(TPaintTarget);
      Target.Frame := @Frame;
      // Read the resolved texture only on explicit capture. FMXLinux's
      // window CopyToBits reads a logical-size subrectangle at HiDPI.
      FlushOpenGLBuffer(nil, FPresentedTexture);
      if Frame.Drawn then
      begin
        Result := B;
        B := nil;
      end;
    finally
      if B <> nil then
        FmuxBitmapDestroy(B);
    end;
  finally
    Target := Saved;
    if Previous <> FPresentedContext then
      MakeOpenGLContextCurrent(Previous);
  end;
end;

destructor TReadback.Destroy;
begin
  ReleaseSurface;
  Clear;
  inherited;
end;

function TReadback.Pending: Boolean;
begin
  Result := FCount > 0;
end;

function TReadback.Fail: Boolean;
begin
  Clear;
  FDisabled := True;
  WlLog(TWlLogLevel.Warning, 'OpenGL: PBO readback failed, switching to direct readback');
  Result := False;
end;

function TReadback.Submit(Frame: PRasterFrame; W, H: Integer; TopDown: Boolean): Boolean;
var
  Size, Allocated: Integer;
  Slot: ^TPackSlot;
begin
  Result := False;
  if FDisabled or not ActiveContext.UsePBO then
  begin
    if FOwner <> nil then
      Clear;
    Exit;
  end;
  if (FOwner <> ActiveContext) or (FTextureWidth <> W) or (FTextureHeight <> H) or
    (FWidth <> Frame.Width) or (FHeight <> Frame.Height) or (FTopDown <> TopDown) then
  begin
    Clear;
    FOwner := ActiveContext;
    FTextureWidth := W;
    FTextureHeight := H;
    FWidth := Frame.Width;
    FHeight := Frame.Height;
    FTopDown := TopDown;
    WlLog(TWlLogLevel.Debug, 'OpenGL: async PBO %dx%d', [W, H]);
  end;
  // Bound the queue. An application can request synchronous paints faster
  // than the GPU completes them. Never overwrite an outstanding transfer.
  if FCount = Length(FSlots) then
  begin
    Clear;
    Exit;
  end;
  Slot := @FSlots[(FHead + FCount) mod Length(FSlots)];
  if Slot.Buffer = 0 then
  begin
    glGenBuffers(1, @Slot.Buffer);
    if Slot.Buffer = 0 then
      Exit(Fail);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, Slot.Buffer);
    Size := W * H * 4;
    glBufferData(GL_PIXEL_PACK_BUFFER, Size, nil, GL_STREAM_READ);
    Allocated := 0;
    glGetBufferParameteriv(GL_PIXEL_PACK_BUFFER, GL_BUFFER_SIZE, @Allocated);
    if Allocated <> Size then
      Exit(Fail);
  end
  else
    glBindBuffer(GL_PIXEL_PACK_BUFFER, Slot.Buffer);
  // nil is byte offset zero in the bound pixel pack buffer.
  glGetTexImage(GL_TEXTURE_2D, 0, GL_BGRA, GL_UNSIGNED_BYTE, nil);
  if glGetError() <> GL_NO_ERROR then
    Exit(Fail);
  Slot.Fence := FOwner.FenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
  if Slot.Fence = nil then
    Exit(Fail);
  glFlush;
  Slot.Deadline := MonotonicMs + 500;
  Inc(FCount);
  // Overlap this transfer with the preceding frame's CPU copy. A lone
  // transfer is collected by the display pump, even after animation stops.
  Result := (FCount = 1) or Resolve(Frame);
end;

function TReadback.Resolve(Frame: PRasterFrame): Boolean;
var
  Saved: TEGLContext;
  OldBuffer: Integer;
  Status: Cardinal;
  Bits: Pointer;
  Slot: ^TPackSlot;
  Valid: Boolean;
begin
  Result := False;
  if not Pending then
    Exit;
  if (Frame.Width <> FWidth) or (Frame.Height <> FHeight) then
  begin
    Clear;
    Exit;
  end;
  Saved := ActiveContext;
  if Saved <> FOwner then
    MakeOpenGLContextCurrent(FOwner);
  try
    Slot := @FSlots[FHead];
    Status := FOwner.ClientWaitSync(Slot.Fence, 0, 0);
    if (Status = GL_TIMEOUT_EXPIRED) and (MonotonicMs < Slot.Deadline) then
      Exit(True);
    if (Status <> GL_ALREADY_SIGNALED) and (Status <> GL_CONDITION_SATISFIED) then
      Exit(Fail);
    glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING, @OldBuffer);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, Slot.Buffer);
    try
      Bits := glMapBuffer(GL_PIXEL_PACK_BUFFER, GL_READ_ONLY);
      Valid := Bits <> nil;
      if Valid then
      try
        CopyPixels(Frame, Bits, FTextureWidth, FTextureHeight, FTopDown);
      finally
        Valid := glUnmapBuffer(GL_PIXEL_PACK_BUFFER) <> 0;
      end;
    finally
      glBindBuffer(GL_PIXEL_PACK_BUFFER, OldBuffer);
    end;
    if not Valid then
      Exit(Fail);
    FOwner.DeleteSync(Slot.Fence);
    Slot.Fence := nil;
    FHead := (FHead + 1) mod Length(FSlots);
    Dec(FCount);
    Frame.Drawn := True;
    Result := True;
  finally
    if Saved <> ActiveContext then
      MakeOpenGLContextCurrent(Saved);
  end;
end;

procedure TEGLContext.CheckReadback;
var
  Extensions, Mode, Renderer: string;
begin
  if CheckedReadback then
    Exit;
  CheckedReadback := True;
  Extensions := ' ' + string(PAnsiChar(glGetString(GL_EXTENSIONS))) + ' ';
  PackInvert := Extensions.Contains(' GL_MESA_pack_invert ');
  Mode := GetEnvironmentVariable('FIRELINUX_GL_PBO');
  if (Mode = '0') or not Extensions.Contains(' GL_ARB_sync ') then
    Exit;
  // Software rasterizers already keep the texture in system memory.
  // Staging it in another buffer increases work without hiding GPU latency.
  Renderer := LowerCase(string(PAnsiChar(glGetString(GL_RENDERER))));
  if (Mode <> '1') and (Renderer.Contains('llvmpipe') or Renderer.Contains('softpipe') or
    Renderer.Contains('swrast') or Renderer.Contains('software rasterizer')) then
    Exit;
  @FenceSync := eglGetProcAddress('glFenceSync');
  @ClientWaitSync := eglGetProcAddress('glClientWaitSync');
  @DeleteSync := eglGetProcAddress('glDeleteSync');
  UsePBO := Assigned(FenceSync) and Assigned(ClientWaitSync) and Assigned(DeleteSync) and
    Assigned(glMapBuffer) and Assigned(glUnmapBuffer) and Assigned(glGenBuffers) and
    Assigned(glBufferData) and Assigned(glGetBufferParameteriv) and Assigned(glDeleteBuffers);
end;

procedure FlushOpenGLBuffer(Window: Pointer; Texture: Integer); cdecl;
var
  Frame: PRasterFrame;
  W, H, OldTexture, PackBuffer: Integer;
  Direct: Boolean;
  Pixels: TArray<Cardinal>;
begin
  Frame := Target.Frame;
  if (ActiveContext = nil) or (Frame = nil) or (Window <> Target.Window) or
    (Texture = 0) or (Frame.Width <= 0) or (Frame.Height <= 0) or
    ((Frame.NativeWindow = nil) and ((Frame.Bits = nil) or (Frame.Stride < Frame.Width * 4))) or
    (glIsTexture(Texture) = 0) then
    Exit;
  // FMX has resolved MSAA and restored its previous FBO. Read the actual
  // form texture, never the default framebuffer of the surfaceless context.
  glGetIntegerv(GL_TEXTURE_BINDING_2D, @OldTexture);
  glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING, @PackBuffer);
  glPushClientAttrib(GL_CLIENT_PIXEL_STORE_BIT);
  try
    glBindTexture(GL_TEXTURE_2D, Texture);
    W := 0;
    H := 0;
    glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_WIDTH, @W);
    glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_HEIGHT, @H);
    if (W <= 0) or (H <= 0) or (Int64(W) * H > MaxInt div 4) then
      Exit;
    if Frame.NativeWindow <> nil then
    begin
      Frame.Drawn := Target.Queue.Present(Frame, Texture, W, H);
      if not Frame.Drawn then
        WlLog(TWlLogLevel.Warning, 'OpenGL: EGL window unavailable (0x%x), using raster output', [eglGetError()]);
      Exit;
    end;
    ActiveContext.CheckReadback;
    Direct := ActiveContext.PackInvert and (W = Frame.Width) and (H = Frame.Height) and
      (Frame.Stride = W * 4);
    glPixelStorei(GL_PACK_ALIGNMENT, 4);
    glPixelStorei(GL_PACK_ROW_LENGTH, 0);
    glPixelStorei(GL_PACK_SKIP_ROWS, 0);
    glPixelStorei(GL_PACK_SKIP_PIXELS, 0);
    // GL_CLIENT_PIXEL_STORE_BIT also saves Mesa's pack direction.
    if ActiveContext.PackInvert then
      glPixelStorei(GL_PACK_INVERT_MESA, Ord(Direct));
    if (Target.Queue <> nil) and Target.Queue.Submit(Frame, W, H, Direct) then
      Exit;
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
    if Direct then
    begin
      glGetTexImage(GL_TEXTURE_2D, 0, GL_BGRA, GL_UNSIGNED_BYTE, Frame.Bits);
      Frame.Drawn := True;
      Exit;
    end;
    if Length(ActiveContext.Readback) <> NativeInt(W) * H then
      SetLength(ActiveContext.Readback, NativeInt(W) * H);
    Pixels := ActiveContext.Readback;
    glGetTexImage(GL_TEXTURE_2D, 0, GL_BGRA, GL_UNSIGNED_BYTE, Pointer(Pixels));
  finally
    glBindTexture(GL_TEXTURE_2D, OldTexture);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, PackBuffer);
    glPopClientAttrib;
  end;
  CopyPixels(Frame, Pointer(Pixels), W, H, False);
  Frame.Drawn := True;
end;
{$POINTERMATH OFF}

procedure ConfigureOpenGL(APlatform: TEglPlatform; AGetNativeDisplay: TEglNativeDisplay);
begin
  GPlatform := APlatform;
  GGetNativeDisplay := AGetNativeDisplay;
end;

procedure Check(Success: Boolean; const Operation: string);
begin
  if not Success then
    raise Exception.CreateFmt('OpenGL: %s failed (EGL 0x%s)', [Operation, IntToHex(eglGetError(), 4)]);
end;

function Symbol(const Name: PAnsiChar): Pointer;
begin
  Result := dlsym(LibraryHandle, Name);
  if Result = nil then
    raise Exception.CreateFmt('OpenGL: libEGL.so.1 has no %s', [string(Name)]);
end;

procedure Initialize;
var
  GetPlatformDisplay: TGetPlatformDisplay;
  Count: Integer;
  Candidate, NativeDisplay: Pointer;
begin
  if Display <> nil then
    Exit;
  if LibraryHandle = 0 then
  begin
    LibraryHandle := dlopen('libEGL.so.1', RTLD_NOW or RTLD_LOCAL);
    if LibraryHandle = 0 then
      raise Exception.Create('OpenGL: cannot load system libEGL.so.1');
  end;
  @eglGetProcAddress := Symbol('eglGetProcAddress');
  @eglInitialize := Symbol('eglInitialize');
  @eglBindAPI := Symbol('eglBindAPI');
  @eglChooseConfig := Symbol('eglChooseConfig');
  @eglCreateContext := Symbol('eglCreateContext');
  @eglMakeCurrent := Symbol('eglMakeCurrent');
  @eglDestroyContext := Symbol('eglDestroyContext');
  @eglCreateWindowSurface := Symbol('eglCreateWindowSurface');
  @eglDestroySurface := Symbol('eglDestroySurface');
  @eglSwapBuffers := Symbol('eglSwapBuffers');
  @eglSwapInterval := Symbol('eglSwapInterval');
  @eglTerminate := Symbol('eglTerminate');
  @eglGetError := Symbol('eglGetError');
  @eglQueryString := Symbol('eglQueryString');
  @GetPlatformDisplay := eglGetProcAddress('eglGetPlatformDisplayEXT');
  if not Assigned(GetPlatformDisplay) then
    raise Exception.Create('OpenGL: eglGetPlatformDisplayEXT is required');
  NativeDisplay := nil;
  if Assigned(GGetNativeDisplay) then
    NativeDisplay := GGetNativeDisplay();
  Candidate := GetPlatformDisplay(CEglPlatform[GPlatform], NativeDisplay, nil);
  Check(Candidate <> nil, 'get platform display');
  Check(eglInitialize(Candidate, nil, nil) <> 0, 'initialize platform display');
  try
    if not (' ' + string(eglQueryString(Candidate, $3055)) + ' ').Contains(' EGL_KHR_surfaceless_context ') then
      raise Exception.Create('OpenGL: EGL_KHR_surfaceless_context is required for offscreen rendering');
    Check(eglBindAPI(EGL_OPENGL_API) <> 0, 'bind desktop OpenGL');
    Count := 0;
    Check(eglChooseConfig(Candidate, @ConfigAttributes[0], @Config, 1, @Count) <> 0,
      'choose configuration');
    if (Count = 0) and (GPlatform = TEglPlatform.X11) then
      Check(eglChooseConfig(Candidate, @OffscreenAttributes[0], @Config, 1, @Count) <> 0,
        'choose offscreen configuration');
    if Count = 0 then
      raise Exception.Create('OpenGL: no desktop OpenGL configuration');
    Contexts := TObjectList<TEGLContext>.Create(True);
    Display := Candidate;
  except
    eglTerminate(Candidate);
    raise;
  end;
end;

function NewContext(Share: Pointer): TEGLContext;
begin
  // EGL API binding is thread local, including on worker threads.
  Check(eglBindAPI(EGL_OPENGL_API) <> 0, 'bind desktop OpenGL');
  Result := TEGLContext.Create;
  try
    Result.Handle := eglCreateContext(Display, Config, Share, @ContextAttributes[0]);
    Check(Result.Handle <> nil, 'create compatibility context');
    // TViewport3D renders exclusively into FMX-owned FBOs. A surfaceless
    // context avoids wl_egl_window and leaves Cairo's wl_shm presentation intact.
    MakeOpenGLContextCurrent(Result);
    Contexts.Add(Result);
  except
    if Result.Handle <> nil then
      eglDestroyContext(Display, Result.Handle);
    Result.Free;
    raise;
  end;
end;

function CreateSharedOpenGLContext: Pointer; cdecl;
begin
  TMonitor.Enter(Lock);
  try
    Initialize;
    if Shared = nil then
      Shared := NewContext(nil);
    MakeOpenGLContextCurrent(Shared);
    Result := Shared;
  finally
    TMonitor.Exit(Lock);
  end;
end;

function CreateThreadOpenGLContext: Pointer; cdecl;
begin
  TMonitor.Enter(Lock);
  try
    if Shared = nil then
      CreateSharedOpenGLContext;
    Result := NewContext(Shared.Handle);
  finally
    TMonitor.Exit(Lock);
  end;
end;

procedure MakeOpenGLContextCurrent(Context: Pointer); cdecl;
var
  Native: TEGLContext;
begin
  if Display = nil then
    raise Exception.Create('OpenGL: display is not initialized');
  if Context = nil then
    Check(eglMakeCurrent(Display, nil, nil, nil) <> 0, 'release current context')
  else
  begin
    Native := TEGLContext(Context);
    Check(eglMakeCurrent(Display, nil, nil, Native.Handle) <> 0,
      'make context current');
  end;
  ActiveContext := TEGLContext(Context);
end;

procedure ShutdownOpenGL;
var
  Native: TEGLContext;
begin
  // Release GL objects before closing the display provided by the backend.
  if Display <> nil then
  begin
    ActiveContext := nil;
    eglMakeCurrent(Display, nil, nil, nil);
    for Native in Contexts do
    begin
      eglDestroyContext(Display, Native.Handle);
    end;
    FreeAndNil(Contexts);
    Shared := nil;
    eglTerminate(Display);
    Display := nil;
  end;
  // Keep the loader resident: FMX units may still finalize GL entry points.
end;

initialization
  Lock := TObject.Create;

finalization
  ShutdownOpenGL;
  Lock.Free;

end.

