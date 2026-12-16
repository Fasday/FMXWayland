# FireLinux

FireLinux provides native Wayland and X11 backends for Delphi FireMonkey (FMX) on Linux. It is written in
Object Pascal and talks directly to the display server. It supports FMX's default Cairo/Pango canvas and the
optional Skia raster canvas.

FireLinux prefers Wayland at startup and uses X11 if Wayland is unavailable. Set `FIRELINUX_BACKEND` to select a
backend explicitly. See [X11 fallback](#x11-fallback) for dependencies and limits.

![The Hello sample on WSLg](docs/screenshots/hello.png)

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
| `FireLinux.Cairo`, `FireLinux.CairoApi` | FMX's default Linux canvas (`FMX.Canvas.Linux`) served by the FMUX canvas, text layout and bitmap codec functions on the system's cairo, Pango and gdk-pixbuf (loaded with `dlopen` on first use); contributed by [Hemul GM](https://github.com/HemulGM) |
| `FireLinux.Wayland.Platform` | The Wayland side, independent of FMX: connection and globals, outputs, the event loop (display fd + eventfd for wake-ups + timers + watched descriptors, `prepare_read`/`read_events` so other readers such as Vulkan WSI can share the display), `TWlWindow` (xdg_toplevel / xdg_popup, wl_shm double/triple buffering, frame callbacks, damage, scale, client-side decorations, export with xdg-foreign), pointer, keyboard (xkbcommon keymap, key repeat, compose/dead keys), cursors (cursor-shape-v1 or an Xcursor theme through libwayland-cursor), clipboard (wl_data_device) |
| `FireLinux.Dialogs`, `FireLinux.DialogTypes`, `FireLinux.Portal`, `FireLinux.DBus`, `FireLinux.FileDialog` | Dialogs behind a replaceable backend: file dialogs through the xdg-desktop-portal FileChooser (over a small D-Bus client in Pascal, no libdbus), FMX's own file dialog form when there is no portal, message dialogs and input queries with FMX's forms (see [Dialogs](#dialogs)); contributed by [Hemul GM](https://github.com/HemulGM) |
| `FireLinux.Wayland.Client`, `FireLinux.Xkb`, `FireLinux.Wayland.Cursor` | Bindings of libwayland-client, libxkbcommon, libwayland-cursor, loaded with `dlopen`: programs start without link-time dependencies and say what is missing |
| `src\Backends\Wayland\Protocols\FireLinux.Wayland.Protocol.*` | Generated from the protocol XML files in `protocols\` by `tools\gen-wayland.ps1`, a small wayland-scanner for Pascal |
| `FireLinux.Keys` | XKB keysyms / evdev codes -> FMX virtual keys |
| `FireLinux.Wayland.Native` | `IFireLinuxNativeWindow`, the contract for GPU canvases (below) |
| `FireLinux.FontManager` | FMX application font registration and enumeration through Fontconfig and Pango |
| `FireLinux.FmuxLoad` | Calls `FMUX.Api.LoadLib` from `FMUX.Api`'s implementation uses, before FMX's units that call the FMUX functions initialize, whatever unit a program reaches first (the cycle `FMUX.Api` → `FireLinux.Backend.Factory` → FMX → `FMX.Platform.Linux` → `FMUX.Api` otherwise let `FMX.Platform.Linux` call `FmuxSetLog` while it was nil) |
| `FireLinux.Frame` | `IFireLinuxWindowFrame`, the contract for programs that draw their own title bar (below) |
| `FireLinux.SystemFont` | FMX's `IFMXSystemFontService`: the default font of `TFont` (GNOME's `font-name` through the settings portal, else fontconfig's `sans-serif`) |

**Painting on Wayland.** Both of FMX's Linux canvases work; the frames go to the compositor as wl_shm buffers, attached with the
damaged rectangle and committed; frame callbacks pace the repaints.

- **FMX's default canvas** (`FMX.Canvas.Linux`, `TLinuxCanvas`: what an FMX program uses unless it sets
  `GlobalUseSkia`) calls the FMUX canvas functions (paths, fills, strokes, gradients, clips, bitmaps), text layouts and
  bitmap codecs. libfmux implemented them with cairo, Pango and gdk-pixbuf; `FireLinux.Cairo` does the same on the
  system's libraries. The paint context is a cairo context over the window's retained frame: FMX repaints only the
  damaged region, and each wl_shm buffer (they rotate, so a buffer holds an older frame) gets the regions that changed
  since its frame. Text is antialiased in grayscale (a Wayland client does not know the subpixel order of the screen).
- **The Skia raster canvas** (`FMX.Skia`, `GlobalUseSkia := True`, `libsk4d.so` next to the program) gets the frame
  as its context, renders the window into an FMUX bitmap (plain memory) and copies it with `FmuxCanvasDrawBitmap`.
- **A GPU canvas** that presents itself ([FastCanvas](#fastcanvas-vulkan): Vulkan through `VK_KHR_wayland_surface`)
  takes the window's `wl_surface` through [IFireLinuxNativeWindow](#ifirelinuxnativewindow-contract-for-gpu-canvases)
  and turns FireLinux's frames off for it; FireLinux keeps the window's viewport, geometry and decorations in step
  with the commits of the canvas's presenting thread.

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

X11 loads `libX11.so.6` on demand and uses `libxkbcommon.so.0` for Unicode/compose input. Cairo/Pango and Skia
use the existing rendering paths; frames are uploaded with `XPutImage`. There is no dependency on libfmux or GTK,
and a Wayland-only deployment does not need Xlib. Loss of a display connection after startup does not migrate
existing windows to another backend.

The X11 backend supports toplevels and popups, window-manager decorations, movement/resizing, maximize/minimize,
fullscreen requests, mouse/capture/wheel, keyboard shortcuts and compose, timers and main-thread wake-ups,
modal forms, clipboard with cross-process INCR transfers, and the existing dialogs. Portal
dialogs receive an `x11:<window-id>` parent. Incoming clipboard transfers are limited to 16 MiB and five seconds.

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
client area. X11 uses one logical scale across the desktop. In descending priority, the settings are
`FIRELINUX_X11_SCALE` (for example `1.5`), `GDK_SCALE`, `Xft.dpi` divided by 96 and a default of 1.
The supported range is 1 to 8. Changes to the X resource database and RandR layout are handled at runtime.
Vulkan presentation through `IFireLinuxNativeWindow` remains Wayland-only.

**Custom title bars:** the X11 backend also provides the `IFireLinuxWindowFrame` contract (the GUID
is retained for compatibility with FMR Ribbon). It hides/restores WM decorations, reports active/maximized state,
and supports move, resize, minimize and maximize/restore. Modern WMs receive EWMH move/resize/state requests;
legacy WMs such as Xming use pointer-grab-driven move/resize and client-side maximize/restore. The WM menu is
advertised only when `_GTK_SHOW_WINDOW_MENU` is available. FMR Ribbon's Linux frame attaches to this service
automatically: build `Demos/RibbonBasic` against this checkout and run with `/frame=fullnc`.

**Coordinates.** Wayland clients do not know where their windows are. Every window keeps a virtual origin (what FMX
set with `SetWindowRect`); `ClientToScreen`/`ScreenToClient` and the screen positions of mouse events use it, so
FMX's own conversions stay consistent. Popups (combo box lists, popup menus — FMX forms with `FormStyle = Popup`)
become xdg_popups placed relative to their parent (the form of their placement target) and take the position the
compositor gives them.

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
last raster client frame in physical pixels, without the window frame. It can return nil before the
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

| GNOME Shell 50: the portal's dialog (GTK) as a child of the program's window | KWin 6.6: the portal's dialog (KDE) | FMX's own file dialog (no portal) |
|---|---|---|
| ![GNOME](docs/screenshots/gnome-portal-open.png) | ![KWin](docs/screenshots/kwin-portal-open.png) | ![FMX](docs/screenshots/fmx-file-dialog.png) |

## Requirements

- Delphi 13 (RAD Studio 37.0) with the Linux platform (Enterprise/Architect) and precompiled FMX for Linux
  units compatible with the FMX Linux 1.82 ABI. `tools\delphi-env.ps1` looks on the IDE's Linux64 library
  path, in the GetIt catalog and in `lib\linux64`. The build uses the repository copy of `FMUX.Api.pas`.
- At run time: a Wayland compositor with `wl_compositor`, `wl_shm` and `xdg_wm_base`; the libraries
  libwayland-client0 and libxkbcommon0 (libwayland-cursor0 for cursors on compositors without cursor-shape-v1); for
  FMX's default canvas cairo, Pango, pangocairo and gdk-pixbuf with fontconfig and fonts (Debian/Ubuntu: `libcairo2
  libpango-1.0-0 libpangocairo-1.0-0 libgdk-pixbuf-2.0-0`, present on any desktop); with the Skia canvas instead,
  `libsk4d.so` (Skia, `$(BDS)\Redist\linux64`) next to the program. Native X11 fallback uses the system libX11. GTK and libfmux are unnecessary. For the desktop's file
  dialogs a session bus with xdg-desktop-portal and a backend with a FileChooser (xdg-desktop-portal-gnome,
  -kde, -gtk; any desktop has one); without them FMX's own file dialog is used.

## Using it in a project

1. Use the Linux64 unit paths in `samples/Hello/Hello.dproj` or build with `tools/build.ps1`. They include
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

The source directory contains `FMX.Filter.res`. Include `src` in the resource search path so the
standard `FMX.Filter` unit can link it. Use `-FmxLinux` with the
command-line builder or `/p:FireLinuxFmxLinux=<package>` with MSBuild to select a GetIt package explicitly.

## 3D: OpenGL

`FireLinux.OpenGL` provides the native context functions used by the stock
`FMX.Context.Linux` renderer. `TViewport3D` supports FMX meshes, shaders, lit and textured
materials, depth/stencil buffers and multisampling. Rendering uses offscreen FBOs;
FMX reads the BGRA result into its bitmap and Cairo composites it with the 2D controls.
Main and worker contexts share textures and other shareable GL objects. Native resources
are released on shutdown after the program joins its OpenGL worker threads.

This uses the system `libEGL.so.1` and `libGL.so.1`, desktop compatibility OpenGL and `EGL_KHR_surfaceless_context`.
The active backend determines which EGL platform extension is used, `EGL_EXT_platform_wayland` or `EGL_EXT_platform_x11`.
Initialization is deferred until a 3D context is requested.
The demo's **3D / OpenGL** tab (`--tab=3d`) shows a textured rotating cube, a lit sphere,
a camera, and pause/reset controls.

A standard OpenGL `TForm3D` calls `FmuxFlushBuffer` during painting. FireLinux reads the resolved
texture back to CPU memory, flips it vertically and presents BGRA pixels through XImage or Wayland SHM.
This costs a GPU readback per frame. Run `tests/DesktopChecks.dpr` with `--fullscreen` under a window
manager. Add `--dual` on X11 with two side-by-side monitors and `--second` to require fullscreen on
the second output. On Wayland, use `--compositor-move` and move the window through the compositor
after the resize. A separate Vulkan context is available below. Native context
creation is isolated from Cairo and the Wayland window implementation so another
renderer can register its own context through FMX's `TContextManager`.

## 3D: Vulkan

`FireLinux.Vulkan.TVulkanContext` is a native Vulkan 1.0 `TContext3D`. It renders
`TViewport3D` offscreen and composites the BGRA readback with Cairo. It uses the
system `libvulkan.so.1`; it does not create an OpenGL/EGL context or require a
Wayland swapchain. OpenGL remains the default. In the Hello demo select at startup:

```sh
./Hello --tab=3d --3d=vulkan
./Hello --tab=3d --3d=opengl
# Alternative for the demo: FIRELINUX_3D_BACKEND=vulkan ./Hello --tab=3d
```

For another application, add `FireLinux.Vulkan` to uses and call
`RegisterVulkanContext` after `Application.Initialize`, **before** creating forms,
materials, textures or contexts. It replaces only `IFMXContextService`; other
Wayland platform services stay in place. Switching backends while resources exist
is unsupported because FMX shader and texture handles belong to one selected backend.

Implemented: indexed triangles/lines/points (16/32-bit indices), FMX color/texture/light
materials (up to eight directional, point or spot lights), camera/model matrices,
premultiplied blending, depth/stencil, color write masks, face culling, scissor,
nearest/linear filtering and generated mipmaps. Two/four-sample MSAA resolves into
the texture; the actual count is limited by the device and attachment formats.
BGRA textures can be sampled across contexts after `EndScene`; sampling the active
render target raises an error. Texture replacement preserves images referenced by
already recorded draws until their submission fence signals.

`FireLinux.VulkanDevice` owns the device, coherent staging buffers, images, barriers
and submission fences. The first implementation submits and waits per completed
scene for CPU readback; queue/command-pool operations are serialized. FMX scene and
material manipulation should remain on the UI thread. This is the offscreen
`TViewport3D` path; native-window `TForm3D` presentation is not implemented. Pixel
textures are BGRA/premultiplied, with one texture sampler per material. Other formats
and unsupported shader names fail explicitly instead of falling back to OpenGL.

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

## Main menus on Wayland

`TMainMenu` is supported through `FireLinux.Menus`, an `IFMXMenuService` adapter. Core Wayland/xdg-shell has no
API for creating an OS-drawn application menu bar; clients draw the contents of their surfaces. The backend renders
the standard `TMainMenu` tree with a client-side FMX `TMenuBar` and native Wayland `xdg_popup` surfaces for submenus.
Menus use standard FMX drawing. KDE global menus require a separate compositor-specific appmenu/D-Bus integration;
this backend currently draws the bar inside the application's window.

Keep using streamed `TMainMenu` and `TMenuItem` components. The application tree retains its identity and ownership:
the visual projection forwards clicks to the original items, so Action, OnClick and AutoCheck execute once.
Nested menus, separators, Enabled/Visible, checked/radio groups, images and shortcuts are reflected in the view.
Captions/state update live; structural changes made inside an open menu are rebuilt after its popup loop closes.
F10 opens the menu; ampersand mnemonics work with Alt. Arrows, Home/End, Enter/Space, Escape and command shortcuts
work inside the popup. Layout uses a streamed `TFrame` with `Align = MostTop`, reserving a 32-unit row above the
form's other aligned controls. The frame and its menu bar are defined in `FireLinux.Menus.fmx`.

The service is installed by the standard `Application.Initialize` chain, after the stock platform services and
before forms cache their menu service. `FireLinux.Wayland.Fmux` imports the menu adapter. `InstallWaylandMenuService`
is also available explicitly for custom application startup. The legacy FMUX menu function pointers remain stubs
and are bypassed by this platform service. Existing `TMenuBar` and `TPopupMenu` controls continue to use FMX.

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

| | |
|---|---|
| ![combo box popup](docs/screenshots/hello-combo-popup.png) | ![message box](docs/screenshots/hello-message-dialog.png) ![modal form](docs/screenshots/hello-modal.png) |

Headless Weston, output scale 2 (2x rendering, client-side decorations, the combo box drop-down as an xdg_popup):

![Weston at scale 2](docs/screenshots/weston-headless-scale2.png)

FMX's default canvas (cairo and Pango, `-Define NOSKIA`) on headless Weston, and `tests\canvas-check.ps1` (Skia
left, cairo right): weston-headless and canvas-check passed with both canvases at scale 1 and 2, and the self-test of
both runs to the end on headless sway 1.11 too (which tiles the window: its size there is sway's, not 700x540)
(2026-10-14).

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
`IFireLinuxNativeWindow`. The declaration is FMR Ribbon's (`Source\Frame\FMR.Frame.Wayland.pas`, its
`Docs\LINUX.md`); FireLinux has it in `FireLinux.Frame`. A program declares the same interfaces (same GUIDs, the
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