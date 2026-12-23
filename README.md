# FireLinux

FireLinux provides native Wayland and X11 backends for Delphi FireMonkey (FMX) on Linux. It is written in
Object Pascal and talks directly to the display server. It supports Cairo/Pango (default), the
[FMX GPU canvas on Vulkan](#vulkan-canvas-for-ordinary-fmx-forms) and the Skia raster canvas.

FireLinux prefers Wayland at startup and uses X11 if Wayland is unavailable. Set `FIRELINUX_BACKEND` to select a
backend explicitly. See [X11 fallback](#x11-fallback) for dependencies and limits.

See [building Hello](#building-hello) for a Linux64 smoke test.

## How it works

FMX for Linux calls libfmux through the function pointers of `FMUX.Api`. FireLinux supplies
[`src/FMUX.Api.pas`](src/FMUX.Api.pas), a shared module that preserves the Linux64 ABI of FMX Linux 1.82.
It initializes every pointer with a stub that logs calls and returns a default value.
`FireLinux.Backend.Factory` installs shared FMUX callbacks and the selected display backend. The Wayland
and X11 adapters each install their own window, event-loop, input and clipboard callbacks. If connecting to
Wayland fails in automatic mode, the factory resets the function pointers and installs X11.

The platform logic of `FMX.Platform.Linux` (forms, menus loop, text service, ...) stays Embarcadero's; FireLinux
implements what libfmux did:

| Unit | What it is |
|---|---|
| `FireLinux.Backend.Factory`, `FireLinux.Fmux` | Backend selection, FMUX dispatch and shared bitmap, dialog and OpenGL callbacks. |
| `src/Backends/Wayland` | Wayland FMUX adapter, compositor protocol, input, drag and drop, and the native surface service. |
| `src/Backends/X11` | X11 FMUX adapter and Xlib bindings for windows, XImage presentation, input and the ICCCM clipboard. |
| `src/Rendering`, `src/Dialogs` | Shared rendering, EGL contexts, Vulkan, D-Bus and file dialogs. |
| `FireLinux.VulkanCanvas` | FMX GPU canvas adapter for [ordinary forms and bitmaps](#vulkan-canvas-for-ordinary-fmx-forms), including partial repaints and direct path fills. |
| `FireLinux.Cairo`, `FireLinux.CairoApi` | FMX's default Linux canvas (`FMX.Canvas.Linux`) served by the FMUX canvas, text layout and bitmap codec functions on the system's cairo, Pango and gdk-pixbuf (loaded with `dlopen` on first use); contributed by [Hemul GM](https://github.com/HemulGM) |
| `FireLinux.Wayland.Platform` | The Wayland side, independent of FMX: connection and globals, outputs, the event loop (display fd + eventfd for wake-ups + timers + watched descriptors, `prepare_read`/`read_events` so other readers such as Vulkan WSI can share the display), `TWlWindow` (xdg_toplevel / xdg_popup, wl_shm double/triple buffering, frame callbacks, damage, scale, client-side decorations, export with xdg-foreign), pointer, keyboard (xkbcommon keymap, key repeat, compose/dead keys), cursors (cursor-shape-v1 or an Xcursor theme through libwayland-cursor), clipboard (wl_data_device) |
| `FireLinux.Dialogs`, `FireLinux.DialogTypes`, `FireLinux.Portal`, `FireLinux.DBus`, `FireLinux.FileDialog` | Dialogs behind a replaceable backend: file dialogs through the xdg-desktop-portal FileChooser (over a small D-Bus client in Pascal, no libdbus), FMX's own file dialog form when there is no portal, message dialogs and input queries with FMX's forms (see [Dialogs](#dialogs)); contributed by [Hemul GM](https://github.com/HemulGM) |
| `FireLinux.Wayland.Client`, `FireLinux.Xkb`, `FireLinux.Wayland.Cursor` | Bindings of libwayland-client, libxkbcommon, libwayland-cursor, loaded with `dlopen`: programs start without link-time dependencies and say what is missing |
| `src/Backends/Wayland/Protocols` | Delphi client bindings. Most have matching XML in [protocols](protocols). [XdgOutputV1](src/Backends/Wayland/Protocols/FireLinux.Wayland.Protocol.XdgOutputV1.pas) implements versions 1 and 2 of [xdg-output](https://wayland.app/protocols/xdg-output-unstable-v1). |
| `FireLinux.Menus`, `FireLinux.LegacyMenus` | Shared [main menu view and FMUX callbacks](#main-menus-on-wayland-and-x11). |
| `FireLinux.Keys` | XKB keysyms / evdev codes -> FMX virtual keys |
| `FireLinux.Wayland.Native` | `IFireLinuxNativeWindow`, the contract for GPU canvases (below) |
| `FireLinux.FontManager` | FMX application font registration and enumeration through Fontconfig and Pango |
| `FireLinux.FmuxLoad` | Calls `FMUX.Api.LoadLib` from `FMUX.Api`'s implementation uses, before FMX's units that call the FMUX functions initialize, whatever unit a program reaches first (the cycle `FMUX.Api` → `FireLinux.Backend.Factory` → FMX → `FMX.Platform.Linux` → `FMUX.Api` otherwise let `FMX.Platform.Linux` call `FmuxSetLog` while it was nil) |
| `FireLinux.Camera`, `FireLinux.V4L2`, `FireLinux.Camera.Pixels`, `FireLinux.Camera.Jpeg` | [Camera capture with V4L2](#camera-capture-with-v4l2) for both backends. |
| `FireLinux.Frame` | `IFireLinuxWindowFrame`, the contract for programs that draw their own title bar (below) |
| `FireLinux.SystemFont` | FMX's `IFMXSystemFontService`: the default font of `TFont` (GNOME's `font-name` through the settings portal, else fontconfig's `sans-serif`) |

**Painting on Wayland.** FireLinux submits raster frames as wl_shm buffers with damage information.
Frame callbacks pace repaints. Vulkan can also present directly to the compositor.

- **FMX's default canvas** uses `TFireLinuxCanvas`, a subclass of `FMX.Canvas.Linux.TLinuxCanvas` registered
  at application initialization for the built-in Linux canvas service. It calls the FMUX canvas functions
  (paths, fills, strokes, gradients, clips, bitmaps), text layouts and
  bitmap codecs. libfmux implemented them with cairo, Pango and gdk-pixbuf; `FireLinux.Cairo` does the same on the
  system's libraries. The paint context is a cairo context over the window's retained frame: FMX repaints only the
  damaged region, and each wl_shm buffer (they rotate, so a buffer holds an older frame) gets the regions that changed
  since its frame. Text is antialiased in grayscale (a Wayland client does not know the subpixel order of the screen).
  `TFireLinuxTextLayout` maps `TTextLayout.AddAttribute` ranges from UTF-16 to Pango byte offsets before measuring.
  Memo presentations can set colours, font families, sizes, weights, slant, stretch, underline and strikeout
  per range. Hit testing and rendering share the same layout. Explicitly creating the stock `TLinuxTextLayout`
  bypasses this support. Use `TTextLayoutManager.DefaultTextLayout` or `TextLayoutByCanvas` for the active canvas.
- **The Skia raster canvas** (`FMX.Skia`, `GlobalUseSkia := True`, `libsk4d.so` next to the program) gets the frame
  as its context, renders the window into an FMUX bitmap (plain memory) and copies it with `FmuxCanvasDrawBitmap`.
- **FMX GPU canvas** uses the Vulkan context for ordinary forms and bitmaps when
  [enabled at startup](#vulkan-canvas-for-ordinary-fmx-forms).
- **An external GPU canvas** that presents itself (for example FastCanvas using `VK_KHR_wayland_surface`)
  takes the window's `wl_surface` through [IFireLinuxNativeWindow](#ifirelinuxnativewindow-contract-for-gpu-canvases)
  and turns FireLinux's frames off for it; FireLinux keeps the window's viewport, geometry and decorations in step
  with the commits of the canvas's presenting thread.

## FMUX compatibility and logging

`FMUX.Api` exposes the FMXLinux 1.82 constants `ResName`, `LibName`, `LibVer`, `LibRev`,
`FMUX_INIT_NOWAYLAND` and `FMUX_INIT_NOBROADWAY` for source compatibility. The library
identifiers describe the original API. FireLinux has no Broadway backend. FMXLinux 1.82
passes `FMUX_INIT_NOWAYLAND` even in a Wayland session, so FireLinux uses
`FIRELINUX_BACKEND` for backend selection. Native window handles are XIDs or
`wl_surface` pointers. Code that expects GTK widgets must adapt to the selected backend.

On Wayland and X11, forms containing `TWebBrowser` can open with a blank browser area.
`FmuxIsWebViewInstalled` returns `True` to skip the FMXLinux 1.82 WebKit error dialog
during form creation. Both `FmuxCreateWebView` and `IWebKit2GTK.GetWebView` return
`nil`. FireLinux logs a warning once. Navigation can trigger the FMX pre-load
handler, but the placeholder loads no pages, runs no JavaScript and sends no
load completion events.

On both backends, `TMediaPlayer` and `TMediaPlayerControl` can be created and linked
without VLC. Setting `FileName` in code or in an FMX form keeps the player in
`TMediaState.Unavailable`. `FmuxMediaInstalled` returns `True` to skip the FMXLinux 1.82
installation dialog. `FmuxCreateMedia` logs a warning once and returns `nil`.
The placeholder does not open files or play audio or video.

`FmuxSetLog` replaces the process-wide diagnostic callback on either backend. The callback
has the signature `procedure(S: PChar); cdecl` and runs on the calling thread. Copy the text
during the call if you need to keep it. Each line starts with `FireLinux:` and the severity.
FMXLinux 1.82 installs a callback that writes to stdout. Calling `FmuxSetLog(nil)` restores
stderr. Recursive messages and messages whose handler raises an exception also go to stderr.
The callback can replace itself. A call already in progress may still finish on the old handler.

Set `FIRELINUX_LOG` before launch. Level 0 enables errors, 1 adds warnings (default),
2 adds debug messages and 3 adds input and frame traces.

## X11 fallback

The backend is chosen at startup, before FMX creates any windows:

| `FIRELINUX_BACKEND` | Behaviour |
|---|---|
| unset or `auto` | Prefer a reachable Wayland compositor; fall back to X11 if the transport or required compositor globals are unavailable. |
| `wayland` | Require Wayland; fail rather than fall back. |
| `x11` | Use X11 directly, including XWayland when `DISPLAY` points to it. |

```sh
./Hello                              # automatic selection
FIRELINUX_BACKEND=x11 ./Hello       # requires a working DISPLAY
FIRELINUX_BACKEND=wayland ./Hello   # Wayland only
```

X11 loads `libX11.so.6` on demand and uses `libxkbcommon.so.0` for Unicode/compose input.
Each window reuses its XImage until the device size changes. On a local display with a compatible 32-bit
pixel layout, Cairo, Skia and OpenGL can write directly into a private MIT-SHM segment through the existing
`libXext.so.6` binding. The display server has read-only access. FireLinux waits for an outstanding transfer
before reusing the buffer. Remote displays, incompatible visuals and rejected attachments fall back to
`XPutImage`. Set `FIRELINUX_X11_SHM=0` to force this fallback or `FIRELINUX_LOG=2` to check for
`X11: MIT-SHM` in the log.

For opaque top-level windows, FireLinux uses the X Present extension when available. It uploads
the frame to a reusable server pixmap and requests presentation at the next refresh. Further damage is
coalesced until both CompleteNotify and IdleNotify have arrived. On consecutive refreshes FireLinux
uses the server timestamps and the previous paint cost to pick up newer frames before submission.
The coalescing budget is a quarter of a refresh including painting. The event loop continues to
process input and timers during this interval. A missed refresh cancels the delay. Compositors
can still add latency, particularly under XWayland. Missing feedback triggers a fallback to direct uploads. Popups and transparent windows keep direct uploads. Set
`FIRELINUX_X11_PRESENT=0` to disable pacing independently of MIT-SHM. A debug log entry containing
`PresentPixmap` indicates that the server accepted the pixmap and event selection.

There is no dependency on libfmux or GTK, and a Wayland-only deployment does not need Xlib. Loss of a
display connection after startup does not migrate existing windows to another backend.

The X11 backend supports toplevels and popups, window-manager decorations, movement/resizing, maximize/minimize,
fullscreen requests, mouse/capture/wheel, keyboard shortcuts and compose, timers and main-thread wake-ups,
modal forms, clipboard with cross-process INCR transfers, and the existing dialogs. Portal
dialogs receive an `x11:<window-id>` parent. Incoming clipboard transfers are limited to 16 MiB and five seconds.

FMX form constraints are published in device pixels through `WM_NORMAL_HINTS` and refreshed
when the scale or limits change. A hidden form can change state without being mapped.
FireLinux requests activation through [EWMH](https://specifications.freedesktop.org/wm/latest-single/)
with the latest input timestamp. Without a window manager it can focus a viewable window
directly, unmap a minimized window and restore its geometry after fullscreen or maximization.

Transparent forms and popups use an ARGB32 visual with a matching colormap and image depth when a compositor
is present (`libXrender.so.1` validates the alpha format). Without a compositor, the Shape extension
(`libXext.so.6`) clips transparent padding; that fallback has binary transparency rather than soft shadows.

X11 publishes window icons with _NET_WM_ICON. XDND supports local drags and transfers of text and file lists to and
from other applications, including incremental transfers. Outbound XDND defaults to Copy. When IBus is selected
(for example with `XMODIFIERS=@im=ibus`), FireLinux connects to the daemon via D-Bus. XIM serves other input methods
and remains available when the direct IBus connection cannot be opened.

**Displays and HiDPI.** FireLinux queries active RandR 1.5 monitors over the existing Xlib connection.
The primary monitor comes first. The backend intersects each monitor with the desktop work area and
assigns straddling windows to the monitor with the largest overlap. If the server or Xlib lacks the
required interfaces, FireLinux uses the root screen as one display. Window rectangles describe the
client area. The default scale comes from the first valid setting in this order
— `FIRELINUX_X11_SCALE`, `GDK_SCALE`, `Xft.dpi` divided by 96, then 1.

Use monitor names from `xrandr --listactivemonitors` to override the default per monitor.
Names are case-sensitive. Values from 1 to 8 use a decimal point. Quote the list in the shell.

```sh
FIRELINUX_BACKEND=x11 FIRELINUX_X11_SCALES='eDP-1=1.5;HDMI-1=1' ./Hello
```

Unlisted monitors keep the default. FireLinux does not guess UI scale from physical dimensions.
It refreshes the layout on RandR and X resource changes. Moving a form with `SetBounds` uses the
target monitor's scale for its logical dimensions. For a move or resize reported by the window
manager, the server's pixel geometry determines the new logical size. Use `Form.Handle.Scale`
for the current window. `FmuxGetScreenScale` describes the primary monitor.
The external `IFireLinuxNativeWindow` API remains Wayland-only. FireLinux's built-in
Vulkan and OpenGL `TForm3D` renderers present to both X11 and Wayland.

**Custom title bars:** the X11 backend also provides the `IFireLinuxWindowFrame` contract (the GUID
is retained for compatibility with FMR Ribbon). It hides/restores WM decorations, reports active/maximized state,
and supports move, resize, minimize and maximize/restore. Modern WMs receive EWMH move/resize/state requests;
legacy WMs such as Xming use pointer-grab-driven move/resize and client-side maximize/restore. The WM menu is
advertised only when `_GTK_SHOW_WINDOW_MENU` is available. FMR Ribbon's Linux frame attaches to this service
automatically.

## Wayland displays and coordinates

FireLinux uses the compositor's logical positions and sizes from `xdg-output` when available.
For unscaled compositor layouts with integer HiDPI, FireLinux retains the output position
and reports the fullscreen size in surface units. The fallback uses `wl_output` geometry
and the rotated mode divided by its integer scale.
The display covering (0, 0) comes first. `wp_fractional_scale_v1` with a viewport takes
precedence over the preferred integer buffer scale. Otherwise the highest scale among entered
outputs determines the buffer size. Changes in the same event batch are combined before painting.

The most recently entered output identifies the window while it overlaps multiple displays.
A popup may inherit its parent's output until it receives an enter event. If the compositor
omits enter/leave events, the reported monitor can stay stale. This was observed with a
nested GNOME Shell 3.36 instance moving a normal window between two outputs.
A move with a resize or a transition to fullscreen delivered the missing output events.

Run `python3 tests/wayland-layout.py ./DesktopChecks` on Linux to check negative coordinates,
overlapping output membership, scale changes and unplug without a leave event.
The [fixture](tests/wayland-layout.py) starts its own Wayland socket.

**Coordinates.** Wayland clients do not know where their windows are. Every window keeps a virtual origin (what FMX
set with `SetWindowRect`); `ClientToScreen`/`ScreenToClient` and the screen positions of mouse events use it, so
FMX's own conversions stay consistent. Popups (combo box lists, popup menus — FMX forms with `FormStyle = Popup`)
become xdg_popups placed relative to their parent (the form of their placement target) and take the position the
compositor gives them.

**Work area and fullscreen.** When a surface belongs to a single output, FireLinux uses
the [configure_bounds](https://wayland.app/protocols/xdg-shell#xdg_toplevel:event:configure_bounds)
size as an estimate for that output. The rectangle starts at the output origin because
the hint carries no panel coordinates. An unknown size falls back to the full output.
Fullscreen requests name the entered output. Before mapping, the requested window origin
can identify the target output. The compositor makes the final placement decision.

**Activation, stacking and capture.** FireLinux uses [xdg-activation](https://wayland.app/protocols/xdg-activation-v1)
when available. It consumes the startup token once and associates subsequent requests with
the source surface and serial of a real input press when available. `BringToFront` and
`SendToBack` update the local order used for synthetic pointer events. Sending a focused
window back also requests activation of the next eligible application window. Normal forms,
stay-on-top forms and popups have separate layers. The compositor controls desktop stacking
and focus. Mouse capture redirects events delivered to the application's surfaces, using
virtual coordinates. It cannot intercept events sent to other applications.

Run [WindowManagementChecks](tests/WindowManagementChecks.dpr) with `FIRELINUX_PRIVATE_TEST=1`
on a private Xvfb without a window manager or a private Wayland compositor. The X11 test
moves the pointer. To check activation messages, cross-surface capture, output selection
and work area updates with a private Wayland socket, run
`python3 tests/wayland-protocol-checks.py ./WindowManagementChecks --wire`.

**Decorations.** With `zxdg_decoration_manager_v1` the compositor draws the title bar (KWin, sway). Without it
(WSLg, Weston, GNOME), or when the compositor answers "client-side" (sway with `border csd`), FireLinux draws
client-side decorations: a subsurface around the window with the title (rendered by FMX's canvas), minimize/maximize/
close buttons (those the window manager offers in `xdg_toplevel.wm_capabilities`: sway has neither maximize nor
minimize), moving, resizing at the edges and the window menu. FMX's form rectangle includes them, like a frame on
other platforms. `FIRELINUX_CSD=0` turns them off; a program can turn off both kinds for a window and draw its own
title bar ([IFireLinuxWindowFrame](#ifirelinuxwindowframe-for-programs-with-their-own-title-bar)). A press on the
title starts the compositor's interactive move only when the pointer is dragged past 4 pixels (as GTK does), so a
click or a double click stays the window's.

**Fonts.** FMX's default font (`TFont`, every control whose style names no family) is the desktop's
(`IFMXSystemFontService`; without it FMX falls back to "Tahoma", which Linux systems do not have: Skia then fell back
to "Ubuntu", Pango to fontconfig's default). In a GNOME session (`XDG_CURRENT_DESKTOP` lists GNOME) it is GNOME's
interface font, `org.gnome.desktop.interface font-name` ("Adwaita Sans 11"), read through the settings portal
(`org.freedesktop.portal.Settings`, `ReadOne` or the older `Read`, over the D-Bus client of the dialogs): the family
as fontconfig resolves it (a substitute when that family is not installed), the size converted from points to FMX's
device-independent pixels (11 pt = 14.7, as Windows reports its 9 pt message font as 12). Elsewhere, without a
portal (it is given 1.5 seconds) or with `FIRELINUX_PORTAL=0`, it is the desktop's sans-serif font as fontconfig
resolves it at FMX's default size of 12 (libfmux registers no such service: FMX used 12 there too).
`FIRELINUX_FONT="family[,size]"` overrides both.

## Clipboard and application fonts

On Wayland and X11, `IFMXExtendedClipboardService` supports text, images and custom MIME data. Use
`FmuxClipboardSetArray` to publish several representations in one operation. Images are published as PNG
and decoded using GdkPixbuf. Each transferred format is limited to 16 MiB, and clipboard images are limited
to 16 million pixels. Wayland needs a seat and an input serial to publish a selection to other applications.
A value copied before the first input is available within the process and is published on the next pointer or key event.

Use `TFontManager.AddCustomFontFromFile` or `AddCustomFontFromStream` to register fonts for the application.
Register separate Regular, Bold, and Italic files under the same family and select the face through the FMX
font style. FireLinux lists the family once. Cairo/Pango refreshes its font map after each new file.
The input stream may be freed after registration. Run clipboard and font operations on the FMX UI thread.

## Screenshots, cursor and generated input

All calls run on the FMX UI thread. `FireLinux.Desktop.CaptureWindow(Form)` returns a copy of the
last client frame in physical pixels, without the window frame. Direct 3D windows read pixels
from the resolved render target on demand. The call can return nil before the
first paint or when an external presenter owns the pixels. `FMX.Canvas.Linux.TakeScreenshot` captures
the desktop. The caller frees either returned TBitmap.

| API | X11 | Wayland |
|---|---|---|
| `FmuxTakeScreenshot` | XGetImage of the root window | [Screenshot portal](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Screenshot.html), nil on cancellation or failure |
| `FmuxGetCursor`, `FmuxGetDefaultCursor` | Application cursor ID or XFIXES image serial outside the client | Application theme cursor, including client-side resize cursors |
| `FmuxGetCursorBitmap` | Current XFIXES pixels and hotspot | First Xcursor theme frame and hotspot for the requested shape |
| `FmuxGenMouseMove/Down/Up/Wheel`, `FmuxGenKeyDown/Up` | XTEST on the connected X server | Local FMX dispatch by default, optionally a portal session |

Cursor identifiers are borrowed and opaque. Release raw FMUX screenshot and cursor bitmaps with
`FmuxBitmapDestroy`. Wayland does not report other applications' cursors. The compositor's theme,
scale and animation frame may differ from the client's. A hidden or unavailable cursor can return nil.

Coordinates are logical pixels. X11 applies the desktop scale. Local Wayland coordinates use the
virtual positions returned by `Form.ClientToScreen`. Local events go synchronously through the FMX
callbacks, respect modal windows, and keep a drag on the pressed window. They cannot move the system
pointer or provide a compositor input serial. Use 1/2/3 for left/middle/right or the FMUX button state
bits. Wheel arguments accept notch counts or multiples of 120. Positive Y scrolls up. FMXLinux only
consumes the vertical axis locally. Pass a virtual key with #0 for a shortcut, or a character for text.
Use matching down/up calls. X11 uses the current keyboard group and rejects unmappable characters.

For control outside the app on Wayland, explicitly request a [RemoteDesktop](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.RemoteDesktop.html)
session. The portal must also support [ScreenCast](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.ScreenCast.html)
monitor selection for absolute motion. The selected monitor supplies the coordinate system.
FireLinux does not read the video stream. Check the return value of each operation.

```pascal
if FireLinux.Desktop.BeginRemoteInput then
try
  if not FmuxGenMouseMove(120, 80) then
    Exit;
  if FmuxGenMouseDown(1) then
    FmuxGenMouseUp(1);
finally
  FireLinux.Desktop.EndRemoteInput;
end;
```

If permission is denied, skip the operation. After revocation, further events fail until
`EndRemoteInput`. `FIRELINUX_PORTAL=0` disables the two Wayland portal features. Neither backend
requires a new linked library.

## Camera capture with V4L2

Wayland and X11 share the same Delphi implementation of `FmuxCaptureDeviceEnum`, `FmuxStartVideoCapture`
and `FmuxStopVideoCapture`. Use `FMX.Media.TCameraComponent` on the main thread. Assign the handler
before setting `CameraComponentPreview.Active := True` and set it to `False` before closing the preview.

```pascal
procedure TMainForm.FrameReady(Sender: TObject; const ATime: TMediaTime);
begin
  CameraComponentPreview.SampleBufferToBitmap(ImagePreview.Bitmap, True);
end;
```

The process needs read/write access to the camera's `/dev/videoN` node. Enumeration filters out metadata,
codecs, inaccessible nodes and unsupported formats. The first matching node in numeric order is the default.
Use `TCaptureDeviceManager.Current` to select a specific video device. FMX Linux 1.82 caches the device list.
If a camera disconnects, FireLinux releases its buffers and stops delivery. FMUX has no disconnect callback,
so the component may still report active. Stop and restart capture after reconnecting at the same path.

The driver selects the actual size and frame rate. FireLinux requests the current mode first and negotiates
a supported pixel format if needed. The FMUX capture API has no resolution or frame rate parameter.
Capture uses the single-planar [V4L2 streaming API](https://docs.kernel.org/userspace-api/media/v4l/mmap.html)
or `read` on devices offering only the read/write interface. The worker converts padded rows to opaque BGRA and keeps only
the latest pending frame for the FMX thread. A frame handler can stop capture.

Supported inputs are YUYV, UYVY, NV12, NV21, YUV420, YVU420, GREY, RGB24, BGR24, BGR32, XBGR32,
ABGR32 and baseline MJPEG/JPEG, including frames without standard Huffman tables. The JPEG decoder is
adapted from RetroMul under MIT. Capture needs no extra multimedia libraries. Limits are 16,777,216
pixels and 128 MiB per input buffer. Multi-planar devices, Bayer data and H.264 streams are unsupported.

Build [CameraChecks](tests/CameraChecks.dpr) for Linux64 with `FIRELINUX_CAMERA_TEST` defined for the
simulated driver and FMX checks. Without this define it checks conversions and lists local devices.
Pass `--live` to that build to capture three frames twice from the default camera without saving images.
Select either backend with `FIRELINUX_BACKEND=x11` or `FIRELINUX_BACKEND=wayland`.

## Printing and PDF

Wayland and X11 share the same FMUX printer and Cairo PDF implementation. Direct export works without
a print server. Use `TLinuxCanvas.CreatePDF` from `FMX.Canvas.Linux`. Width and height are PDF points
(72 per inch). Call `NewPage` between pages in an active scene. The caller owns the stream. Free the
canvas before reading or closing the stream so Cairo can write the fonts and the cross-reference table.

```pascal
procedure WritePDF(var Output: TStream);
var
  Canvas: TLinuxCanvas;
begin
  Canvas := TLinuxCanvas.CreatePDF(Output, 595.276, 841.89);
  try
    if not Canvas.BeginScene then
      raise Exception.Create('Cannot start a PDF scene');
    try
      Canvas.Fill.Color := $FF123758;
      Canvas.FillRect(RectF(36, 36, 200, 92), 0, 0, [], 1);
      Canvas.NewPage;
      Canvas.FillText(RectF(36, 36, 500, 92), 'Page 2', False, 1, [], TTextAlign.Leading);
    finally
      Canvas.EndScene;
    end;
  finally
    Canvas.Free;
  end;
end;
```

For `FMX.Printer`, use `TPrintDialog`, `TPageSetupDialog` and the regular `Printer.BeginDoc`,
`Printer.Canvas`, `Printer.NewPage`, `Printer.EndDoc` or `Printer.Abort` sequence. The virtual
**Print to File** device is always available. To save without a dialog, select this device and call
`FireLinux.Printing.SetPrintOutputFile(FileName)` before the next job. A successful job replaces that
file atomically. `TLinuxPrinterDevice.AlwaysAskOutputFile := True` forces a save prompt.
Check `FireLinux.Printing.LastPrintError` after `EndDoc` because the FMXLinux wrapper ignores its result.

- The existing Cairo installation needs [PDF surface support](https://www.cairographics.org/manual/cairo-PDF-Surfaces.html).
  Pages retain text and vector graphics. Bitmaps are copied when drawn so their originals can be reused.
- System queues need CUPS and the client commands [lpstat](https://www.cups.org/doc/man-lpstat.html),
  `lpoptions` and [lp](https://www.cups.org/doc/man-lp.html) in PATH. FireLinux passes the finished PDF,
  queue, media, copies and collation as separate arguments. The commands run synchronously. Success means
  the spooler accepted the job. A printer's physical output and hardware margins depend on the driver.
- Page setup edits portrait paper margins in millimetres. Paper enumeration and custom sizes use inches.
  The built-in list covers 14 common sizes, filtered by recognised CUPS PageSize names where available.
  FMXLinux uses 300 dpi for the printable canvas. Its `Printer.Copies` getter always returns 1.
  Use the print dialog for multiple copies and render the selected range in your own `TPrinter` loop.
  `FmuxPrinterRun` handles a one-based range for its callback. The separate `TPrinterSetupDialog`
  is disabled in FMXLinux 1.82 and never calls FMUX.

## Touch, gestures and hints

FireLinux receives touchscreen events through [wl_touch](https://wayland.freedesktop.org/docs/html/apa.html#protocol-spec-wl_touch)
on Wayland and [XInput 2.2](https://www.x.org/releases/current/doc/inputproto/XI2proto.txt) on X11.
The X11 backend uses the existing Xlib connection. Mouse and keyboard input remain available without XI2.
Contacts stay with the original client window and use FMX logical coordinates. A single tap produces a click
on release. Cancelling a sequence closes the contacts without clicking, since FMUX has no separate cancel event.

Set a control's `Touch.InteractiveGestures` and handle `OnGesture`. The recognizers support Pan, Zoom,
Rotate, LongTap, TwoFingerTap, PressAndTap and DoubleTap. Each window tracks its own registrations.
One continuous gesture wins per movement. FMXLinux 1.82 forwards four continuous gestures, so
FireLinux also dispatches the three discrete tap gestures to the enabled FMX control under the finger.
These gestures use touchscreen contacts. Trackpad gestures and touch window dragging are outside this path.

Set `Hint` and `ShowHint` as usual. After 500 ms of hovering, a wrapped Pango hint appears inside the
client area. It takes no focus. This overlay needs a writable FireLinux frame. An application that presents
directly to an external Vulkan surface draws its own overlays.

## Desktop files and URLs

Both Wayland and X11 use `FireLinux.Shell`. `FmuxOpenFile` accepts an existing local file or directory.
`FmuxOpenUrl` expects a URI with a scheme, such as `https:` or `mailto:`. FireLinux passes the absolute
path or URI as a single argument to `gio open` without invoking a shell. If the process cannot start,
it tries `xdg-open`. Both procedures return without waiting for the viewer. A later error from the
desktop handler does not trigger a second launch.

`FmuxGetFileType` returns a borrowed MIME string valid until shutdown. FireLinux reads the XDG
[shared MIME database](https://specifications.freedesktop.org/shared-mime-info/latest-single/) on first use
and checks up to 64 KiB of content for unknown or ambiguous names. `FmuxGetFileIcon` returns a square
FMUX bitmap (1–1024 pixels per side). Release it with `FmuxBitmapDestroy`. Both queries return `nil`
for missing paths and directories. Icon lookup uses GTK 3 or KDE settings, inherited themes and generic
icons. Set `FIRELINUX_ICON_THEME` before the first lookup to override the theme. PNG, SVG and XPM support
depends on the installed GdkPixbuf loaders. Without a usable icon the result is `nil`.

## Dialogs

`TOpenDialog`, `TSaveDialog` and `SelectDirectory` (FMX calls `FmuxFilesDialog`) and FMX's synchronous message
dialogs (`FmuxMessageDialog`) go to a **dialog backend** (`FireLinux.Dialogs`, `IFireLinuxDialogBackend` in
`FireLinux.DialogTypes`). The default one:

- **File dialogs through xdg-desktop-portal** (`org.freedesktop.portal.FileChooser`, the desktop's own dialog: GNOME,
  KDE, GTK), over a private connection to the session bus made by a small D-Bus client in Pascal
  (`FireLinux.DBus`: Unix socket, SASL EXTERNAL, the wire format; no libdbus). Filters, the chosen filter, the
  initial folder and name, multiple selection, folders (FileChooser version 3) are passed on. The program's window is
  exported with **xdg-foreign** (`zxdg_exporter_v2`) and named as the dialog's parent (`wayland:<handle>`), so the
  compositor keeps the dialog above it (GNOME, KWin, sway have it; without it the parent is ''). While the dialog is
  open the program's loop goes on (painting, timers, threads: the bus socket is one more descriptor of the event
  loop's poll) and its windows take no input, as under a modal form. When the program ends meanwhile, its request is
  closed and the dialog goes away.
- **FMX's own file dialog** (`FireLinux.FileDialog`, an FMX form: folders and files with the filter, hidden files,
  new folder, the location typed, multiple selection, overwrite question) when there is no portal: no session bus,
  no xdg-desktop-portal, no FileChooser in it, folder selection with FileChooser before version 3, or
  `FIRELINUX_PORTAL=0`. The fallback is immediate when the portal is not there (the bus says so); a portal that does
  not answer is given 5 seconds.
- **Message dialogs** with FMX's own dialog form, as before.

Another backend replaces it (for example own forms), and then also serves `TDialogService` (message dialogs and input
queries, synchronous and asynchronous); `nil` restores the default:

```pascal
uses FireLinux.Dialogs, FireLinux.DialogTypes;

type
  TMyDialogs = class(TFireLinuxDialogBackend)
  public
    function FileDialog(const Request: TFireLinuxFileDialogRequest; out Files: TArray<string>;
      var FilterIndex: Integer): Boolean; override;
  end;

SetFireLinuxDialogBackend(TMyDialogs.Create);
```

Limits: FMX reads the result of `FmuxFilesDialog` from a buffer of 1024 characters, so a multiple selection keeps
the names that fit (a warning in the log names how many); `GetFireLinuxDialogBackend.FileDialog` has no such limit. The
portal's dialogs ask before overwriting whatever `ofOverwritePrompt` says (GTK and KDE always do). Under GNOME
50 the portal's file dialog is Nautilus (xdg-desktop-portal-gnome hands it over), which refuses to run as root.

## Requirements

- Delphi 13 (RAD Studio 37.0) with the Linux platform (Enterprise/Architect) and precompiled FMX for Linux
  units compatible with the FMX Linux 1.82 ABI. Configure the Linux64 SDK and the platform library path
  in RAD Studio. The build uses this repository's `src/FMUX.Api.pas`.
- Use the X11 libraries listed [above](#x11-fallback) or a Wayland compositor with
  `wl_compositor`, `wl_shm` and `xdg_wm_base`. Wayland uses libwayland-client0 and libxkbcommon0.
  Install libwayland-cursor0 for cursors on compositors without cursor-shape-v1.
- The default canvas uses Cairo, Pango, pangocairo, gdk-pixbuf, fontconfig and installed fonts.
  On Debian or Ubuntu the relevant packages include `libcairo2`, `libpango-1.0-0`,
  `libpangocairo-1.0-0` and `libgdk-pixbuf-2.0-0`. For Skia, deploy `libsk4d.so`
  from `$(BDS)\Redist\linux64` next to the executable. FireLinux requires neither GTK nor libfmux.
- Desktop file dialogs use a session bus and xdg-desktop-portal with a FileChooser backend such
  as xdg-desktop-portal-gnome, -kde or -gtk. FMX provides a fallback dialog.

## Building Hello

Run MSBuild from a RAD Studio command prompt at the root of this checkout.

```bat
msbuild samples\Hello\Hello.dproj /t:Build /p:Platform=Linux64 /p:Config=Release
msbuild samples\Hello\Hello.dproj /t:Build /p:Platform=Linux64 /p:Config=Debug
```

Copy `samples/Hello/Linux64/Release/Hello` or the Debug executable to a Linux desktop and
give it execute permission. Run each command in a session with the corresponding display available.

```sh
FIRELINUX_BACKEND=wayland ./Hello --selftest
FIRELINUX_BACKEND=x11 ./Hello --selftest
```

## Using it in a project

1. Use the Linux64 unit paths from [Hello.dproj](samples/Hello/Hello.dproj). They include
   `src`, `src/Backends/Wayland`, `src/Backends/Wayland/Protocols`, `src/Backends/X11`, `src/Rendering` and `src/Dialogs`.
   If the .dpr lists `FMUX.Api` explicitly, point that entry to `src/FMUX.Api.pas`.
2. That is all for FMX's default canvas (cairo). For the Skia canvas instead, in the .dpr:

   ```pascal
   uses
     System.StartUpCopy, FMX.Forms, FMX.Types, FMX.Skia, MainForm in 'MainForm.pas';
   begin
     GlobalUseSkia := True;
     Application.Initialize;
     ...
   ```

Put FireLinux sources before package copies of `FMUX.Api` and rebuild all units when changing backends
at build time.

Delphi 13.2's precompiled Linux64 `FMX.Filter.o` already contains its own `CLOUDS` texture. If you
rebuild `FMX.Filter.pas` from source, include `src` in the resource search path to use the supplied
`FMX.Filter.res`. Its WPFFx texture is licensed separately under the
[Microsoft Public License](THIRD_PARTY_NOTICES.md).

## Vulkan canvas for ordinary FMX forms

Set `FIRELINUX_CANVAS=vulkan` before `Application.Initialize` to select `FMX.Canvas.GPU` for
`TForm` and `TBitmap`. The built-in Linux canvas service uses Cairo by default and with
`FIRELINUX_CANVAS=cairo`. A separate canvas service such as Skia keeps its own selection.
The printer canvas stays on Cairo.

```sh
FIRELINUX_BACKEND=wayland FIRELINUX_CANVAS=vulkan ./Hello
FIRELINUX_BACKEND=x11 FIRELINUX_CANVAS=vulkan ./Hello
```

The GPU canvas requires the Vulkan context. The automatic 3D selection can fall back to OpenGL,
in which case ordinary forms stay on Cairo. Set `FIRELINUX_3D_BACKEND=vulkan` to require Vulkan.
Keep the context selection fixed after initialization. With `FIRELINUX_LOG=2`, check for
`2D canvas: Vulkan, Pango` and [window presentation](#window-presentation) messages.

- On Wayland and X11, the canvas retains the form image and redraws the bounding rectangle of
  pending FMX updates. The render area, clears and scissor use the same physical pixel bounds.
  The first paint, a resized target and full invalidations require the entire client area.
  Opaque windows copy the retained image to the acquired swapchain image. Popups, transparent
  forms and drivers without WSI read back the updated region and compose a complete raster frame.
  This optimization applies to ordinary forms. A `TForm3D` still renders the full scene.
- The Vulkan fragment shader estimates pixel coverage for circular corners, circles,
  solid lines and mitered rectangular outlines. Solid and gradient rounded rectangles
  share the same coverage calculation. Thin outlines use the difference between outer
  and inner coverage. This works without MSAA and also with the normal FMX sample count.
  `HighPerformance` skips this calculation. General paths, unequal corner radii,
  nonuniform scaling, dashed strokes and bitmap brushes use the FMX geometry path.
- FMX effect layers such as `TRasterEffect` create a bitmap while painting the parent.
  In Vulkan, a fresh bitmap canvas with `SystemDefault` inherits the quality of the active
  canvas on that thread at creation. This includes other blank bitmaps first rendered
  inside a scene. Nested layers inherit from their immediate parent. `HighQuality`
  requests 4× MSAA subject to device support. Explicit quality settings and existing
  pixel data take precedence. Cached canvases keep their quality until recreated.
- Simple solid and gradient paths can skip stencil passes if their triangle fan has no overlaps.
  Complex contours, including holes, keep the FMX stencil path. Adjacent compatible triangle
  draws can share a batch while preserving paint order.
- Pango handles shaping, layout and hit testing. A shared 1024 × 1024 Vulkan atlas stores
  glyph masks by Pango font, glyph ID and scale. Cairo rasterizes each new mask once.
  Vulkan uploads only its tile and applies color and opacity when drawing. When the atlas
  fills, the current layout falls back to a bitmap and the next layout starts a new atlas.
  Attributed, underlined and struck-through text uses the per-layout bitmap path, as do
  missing glyphs and glyphs flagged as color by Pango.
  FireLinux registers its Pango layout for the Vulkan canvas adapter. The adapter delegates
  context creation, bitmap handles and nested drawing to the FMX GPU canvas.
- GPU and Cairo output can differ in antialiasing and stroke colors. Measure on the target
  system. Compare full invalidations and local updates separately. A Vulkan device without
  WSI also incurs readback and raster presentation costs.

Run [Form3DChecks](tests/Form3DChecks.dpr) with `--require-vulkan --require-canvas` and
[CairoChecks](tests/CairoChecks.dpr) with `--require-canvas` in the Vulkan canvas environment.
Repeat with `FIRELINUX_GPU_PRESENT=0` to test raster output. For a slower partial frame,
add `--stress-damage` to the Form3DChecks command. It adds overdraw before clearing the
test image and compares the partial update with a full repaint. On X11 use
`FIRELINUX_X11_SCALE=1.5` for fractional scaling. The test pumps events until a new
paint has run and `TVulkanContext.WindowReadbackPending` is false. This checks that the
client frame is available for capture, without waiting for physical screen refresh.

The text test changes the tint over five scenes, checks that warm glyphs require no new uploads, then reads the
last frame. `VulkanDevice.Counters` exposes cumulative submissions, synchronous
submissions, upload counts and bytes, atlas tiles, draws and graphics pipeline binds.
`DirectFans`, `StencilDraws`, `MergedDraws`, `PartialFrames` and `RenderPixels` track direct path
fills, stencil-enabled draws, batches merged by the Vulkan context, partial frames and the
total render area of ordinary form paints. The FMX helper can already combine primitives
before they reach the GPU context. `AnalyticShapes` counts shapes using fragment coverage.
The edge tests in `CairoChecks` exercise fractional placement, translucent outlines, round
corners, circles and hairlines on both canvases.
Synchronous submissions exclude waiting for a previously submitted slot to be reused.

## 3D rendering on Wayland and X11

FireLinux defaults to Vulkan for `TForm3D` and `TViewport3D`. Initialization is lazy.
If the Vulkan loader or device cannot initialize, the default selection tries the
FMXLinux OpenGL renderer before FMX allocates its global 3D resources. The 2D
canvas remains unchanged. The Hello demo's 3D tab shows a textured cube and lit sphere.

```sh
./Hello --tab=3d
./Hello --tab=3d --3d=opengl
FIRELINUX_3D_BACKEND=vulkan ./Hello --tab=3d
```

`FIRELINUX_3D_BACKEND` accepts `auto` (default), `vulkan` (require a Vulkan device)
and `opengl` (use this for raw GL calls or GL-specific shaders). Applications can also
call `FireLinux.Vulkan.RegisterVulkanContext` or `RegisterOpenGLContext` after
`Application.Initialize`, before creating any forms, materials, textures or contexts.
Switching renderers while resources exist is unsupported.

### Window presentation

An opaque top-level `TForm3D` or `TForm` with the Vulkan canvas uses the native window
directly when supported.
FireLinux avoids a round trip through a CPU bitmap on each such frame.

- Vulkan renders into a persistent image, resolves MSAA if needed and copies the
  image on the GPU into a FIFO swapchain. `FireLinux.VulkanWSI` handles Wayland
  surfaces, Xlib surfaces, resize and out-of-date images. FireLinux calls
  `XInitThreads` before opening its X display for [Vulkan WSI](https://docs.vulkan.org/spec/latest/chapters/VK_KHR_surface/wsi.html).
- OpenGL blits the resolved FBO texture to the EGL window and calls `eglSwapBuffers`.
  Wayland uses the [Wayland EGL window ABI](https://raw.githubusercontent.com/wayland-mirror/wayland/main/egl/wayland-egl-backend.h).
  `FireLinux.OpenGL` uses the system `libEGL.so.1` and `libGL.so.1`, desktop
  compatibility GL, `EGL_KHR_surfaceless_context` and the Wayland or X11 EGL platform.
  Main and worker contexts share textures. Join worker threads before shutdown.

Unavailable window presentation, transparent windows and popups use the raster path
with the selected renderer. Set `FIRELINUX_GPU_PRESENT=0` to force this path. An
embedded `TViewport3D` still needs BGRA readback for composition with Cairo controls.
`CaptureWindow` and explicit `CopyToBits` also request pixels. Driver and compositor
copies depend on the system. With `FIRELINUX_LOG=2`, look for `3D backend`,
`Vulkan WSI:`, `OpenGL: EGL window` and `Vulkan: allocate readback`.

For raster OpenGL forms, two pixel pack buffers (PBOs) can overlap readback with
rendering. The event loop polls fences and drains the last frame. A full queue or a
failed transfer falls back to synchronous readback. PBOs may add a frame of latency.
Hardware drivers with `GL_ARB_sync` and the required functions use them by default.
`FIRELINUX_GL_PBO=1` also enables them on supported software renderers.
`FIRELINUX_GL_PBO=0` forces synchronous readback. With `GL_MESA_pack_invert` and
matching dimensions, the driver can return top-down BGRA pixels.

### Vulkan rendering

`TVulkanContext` uses Vulkan 1.0 via `libvulkan.so.1`. Indexed triangles, lines and
points support 16/32-bit indices. Stock color, texture and light materials support
camera/model transforms and up to eight directional, point or spot lights. The
renderer supports premultiplied blending, depth/stencil, color masks, culling,
scissor, nearest/linear filtering, generated mipmaps and two/four-sample MSAA
subject to device and format limits. Render targets can be sampled across contexts
after `EndScene`. Sampling the active render target raises an error.

Textures use premultiplied BGRA. Each draw can sample up to three textures in
descriptor set 0. Bindings 1, 2 and 3 accept `texture0`, `texture1` and `texture2`
respectively. FMX filter names for the same slots are `Input`, `Target` or
`Original`, and `Second` or `Back`. Each slot uses its own filtering settings.
Set textures and parameters after selecting the shaders for the draw.

Vulkan supports the 11 shader names in RAD Studio 13's `FMX.Materials.Canvas`.
The [viewport vertex shader](shaders/viewport.vert) transforms positions and
passes through color and UVs for `solid.fvs`, `cnv_texture.fvs` and `gradient.fvs`.
The [canvas fragment shader](shaders/canvas.frag) handles solid fills, tinted
textures and linear or radial gradients with two, three or four stops.
Colors from `TCanvasHelper` and gradient materials are already premultiplied.
FireLinux keeps Cairo as the default 2D canvas.

When using `TCanvasHelper` directly, call `Flush` before changing only the gradient
style. RAD Studio 13's `TGradient.Equal` ignores the style and can batch a linear
and radial fill together. The Linux OpenGL context in FMXLinux 1.82 also reads
packed BGRA vertex colors as RGBA, swapping red and blue in fills and tints.
Vulkan preserves the color supplied to the helper.

Vulkan implements all 61 filters in the RAD Studio 13 FMX filter manager.
The 38 [image filters](shaders/filter.frag) and 23 [transitions](shaders/transition.frag)
use separate SPIR-V modules loaded on demand.

| Group | Filters |
| --- | --- |
| Geometry | AffineTransform, PerspectiveTransform, Crop |
| Distortion and tiling | BandedSwirl, Bands, Magnify, Pinch, Ripple, SmoothMagnify, Swirl, Wave, Wrap, Tiler |
| Style | Emboss, GlowFilter (including menu shadows), InnerGlowFilter, PaperSketch, PencilStroke, Pixelate, ReflectionFilter, Sepia, Sharpen, Toon |
| Blur | GaussianBlur, BoxBlur, DirectionalBlur, RadialBlur |
| Color and composition | ColorKeyAlpha, Invert, MaskToAlpha, Monochrome, Bloom, Gloom, Contrast, HueAdjust, Fill, FillRGB, NormalBlend |

Geometry filters use the output sizes calculated by FMX. Crop follows the Linux
OpenGL filter's bottom-up Y convention. Automatic backend selection does not
switch renderers for individual effects.

The following transition names use the FMX `Transition` suffix. Set `Input`,
`Target` and `Progress` (0 to 100) for all except Swipe.

| Group | Transitions |
| --- | --- |
| Color and sampling | Blur, Bright, Fade, Pixelate, Saturate |
| Wipes and distortion | BandedSwirl, Blind, Circle, Line, Magnify, Ripple, Slide, Swirl, Wave |
| FMX noise texture (`Second`) | Blood, Crumple, Dissolve, Drop, RotateCrumple, Shape, Water, Wiggle |
| Page turn | Swipe |

`SwipeTransition` uses the `SwipeFlatTransition.fps` shader. Set `MousePoint`,
`CornerPoint` and `Deep` to position the fold. The third texture, `Back`,
provides the reverse side of the page. At the exact center of a radial
transition Vulkan uses a zero direction to avoid division by zero.

Use `RegisterVulkanShader` before first use of a custom shader. Binding 0 keeps
the std140 uniform block in `shaders/viewport.*` and appends 16 optional vec4
slots after the eight lights. The three-argument overload takes the pixel shader,
SPIR-V and slot names. Each empty name after a parameter reserves another vec4
for it. For example, `['Transform', '', '', '', 'Weights', '', 'Bias']` maps
a matrix, a pair of vectors and a single vector. Pass values by name with
`SetShaderVariable`. See [the test shader](tests/VulkanBindings.frag) and
[its material](tests/VulkanChecks.dpr).

Unsupported shader names and formats raise errors. Keep scene and material updates
on the UI thread. Each context has two slots for draw buffers, descriptor sets and
retained images. The graphics queue receives pending texture transfers and drawing
commands together. Compatible canvas contexts share graphics pipelines. Consecutive
draws with unchanged uniforms, images and samplers reuse their descriptor binding.
Small canvas draws can also share the same vertex and index buffer when the pipeline and
scissor match. Clears, readbacks and render pass boundaries flush pending geometry.

WSI presentation waits on a semaphore associated with the acquired image. Ordinary
offscreen scenes, WSI frames and raster frames return from `EndScene` without waiting
for their own fence. Raster windows have a transfer buffer per slot. The display loop
polls for the oldest completed copy, including the last frame after animation stops.
This can add presentation latency. Window capture on the raster path reads the last
delivered frame. The CPU waits when reusing an occupied slot, releasing resources
or explicitly reading pixels. Large upload batches can also force a synchronous
drain to limit staging memory. Two slots allow CPU and GPU work to overlap.
They do not imply concurrent writes to the same render target.

### Checking 3D output

Run [Form3DChecks](tests/Form3DChecks.dpr) on each backend for rotation, captures,
hide/show, a second window, MSAA changes and resize. With `--require-vulkan --no-capture`
check the WSI log and absence of readback allocations. [VulkanChecks](tests/VulkanChecks.dpr)
and [OpenGLChecks](tests/OpenGLChecks.dpr) exercise the individual renderers.

[DesktopChecks](tests/DesktopChecks.dpr) checks orientation, resize and isolated color
changes. Use `--fullscreen` under a window manager. Add `--dual` on X11 with two
side-by-side monitors and `--second` to require fullscreen on the second output.
For adjacent 1024×800 X11 monitors named LEFT and RIGHT, test a round trip between
100% and 150% with
`FIRELINUX_BACKEND=x11 FIRELINUX_X11_SCALES='LEFT=1;RIGHT=1.5' ./DesktopChecks --dual --mixed`.
On Wayland, use `--compositor-move` and move the window through the compositor after
the resize. Add `--hidpi` for a move and resize to 380×232 on a 200% output.

## IME and CJK input

`FireLinux.Wayland.TextInput` binds `zwp_text_input_manager_v3` (interface version 1), follows its seat/surface focus,
and enables input when an editable FMX control gains focus. Preedit, committed text and surrounding deletion
are buffered until `done`; control changes discard old responses, while stale serials within one session apply
text without prematurely publishing a new state. The FMUX start/change/commit callbacks update FMX composition.
`TEdit` and `TMemo` supply surrounding text, selection and the actual caret rectangle in logical surface units.
UTF-8 indices are converted to UTF-16 safely, with a 4000-byte surrounding window. State updates reflect text,
caret movement and scrolling. Standard FMX disables IME for password fields; no password surrounding text is sent.
Read-only and disabled-IME controls do not enable the protocol. No new runtime binary library is required.

FireLinux prefers text-input-v3 and falls back to text-input-v1 when the compositor only offers v1,
as older WSLg does. The v1 transport uses the current keyboard focus, commit-state serials, surrounding
text, preedit, committed text, byte-based deletion and IME key events. Both transports require an input
method integrated with the compositor. XKB compose remains available without either protocol. Pango
renders CJK glyphs independently of the input method.

The standard styled `TEdit` and `TMemo` render the caret and segment decorations inside the preedit.
Wayland v1 supplies segment styles, and v3 supplies a cursor or selection range. Both can hide the preedit
caret. On X11, FireLinux receives the original preedit caret offset and segment styles directly from IBus.
Other XIM input methods can supply this information through client-side preedit callbacks.

## Main menus on Wayland and X11

Both backends use `FireLinux.Menus`, an `IFMXMenuService` adapter that renders a standard `TMainMenu` tree
inside the application window with an FMX `TMenuBar`. Submenus use X11 popup windows or Wayland
`xdg_popup` surfaces. KDE global menus require separate appmenu/D-Bus integration.

Keep using streamed `TMainMenu` and `TMenuItem` components. The application tree retains its identity and ownership:
the visual projection forwards clicks to the original items, so Action, OnClick and AutoCheck execute once.
Nested menus, separators, Enabled/Visible, checked/radio groups, images and shortcuts are reflected in the view.
Captions/state update live; structural changes made inside an open menu are rebuilt after its popup loop closes.
F10 opens or closes the menu. Alt+V opens a menu captioned `&View`. Arrows, Home/End, Enter/Space, Escape
and command shortcuts work inside the popup. Left or Escape returns from a submenu to its parent item.
On Wayland, keyboard-opened popups keep keyboard focus on the owner and do not request a pointer grab.
Layout uses a streamed `TFrame` with `Align = MostTop`, reserving a 32-unit row above the
form's other aligned controls. The frame and its menu bar are defined in `FireLinux.Menus.fmx`.

The service is installed by the standard `Application.Initialize` chain, after the stock platform services and
before forms cache their menu service. Both backends import the menu adapter. `InstallWaylandMenuService`
is also available explicitly for custom application startup. Existing `TMenuBar` and `TPopupMenu`
controls continue to use FMX.

The [legacy adapter](src/FireLinux.LegacyMenus.pas) supports direct calls from FMX Linux 1.82.
On the UI thread, call `FmuxCreateMainMenu` for the live FMX window. Create items with
`FmuxCreateMenuItem` and add them with `FmuxMenuAddItem`. Use `FmuxCreateMenu` for each submenu
and attach it to an added item with `FmuxSetSubmenu`. Passing a nil submenu detaches it.
`FmuxUpdateMenuItem` copies the caption, shortcut, visibility, check/radio state and callback
and returns the same opaque item handle. Callback data belongs to the caller and must remain
valid while installed. Recreating the main menu or destroying the window invalidates its handles.
Use the normal `TMainMenu` service for actions, images and other properties outside the FMUX record.

[LegacyMenuChecks](tests/LegacyMenuChecks.dpr) tests the six calls and the stock
`TLinuxWindowHandle.CreateMainMenu` path. Compile the test programs with the same Linux64 unit
and resource paths as Hello.

[MainMenuChecks](tests/MainMenuChecks.dpr) exercises the service on both backends. On an isolated test display,
set `FIRELINUX_PRIVATE_TEST=1` and pass `--backend-keys` to test keyboard routing via FMUX. X11 needs XTEST.
For a nested Weston on a private X server, run the Wayland client with `--weston-keys <private-X-display>`
to send keys through Weston and exercise `wl_keyboard`. These modes generate input and should only be used
on private test displays.

## Drag and drop

Drag/drop uses `wl_data_device`, with no GTK or additional binary dependency. Receive `text/plain` (UTF-8)
and `text/uri-list` through normal FMX `OnDragOver`, `OnDragDrop`, `OnDragEnter`, `OnDragLeave` events.
An `OnDragOver` handler accepts a target by setting `Operation` to `Copy` or `Move`; otherwise the drop is rejected.
URI lists support multiple local files, percent-encoded Unicode paths and comments. Remote file hosts, NUL,
invalid URI escapes and malformed UTF-8 are rejected. Files are passed as paths; the application performs any
file copy/move itself. `Link` and `Ask` are not offered.

Outgoing drags use the registered `IFMXDragDropService.BeginDragDrop(Form, DragObject, Bitmap)` or FMX automatic
drag mode. This service preserves `Source`, `Files` and `TValue` for drags between this process's controls/windows;
automatic drags also read the source's `Data`. Both backends export strings, file lists or the explicit
MIME offers carried by `TFireLinuxDragData` in `TDragObject.Data` from `FireLinux.DragFormats`.
Set `Formats` to MIME names and byte payloads. Incoming drags prefer a file list or plain text if offered.
For other MIME types, the first supported offer is delivered as `TFireLinuxDragMime` in `TDragObject.Data`.
Use `SetFireLinuxDragMimePreferences` on the UI thread to prefer specific MIME types over files and text.
Application objects remain available for in-process drags. The optional bitmap is displayed as a drag icon
(up to 512 × 512 pixels). `OnDragEnd` runs once on finish/cancel, unless the source is destroyed.

An outgoing `TFireLinuxDragData` can specify `Actions` and a `Finished` callback. The callback receives
the negotiated operation or `None` on cancellation. For Xdnd v5, Shift requests Move and Ctrl+Shift
requests Link when offered. Older Xdnd peers use Copy. Wayland negotiates Copy or Move; core
`wl_data_device` has no Link action. Code that moves data must do so only after successful completion.

Start from a live pointer press: Wayland refuses a keyboard serial or a programmatic drag without a grab.
Incoming drags support data-device versions 1–3; outgoing drags require v3 for reliable `dnd_finished` notification.
Pipe reads/writes run asynchronously in the event loop, including transfers larger than the pipe capacity.
Receives are limited to 64 MiB, with a 10-second inactivity timeout. Clipboard and drag sources are separate.
WSLg interoperability with Windows applications depends on its compositor/RDP implementation.

## IFireLinuxNativeWindow (contract for GPU canvases)

A GPU canvas (FastCanvas on Vulkan) creates its own `VkSurfaceKHR` for a window with
`vkCreateWaylandSurfaceKHR(wl_display, wl_surface)`. FireLinux registers, when it connects (in `FmuxInit`, during
the initialization of `FMX.Platform`), an FMX platform service:

```pascal
type
  IFireLinuxNativeWindow = interface
    ['{B04A2FBC-1322-42BC-98A6-D526A7854F2C}']
    function GetWaylandDisplay: Pointer;                                   // wl_display*
    function GetWaylandSurface(const AHandle: TWindowHandle): Pointer;     // wl_surface*, nil if not an FireLinux window
    function GetBufferSize(const AHandle: TWindowHandle): TSize;           // buffer pixels = client size x scale
    function GetScale(const AHandle: TWindowHandle): Single;               // buffer pixels per logical pixel
    procedure SetExternalPresentation(const AHandle: TWindowHandle; const AValue: Boolean);
  end;
```

A library that must not depend on FireLinux declares the same interface (same GUID, same methods in the same order,
same signatures; Delphi's default calling convention) and asks with
`TPlatformServices.Current.SupportsPlatformService(IFireLinuxNativeWindow, Svc)` (`samples\Hello` does exactly
that). Never change this declaration; extensions get a new interface with a new GUID. The rules:

- The `wl_surface` is the window's content surface: it lives as long as the FMX window handle (also across
  hide/show; popups get new xdg_popup objects at each show, the surface stays). Its size is the client area — the
  client-side decorations are a separate subsurface.
- `GetBufferSize`/`GetScale` change on resize and scale changes; FMX resizes its canvas then (form resize, and
  `TScaleChangedMessage` for scale changes).
- `SetExternalPresentation(Handle, True)`: FireLinux keeps calling FMX's paint (the canvas renders and presents in
  `EndScene` or later, from a thread of its own), but stops attaching its own wl_shm frames. The surface gets a
  `wp_viewport` (where the compositor has `wp_viewporter`, all tested ones do) whose destination is the window's
  logical size, with buffer scale 1: a buffer of any size the presenter commits is valid and fills the window (a
  frame painted before a resize or a scale change; without the viewport an odd-sized buffer at buffer scale 2 would
  be a protocol error). FireLinux still owns the viewport, the window geometry and the decoration subsurface; that
  state is double-buffered and takes effect with whichever commit of the presenter (`vkQueuePresentKHR`) comes next.
  So that any such commit is valid for the configure acknowledged before it, FireLinux sends that state right next
  to the acknowledgement, before FMX hears of the configure (into maximized or fullscreen the new geometry first, out
  of it the acknowledgement first: Weston raises `invalid_surface_state` when a maximized window's geometry is not
  the configured size), and again before every paint. There are no frame callbacks of FireLinux then: FMX paints
  when it invalidates (its animations and timers), the presenter paces its own frames.
- The window counts as mapped (its popups are made, `CanParentPopups`) once the first paint after it was shown has
  returned: the presenter should have committed that frame by then (FastCanvas waits until its first frame of a
  window is presented).
- Before FireLinux unmaps a window (FMX hides the form: `FmuxShowWindow(False)`, which attaches no buffer) the
  presenter must have stopped presenting to it, and it must not present again before FireLinux paints the window
  after the compositor configured it again (a buffer committed to an unmapped xdg_surface is a protocol error).
  FastCanvas wraps FMX's `IFMXWindowService` for this (`HideWindow`, `ReleaseWindow`). FireLinux itself unmaps
  popups when they move or resize (a new xdg_popup), which no presenter can follow: present popups through
  FireLinux's frames (FastCanvas reads their frames back into the paint context with `FmuxCanvasDrawBitmap`).
- Everything is on the main thread; FireLinux dispatches only the default event queue, with the
  `wl_display_prepare_read` protocol, so Vulkan WSI's own queue can coexist (Mesa's WSI reads and dispatches its
  queue on the presenting thread).

## IFireLinuxWindowFrame (for programs with their own title bar)

A program that draws its own title bar (FMR Ribbon's integrated caption and tab row, a Chrome-like tab strip, ...)
needs the platform to stop decorating its window and to start interactive moves and resizes for it:
`xdg_toplevel.move`/`resize`/`show_window_menu` need the `wl_seat` and the serial of the pressing input event, which
only the platform has. FireLinux registers this FMX platform service in `FmuxInit`, next to
`IFireLinuxNativeWindow`. The declaration in [FireLinux.Frame](src/FireLinux.Frame.pas)
is compatible with FMR Ribbon. A program declares the same interfaces (same GUIDs, the
same methods in the same order, the same signatures, Delphi's default calling convention) and asks with
`TPlatformServices.Current.SupportsPlatformService(IFireLinuxWindowFrame, Svc)`; neither depends on the other. Never
change it; extensions get a new interface with a new GUID.

```pascal
const
  { Edges of BeginResize: the values of xdg_toplevel.resize_edge. }
  FmxwEdgeNone = 0; FmxwEdgeTop = 1; FmxwEdgeBottom = 2; FmxwEdgeLeft = 4; FmxwEdgeTopLeft = 5;
  FmxwEdgeBottomLeft = 6; FmxwEdgeRight = 8; FmxwEdgeTopRight = 9; FmxwEdgeBottomRight = 10;
  { Bits of GetStates: 1 shl <xdg_toplevel.state> of the last configure. }
  FmxwStateMaximized = 1 shl 1; FmxwStateFullscreen = 1 shl 2; FmxwStateResizing = 1 shl 3;
  FmxwStateActivated = 1 shl 4; FmxwStateTiledLeft = 1 shl 5; FmxwStateTiledRight = 1 shl 6;
  FmxwStateTiledTop = 1 shl 7; FmxwStateTiledBottom = 1 shl 8; FmxwStateSuspended = 1 shl 9;
  { Bits of GetCapabilities: 1 shl <xdg_toplevel.wm_capabilities>; FmxwCapsUnknown before xdg_wm_base 5. }
  FmxwCapWindowMenu = 1 shl 1; FmxwCapMaximize = 1 shl 2; FmxwCapFullscreen = 1 shl 3; FmxwCapMinimize = 1 shl 4;
  FmxwCapsUnknown = Cardinal($FFFFFFFF);

type
  IFireLinuxWindowFrameListener = interface
    ['{785C5760-E413-4153-82DF-E857D1AA70AC}']
    procedure WindowFrameChanged(const AHandle: TWindowHandle; const AStates, ACapabilities: Cardinal);
  end;

  IFireLinuxWindowFrame = interface
    ['{547B5786-5639-43A4-A598-1A03B465783A}']
    procedure SetDecorated(const AHandle: TWindowHandle; const AValue: Boolean);
    function GetDecorated(const AHandle: TWindowHandle): Boolean;
    function BeginMove(const AHandle: TWindowHandle): Boolean;
    function BeginResize(const AHandle: TWindowHandle; const AEdges: Cardinal): Boolean;
    function ShowWindowMenu(const AHandle: TWindowHandle; const AClientPoint: TPointF): Boolean;
    procedure Minimize(const AHandle: TWindowHandle);
    procedure SetMaximized(const AHandle: TWindowHandle; const AValue: Boolean);
    function GetStates(const AHandle: TWindowHandle): Cardinal;
    function GetCapabilities(const AHandle: TWindowHandle): Cardinal;
    procedure SetFrameListener(const AHandle: TWindowHandle; const AListener: IFireLinuxWindowFrameListener);
  end;
```

`AHandle` is the form's `Handle`. Handles that are not toplevels of FireLinux (popups, foreign handles): the methods
do nothing and return False/0. Main thread only.

| Method | What FireLinux does |
|---|---|
| `SetDecorated(H, False)` | No decorations at all: the client-side title bar (subsurface) goes, and where the compositor has xdg-decoration it is asked for `client_side` (KWin and sway draw none then). Kept for the window: configures, the compositor's decoration answers and hide/show do not bring them back. The window geometry is the surface (`set_window_geometry(0, 0, w, h)`), `DecorationInsets` are 0, FMX's window rectangle is the client rectangle. **Before the window's first show** (a form's constructor, `FormCreate`, FMR's frame attaching to a new form) only the choice is recorded: nothing is reported to FMX and the window's size is not touched, so the `Width`/`Height` the program gave the form (before or after the call) stay and become the client area when the form is shown (FMX keeps a form's size to itself until its first show and sets it then). **Once the window has been shown** it keeps its outer size and place (the client area takes the room of the decorations; a maximized window must keep the configured size) and FMX gets the new bounds and realigns; a hidden window keeps its client size. `True`: the platform's choice again (`server_side` asked, or its own title bar), with the same rules. |
| `GetDecorated(H)` | True while the window has FireLinux's title bar, or the compositor's (asked for and not refused). |
| `BeginMove(H)` | True when the latest pointer button press on any surface of the window (its content or its title bar) is still held. The move itself (`xdg_toplevel.move` with that press's serial) starts when the pointer has been dragged 4 pixels with the button held, as GTK does: a click or a double click on the caption stays a click (no button release lost to the compositor; GNOME Shell put a maximized window restored right after a move that started at the first click of a double click to the top left corner). False without a held press, for popups. |
| `BeginResize(H, Edges)` | `xdg_toplevel.resize` with the held press's serial at once; False without one or for an edge value that is not one of xdg-shell's (a protocol error otherwise). |
| `ShowWindowMenu(H, P)` | `xdg_toplevel.show_window_menu` at `P` (client = surface coordinates) with the held press's serial; False without one or without the `window_menu` capability. |
| `Minimize(H)` | `xdg_toplevel.set_minimized` where the window manager can minimize (not sway); FMX's `WindowState` becomes `wsMinimized` (Wayland does not tell; the next activation brings `wsNormal` back), as the minimize button of FireLinux's title bar does. |
| `SetMaximized(H, V)` | `set_maximized` / `unset_maximized`; the state follows with the configure (`WindowState`, the listener). |
| `GetStates(H)` | Bits `1 shl state` of the last configure (0 before the first). |
| `GetCapabilities(H)` | Bits `1 shl capability` of `xdg_toplevel.wm_capabilities`; `$FFFFFFFF` when the compositor never sent them (before the first configure too). |
| `SetFrameListener(H, L)` | Keeps a reference (nil removes it; released with the window) and calls `L.WindowFrameChanged(H, States, Caps)` at once, then on the main thread after every configure that changed the states or brought new capabilities (activation changes come as states). |

Also for programs with their own title bar: a pointer that leaves a window while a button is held (the compositor
took it for a move, a resize or its window menu) gives FMX the release, so the control that took the press lets the
mouse capture go.

`samples\Hello --own-titlebar` uses the service through its own copy of the declaration (`HelloTitleBar.pas`): a
blue caption that moves the window, maximizes and restores it on a double click and shows the window menu on a right
click, minimize/maximize/close buttons (those the window manager offers), 5 pixel resize grips at the edges and the
states from the listener. Like a program, it sets the form's `Width`/`Height` in its constructor (720x460,
`--size=WxH`; `--size-after=WxH` sets it again after the frame is attached) and turns the decorations off before the
first show; the tests check that the window opens at that size (FMX's form, the client area, the buffer at the
scale) and follows sizes set from code later.
