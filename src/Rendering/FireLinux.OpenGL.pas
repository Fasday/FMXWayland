{ FireLinux: desktop OpenGL contexts over EGL on Wayland and X11. }
unit FireLinux.OpenGL;

interface

uses
  System.Types, FMUX.Api, FireLinux.RasterFrame;

{$SCOPEDENUMS ON}
type
  TEglPlatform = (X11, Wayland);

  TEglNativeDisplay = function: Pointer;
{$SCOPEDENUMS OFF}

procedure ConfigureOpenGL(APlatform: TEglPlatform; AGetNativeDisplay: TEglNativeDisplay);

// FMX.Context.Linux owns rendering, shaders and FBOs. This unit owns only the
// native context lifetime. No window EGL surface is needed by TViewport3D.
function CreateSharedOpenGLContext: Pointer; cdecl;

function CreateThreadOpenGLContext: Pointer; cdecl;

procedure MakeOpenGLContextCurrent(Context: Pointer); cdecl;

procedure ShutdownOpenGL;

// A form context calls FmuxFlushBuffer synchronously inside its paint callback.
function PaintOpenGLForm(Window: Pointer; const Info: TFmuxCreateStruct; Frame: PRasterFrame; const Dirty: TRectF): Boolean;

procedure FlushOpenGLBuffer(Window: Pointer; Texture: Integer); cdecl;

implementation

uses
  System.SysUtils, System.Generics.Collections, Posix.Dlfcn, Linuxapi.OpenGL,
  FMX.Forms3D, FMX.Types3D, FMX.Context.Linux;

type
  TEGLContext = class
    Handle: Pointer;
    Readback: TArray<Cardinal>;
  end;

  TGetPlatformDisplay = function(platform: Cardinal; NativeDisplay: Pointer; Attributes: PInteger): Pointer; cdecl;

const
  EGL_NONE = $3038;
  EGL_OPENGL_API = $30A2;
  EGL_PLATFORM_X11_EXT = $31D5;
  EGL_PLATFORM_WAYLAND_EXT = $31D8;
  CEglPlatform: array[TEglPlatform] of Cardinal = (EGL_PLATFORM_X11_EXT, EGL_PLATFORM_WAYLAND_EXT);
  ConfigAttributes: array[0..12] of Integer = (
    $3033, $0004, // EGL_SURFACE_TYPE, EGL_WINDOW_BIT (Wayland configs)
    $3040, $0008, // EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT (desktop compatibility GL)
    $3024, 8, $3023, 8, $3022, 8, $3021, 8, EGL_NONE);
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
  eglTerminate: function(Dpy: Pointer): Cardinal; cdecl;
  eglGetError: function: Integer; cdecl;
  eglQueryString: function(Dpy: Pointer; Name: Integer): PAnsiChar; cdecl;

type
  TPaintTarget = record
    Window: Pointer;
    Frame: PRasterFrame;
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

function PaintOpenGLForm(Window: Pointer; const Info: TFmuxCreateStruct; Frame: PRasterFrame; const Dirty: TRectF): Boolean;
var
  Saved: TPaintTarget;
  Context: TContext3D;
  R: TRectF;
begin
  Result := (Frame.Bits <> nil) and Info.OpenGL and (TObject(Info.Data) is TCustomForm3D) and
    (TCustomForm3D(Info.Data).Context is TCustomContextOpenGL);
  if not Result then
    Exit;
  Saved := Target;
  Target.Window := Window;
  Target.Frame := Frame;
  try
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
procedure FlushOpenGLBuffer(Window: Pointer; Texture: Integer); cdecl;
var
  Frame: PRasterFrame;
  W, H, OldTexture, PackBuffer, Y, X: Integer;
  Pixels: TArray<Cardinal>;
  Src, Dest: PCardinal;
begin
  Frame := Target.Frame;
  if (ActiveContext = nil) or (Frame = nil) or (Frame.Bits = nil) or (Window <> Target.Window) or
    (Texture = 0) or (Frame.Width <= 0) or (Frame.Height <= 0) or
    (Frame.Stride < Frame.Width * 4) or (glIsTexture(Texture) = 0) then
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
    if Length(ActiveContext.Readback) <> NativeInt(W) * H then
      SetLength(ActiveContext.Readback, NativeInt(W) * H);
    Pixels := ActiveContext.Readback;
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
    glPixelStorei(GL_PACK_ALIGNMENT, 4);
    glPixelStorei(GL_PACK_ROW_LENGTH, 0);
    glPixelStorei(GL_PACK_SKIP_ROWS, 0);
    glPixelStorei(GL_PACK_SKIP_PIXELS, 0);
    glGetTexImage(GL_TEXTURE_2D, 0, GL_BGRA, GL_UNSIGNED_BYTE, Pointer(Pixels));
  finally
    glBindTexture(GL_TEXTURE_2D, OldTexture);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, PackBuffer);
    glPopClientAttrib;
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
    if Count = 0 then
      raise Exception.Create('OpenGL: no desktop OpenGL Wayland configuration');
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

