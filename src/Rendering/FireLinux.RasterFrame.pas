{ Shared raster buffer passed to FMX's raster canvas by the display backends. MIT license, see LICENSE. }
unit FireLinux.RasterFrame;

interface

type
  /// <summary>Premultiplied BGRA pixels at device resolution. Bits is nil during external presentation.</summary>
  TRasterFrame = record
    Bits: Pointer;
    Stride: Integer;
    Width: Integer;
    Height: Integer;
    Scale: Single;
    /// <summary>Set by the renderer after writing the frame.</summary>
    Drawn: Boolean;
    // Non-nil only for an attempted GPU presentation. No CPU storage is acquired.
    NativeDisplay, NativeWindow: Pointer;
    Retry: Boolean;
    // Poll the renderer again after the GPU writes the raster transfer buffer.
    Pending: Boolean;
  end;

  PRasterFrame = ^TRasterFrame;

implementation

end.

