unit FireLinux.Wayland.DragDrop;

interface

{$SCOPEDENUMS ON}

uses
  FireLinux.DragFormats;

type
  TWlDragOperation = (None, Move, Copy, Link);

  TWlDragEvent = (Over, Drop, Leave);

  TWlDragData = record
    Internal: Boolean;
    Text: string;
    Custom: TFireLinuxDragData;
    Received: TFireLinuxDragMime;
    Files: TArray<string>;
  end;

  TWlDragImage = record
    Width, Height: Integer;
    Pixels: TArray<Cardinal>;
  end;

const
  DragUriMime = FireLinux.DragFormats.DragUriMime;
  DragTextMime = FireLinux.DragFormats.DragTextMime;
  MaxDragBytes = 64 * 1024 * 1024;

function DragFilesToUriList(const Files: TArray<string>): UTF8String;

function DragUriListToFiles(const Text: string): TArray<string>;

implementation

function DragFilesToUriList(const Files: TArray<string>): UTF8String;
begin
  Result := FireLinux.DragFormats.DragFilesToUriList(Files);
end;

function DragUriListToFiles(const Text: string): TArray<string>;
begin
  Result := FireLinux.DragFormats.DragUriListToFiles(Text);
end;

end.
