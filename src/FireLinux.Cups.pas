{ CUPS command-line client. No shell, no changes to the process locale. }
unit FireLinux.Cups;

interface

uses
  System.SysUtils;

function CupsPrinters(out DefaultName: string): TArray<string>;

function CupsPaperNames(const Queue: string): TArray<string>;

function CupsSubmit(const Queue, FileName, Media: string; Copies: Integer; Collate: Boolean; out Message: string): Boolean;

implementation

uses
  FireLinux.CairoApi;

function RunClient(const Args: array of string; out Text: string): Boolean;
const
  GSpawnSearchPath = 4;
var
  Encoded: TArray<UTF8String>;
  Argv: TArray<PAnsiChar>;
  Env: PPAnsiChar;
  Output, Errors: PAnsiChar;
  Error: Pointer;
  I, Status: Integer;
begin
  LoadGLib;
  SetLength(Encoded, Length(Args));
  SetLength(Argv, Length(Args) + 1);
  for I := 0 to High(Args) do
  begin
    Encoded[I] := UTF8String(Args[I]);
    Argv[I] := PAnsiChar(Encoded[I]);
  end;
  Output := nil;
  Errors := nil;
  Error := nil;
  Env := g_get_environ();
  try
    Env := g_environ_setenv(Env, 'LC_ALL', 'C', 1);
    Result := (g_spawn_sync(nil, @Argv[0], Env, GSpawnSearchPath, nil, nil, @Output,
      @Errors, @Status, @Error) <> 0) and (Status = 0);
    Text := string(UTF8String(Output)).Trim;
    if not Result and (Errors <> nil) then
      Text := string(UTF8String(Errors)).Trim;
  finally
    g_strfreev(Env);
    g_free(Output);
    g_free(Errors);
    if Error <> nil then
      g_error_free(Error);
  end;
end;

function CupsPrinters(out DefaultName: string): TArray<string>;
const
  Prefix = 'system default destination: ';
var
  Text, Line, Name: string;
begin
  Result := nil;
  DefaultName := '';
  // Query both separately. A server may have queues but no default.
  if not RunClient(['lpstat', '-p'], Text) then
    Exit;
  for Line in Text.Split([#10]) do
    if Line.StartsWith('printer ') then
    begin
      Name := Line.Substring(8).Split([' '])[0];
      if Name <> '' then
        Result := Result + [Name];
    end;
  if RunClient(['lpstat', '-d'], Text) and Text.StartsWith(Prefix) then
    DefaultName := Text.Substring(Length(Prefix)).Trim;
end;

function CupsPaperNames(const Queue: string): TArray<string>;
var
  Text, Line: string;
  I: Integer;
begin
  Result := nil;
  if (Queue = '') or not RunClient(['lpoptions', '-p', Queue, '-l'], Text) then
    Exit;
  for Line in Text.Split([#10]) do
    if Line.StartsWith('PageSize/') or Line.StartsWith('PageSize:') then
    begin
      I := Line.IndexOf(':');
      if I >= 0 then
        Result := Line.Substring(I + 1).Replace('*', '').Split([' '], TStringSplitOptions.ExcludeEmpty);
      Exit;
    end;
end;

function CupsSubmit(const Queue, FileName, Media: string; Copies: Integer; Collate: Boolean; out Message: string): Boolean;
const
  Collation: array[Boolean] of string = ('Collate=False', 'Collate=True');
begin
  Result := RunClient(['lp', '-d', Queue, '-n', IntToStr(Copies), '-o', Collation[Collate],
      '-o', 'media=' + Media, '-t', ChangeFileExt(ExtractFileName(ParamStr(0)), ''), '--', FileName], Message);
end;

end.

