{ Printer and paper services shared by both FMUX backends. }
unit FireLinux.Printing;

interface

procedure AssignPrintingApi;

// Set a destination for the next job on "Print to File". An empty path restores the save dialog.
procedure SetPrintOutputFile(const FileName: string);

// FMXLinux 1.82 ignores FmuxEndDoc's Boolean result.
function LastPrintError: string;

implementation

uses
  System.Classes, System.Types, System.SysUtils, System.UITypes, System.Math,
  System.IOUtils, System.Generics.Collections, Posix.Stdlib, FMX.Dialogs,
  FMX.DialogHelper, FMUX.Api, FireLinux.Cairo, FireLinux.DialogTypes,
  FireLinux.Dialogs, FireLinux.PrintDialog, FireLinux.Cups, FireLinux.Log,
  FireLinux.Posix;

type
  TDevice = class
    Name, Queue: string;
    IsDefault: Boolean;
  end;

  TPaper = record
    Name, Media: string;
    MM: TPointF;
  end;

  TJob = class
    Device: TDevice;
    Context, Document: Pointer;
    Fd: Integer;
    Temp, Output, Media: string;
    Copies: Integer;
    Collate, Cancelled, Failed: Boolean;
    constructor Create;
    destructor Destroy; override;
    function Finish: Boolean;
  end;

const
  MMPerInch = 25.4;
  PointsPerInch = 72;
  // TPrinterLinux multiplies 96 dpi dimensions by 3.125 for the 300 dpi canvas.
  SettingsDPI = 96;

var
  Devices: TList<TDevice>;
  Handles: TObjectDictionary<string, TDevice>;
  Papers: TArray<TPaper>;
  PaperIndex, Orientation, ActiveDevice: Integer;
  Margins: TRectF; // millimetres, relative to portrait paper
  Current: TJob;
  Copies: Integer = 1;
  Collate, AlwaysAsk, FileConfirmed: Boolean;
  NextFile, PrintError: string;

procedure SetPrintOutputFile(const FileName: string);
begin
  if FileName.Contains(#0) then
    raise EArgumentException.Create('Invalid PDF filename');
  FileConfirmed := False;
  if FileName = '' then
    NextFile := ''
  else
    NextFile := ExpandFileName(FileName);
end;

function LastPrintError: string;
begin
  Result := PrintError;
end;

procedure Error(const Message: string);
begin
  PrintError := Message;
  WlLog(TWlLogLevel.Warning, 'Print: %s', [Message]);
end;

procedure AddDevice(const Queue: string; Default: Boolean);
var
  D: TDevice;
begin
  // Keep the address stable across Printer.Refresh and multiple TPrinter instances.
  if not Handles.TryGetValue(Queue, D) then
  begin
    D := TDevice.Create;
    D.Queue := Queue;
    if Queue = '' then
      D.Name := 'Print to File'
    else
      D.Name := Queue;
    Handles.Add(Queue, D);
  end;
  D.IsDefault := Default;
  if Default then
    ActiveDevice := Devices.Count;
  Devices.Add(D);
end;

procedure RefreshDevices;
var
  DefaultName, Queue: string;
  Names: TArray<string>;
begin
  Names := CupsPrinters(DefaultName);
  Devices.Clear;
  ActiveDevice := 0;
  AddDevice('', True);
  for Queue in Names do
  begin
    if SameText(Queue, DefaultName) then
      Devices[0].IsDefault := False;
    AddDevice(Queue, SameText(Queue, DefaultName));
  end;
end;

procedure EnumPrinters(Proc: TFmuxPrintersEnum; Data: Pointer); cdecl;
var
  D: TDevice;
begin
  if not Assigned(Proc) then
    Exit;
  RefreshDevices;
  for D in Devices.ToArray do
    Proc(Data, D, PChar(D.Name));
end;

function IsDefaultPrinter(Printer: Pointer): Boolean; cdecl;
begin
  Result := Devices.Contains(Printer) and TDevice(Printer).IsDefault;
end;

procedure AddPaper(const Name: string; W, H: Single; const Media: string = '');
var
  P: TPaper;
begin
  P.Name := Name;
  P.MM := PointF(W, H);
  if Media = '' then
    P.Media := Name
  else
    P.Media := Media;
  Papers := Papers + [P];
end;

procedure InitPaper;
begin
  AddPaper('A4', 210, 297);
  AddPaper('A3', 297, 420);
  AddPaper('A5', 148, 210);
  AddPaper('A6', 105, 148);
  AddPaper('A2', 420, 594);
  AddPaper('A1', 594, 841);
  AddPaper('A0', 841, 1189);
  AddPaper('B5', 176, 250);
  AddPaper('Letter', 215.9, 279.4);
  AddPaper('Legal', 215.9, 355.6);
  AddPaper('Executive', 184.15, 266.7);
  AddPaper('Tabloid', 279.4, 431.8);
  AddPaper('EnvDL', 110, 220);
  AddPaper('Env10', 104.775, 241.3);
  // Same initial unprintable area as FMUX on A4 (0.25, 0.25, 0.25, 0.56 inches).
  Margins := RectF(6.35, 6.35, 6.35, 14.224);
end;

function FindPaper(W, H: Double): Integer;
var
  I: Integer;
begin
  for I := 0 to High(Papers) do
    if (Abs(Papers[I].MM.X - W) < 0.1) and (Abs(Papers[I].MM.Y - H) < 0.1) then
      Exit(I);
  Result := -1;
end;

procedure AddCustomPaperSize(Name: PChar; Width, Height: Double); cdecl;
var
  W, H: Double;
begin
  if (Name = nil) or (Name^ = #0) or not InRange(Width, 0.01, 1000.0) or
    not InRange(Height, 0.01, 1000.0) then
    Exit;
  W := Width * MMPerInch;
  H := Height * MMPerInch;
  if FindPaper(W, H) < 0 then
    AddPaper(string(Name), W, H, Format('Custom.%.3fx%.3fmm', [W, H], TFormatSettings.Invariant));
end;

function AvailablePaper(Printer: Pointer): TArray<Integer>;
var
  Names: TArray<string>;
  I: Integer;
  Name: string;
begin
  Result := nil;
  if Devices.Contains(Printer) and (TDevice(Printer).Queue <> '') then
    Names := CupsPaperNames(TDevice(Printer).Queue);
  for I := 0 to High(Papers) do
    for Name in Names do
      if SameText(Name, Papers[I].Media) then
      begin
        Result := Result + [I];
        Break;
      end;
  // Driverless queues need not publish a PageSize list.
  if Result = nil then
    for I := 0 to High(Papers) do
      Result := Result + [I]
  else
    for I := 0 to High(Papers) do
      if Papers[I].Media.StartsWith('Custom.') then
        Result := Result + [I];
end;

procedure EnumPaperSizes(Printer: Pointer; Proc: TFmuxEnumPaperSizesProc; Data: Pointer; WithMargins: Boolean); cdecl;
var
  I: Integer;
  Size: TPointF;
begin
  if not Assigned(Proc) then
    Exit;
  for I in AvailablePaper(Printer) do
  begin
    Size := Papers[I].MM;
    if WithMargins then
      Size := PointF(Max(0, Size.X - Margins.Left - Margins.Right),
        Max(0, Size.Y - Margins.Top - Margins.Bottom));
    Proc(Data, PChar(Papers[I].Name), Size.X / MMPerInch, Size.Y / MMPerInch);
  end;
end;

function SelectFormat(Printer: Pointer; Width, Height: Double): Integer; cdecl;
var
  I, Id: Integer;
  Indices: TArray<Integer>;
begin
  Result := -1;
  if Current <> nil then
    Exit;
  Id := FindPaper(Width * MMPerInch, Height * MMPerInch);
  if Id < 0 then
    Exit;
  Indices := AvailablePaper(Printer);
  for I := 0 to High(Indices) do
    if Indices[I] = Id then
    begin
      if (Papers[Id].MM.X <= Margins.Left + Margins.Right) or
        (Papers[Id].MM.Y <= Margins.Top + Margins.Bottom) then
        Exit;
      PaperIndex := Id;
      Exit(I);
    end;
end;

function GetOrientation: Integer; cdecl;
begin
  Result := Orientation;
end;

procedure SetOrientation(Value: Integer); cdecl;
begin
  if (Current = nil) and (Value in [0, 1]) then
    Orientation := Value;
end;

procedure SetAlwaysAsk(Value: Integer); cdecl;
begin
  AlwaysAsk := Value <> 0;
end;

function GetPageSettings(var Settings: TFmuxPageSettings): Boolean; cdecl;
const
  Scale = SettingsDPI / MMPerInch;
var
  Size: TPointF;
begin
  Size := Papers[PaperIndex].MM;
  Settings.Margins := RectF(Margins.Left * Scale, Margins.Top * Scale,
    Margins.Right * Scale, Margins.Bottom * Scale);
  Settings.Orientation := Orientation;
  Settings.Width := (Size.X - Margins.Left - Margins.Right) * Scale;
  Settings.Height := (Size.Y - Margins.Top - Margins.Bottom) * Scale;
  if Orientation = 1 then
  begin
    Size.X := Settings.Width;
    Settings.Width := Settings.Height;
    Settings.Height := Size.X;
  end;
  Result := (Settings.Width > 0) and (Settings.Height > 0);
end;

function UnitScale(Units: TPageMeasureUnits): Double;
begin
  if Units = TPageMeasureUnits.pmMillimeters then
    Result := 1
  else
    Result := MMPerInch;
end;

function PageDefaults(var Margin, Minimum: TRect; var Size: TPointF; var Units: TPageMeasureUnits; Options: Integer): Boolean; cdecl;
var
  Scale: Double;
begin
  if Units = TPageMeasureUnits.pmDefault then
    Units := TPageMeasureUnits.pmInches;
  Scale := UnitScale(Units);
  Size := PointF(Papers[PaperIndex].MM.X / Scale, Papers[PaperIndex].MM.Y / Scale);
  Margin := Rect(Round(Margins.Left / Scale), Round(Margins.Top / Scale),
    Round(Margins.Right / Scale), Round(Margins.Bottom / Scale));
  Minimum := TRect.Empty;
  Result := True;
end;

procedure UpdatePapers(Dialog: TFireLinuxPrintDialog);
var
  I, Id, Selected, Next: Integer;
  Device: TDevice;
begin
  Device := nil;
  if not Dialog.Setup then
    Device := Devices[Dialog.ComboBoxPrinter.ItemIndex + Dialog.FirstDevice];
  Selected := PaperIndex;
  if Dialog.ComboBoxPaper.ItemIndex >= 0 then
    Selected := Dialog.PaperIds[Dialog.ComboBoxPaper.ItemIndex];
  Dialog.PaperIds := AvailablePaper(Device);
  SetLength(Dialog.PaperMM, Length(Dialog.PaperIds));
  Next := 0;
  Dialog.ComboBoxPaper.Items.BeginUpdate;
  try
    Dialog.ComboBoxPaper.Items.Clear;
    for I := 0 to High(Dialog.PaperIds) do
    begin
      Id := Dialog.PaperIds[I];
      if Id = Selected then
        Next := I;
      Dialog.PaperMM[I] := Papers[Id].MM;
      Dialog.ComboBoxPaper.Items.Add(Format('%s  (%s × %s mm)', [Papers[Id].Name,
            FormatFloat('0.###', Papers[Id].MM.X), FormatFloat('0.###', Papers[Id].MM.Y)]));
    end;
  finally
    Dialog.ComboBoxPaper.Items.EndUpdate;
  end;
  Dialog.ComboBoxPaper.ItemIndex := Next;
end;

procedure FillPage(Dialog: TFireLinuxPrintDialog);
begin
  UpdatePapers(Dialog);
  Dialog.UpdatePaper := UpdatePapers;
  Dialog.ComboBoxOrientation.Items.Add('Portrait');
  Dialog.ComboBoxOrientation.Items.Add('Landscape');
  Dialog.ComboBoxOrientation.ItemIndex := Orientation;
  Dialog.MarginMM := Margins;
end;

function PageSetup(var Margin, Minimum: TRect; var Size: TPointF; var Units: TPageMeasureUnits; Options: Integer): Boolean; cdecl;
var
  D: TFireLinuxPrintDialog;
  Index: Integer;
  Scale: Double;
  Min: TRect;

  function Field(Value: Integer; Previous: Single): string;
  begin
    // Integer fields cannot represent fractional inches. Keep the exact
    // configured value when the caller returned the rounded default.
    if Value = Round(Previous / Scale) then
      Result := FormatFloat('0.###', Previous)
    else
      Result := FormatFloat('0.###', Value * Scale);
  end;

begin
  Result := False;
  if Current <> nil then
    Exit;
  MessageDialogCheckInUIThread;
  Scale := UnitScale(Units);
  Index := FindPaper(Size.X * Scale, Size.Y * Scale);
  if Index < 0 then
    Index := PaperIndex;
  D := TFireLinuxPrintDialog.Create(nil);
  try
    D.Configure(True);
    FillPage(D);
    D.ComboBoxPaper.ItemIndex := Index;
    Min := Minimum;
    D.MinMM := RectF(Min.Left * Scale, Min.Top * Scale, Min.Right * Scale, Min.Bottom * Scale);
    D.EditLeft.Text := Field(Margin.Left, Margins.Left);
    D.EditTop.Text := Field(Margin.Top, Margins.Top);
    D.EditRight.Text := Field(Margin.Right, Margins.Right);
    D.EditBottom.Text := Field(Margin.Bottom, Margins.Bottom);
    if D.ShowModal <> mrOK then
      Exit;
    PaperIndex := D.PaperIds[D.ComboBoxPaper.ItemIndex];
    Orientation := D.ComboBoxOrientation.ItemIndex;
    Margins := D.MarginMM;
    Result := PageDefaults(Margin, Minimum, Size, Units, Options);
    Minimum := Min;
  finally
    D.Free;
  end;
end;

function ChoosePDF(out FileName: string): Boolean;
var
  Request: TFireLinuxFileDialogRequest;
  Files: TArray<string>;
  Index: Integer;
begin
  Result := False;
  Request := Default(TFireLinuxFileDialogRequest);
  Request.Kind := TFireLinuxFileDialogKind.SaveFile;
  Request.Title := 'Save as PDF';
  Request.InitialFile := ChangeFileExt(ExtractFileName(ParamStr(0)), '.pdf');
  Request.ConfirmOverwrite := True;
  SetLength(Request.Filters, 1);
  Request.Filters[0].Name := 'PDF';
  Request.Filters[0].Patterns := ['*.pdf'];
  Request.FilterIndex := 1;
  Index := 1;
  if not GetFireLinuxDialogBackend.FileDialog(Request, Files, Index) or (Length(Files) <> 1)
    or (Files[0] = '') or Files[0].Contains(#0) then
    Exit;
  FileName := ExpandFileName(Files[0]);
  Result := True;
end;

function PrintDialog(var ACollate, APrintToFile: Boolean; var AFromPage, AToPage, ACopies: Integer; AMinPage, AMaxPage: Integer; var APrintRange: TPrintRange; AOptions: Integer; var APrinterIndex: Integer): Boolean; cdecl;
var
  D: TFireLinuxPrintDialog;
  I, First, Index: Integer;
  Path: string;

  procedure AddRange(Value: TPrintRange; const Caption: string);
  begin
    D.Ranges := D.Ranges + [Value];
    D.ComboBoxRange.Items.Add(Caption);
    if Value = APrintRange then
      D.ComboBoxRange.ItemIndex := High(D.Ranges);
  end;

begin
  Result := False;
  if Current <> nil then
    Exit;
  MessageDialogCheckInUIThread;
  if Devices.Count = 0 then
    RefreshDevices;
  First := Ord(AOptions and FMUX_poDisablePrintToFile <> 0);
  if Devices.Count <= First then
    Exit;
  D := TFireLinuxPrintDialog.Create(nil);
  try
    D.Configure(False);
    D.FirstDevice := First;
    for I := First to Devices.Count - 1 do
      D.ComboBoxPrinter.Items.Add(Devices[I].Name);
    Index := EnsureRange(APrinterIndex, First, Devices.Count - 1);
    if APrintToFile and (First = 0) then
      Index := 0;
    D.ComboBoxPrinter.ItemIndex := Index - First;
    FillPage(D);
    D.MinPage := Max(1, AMinPage);
    if AMaxPage < D.MinPage then
      D.MaxPage := MaxInt
    else
      D.MaxPage := AMaxPage;
    D.FirstPage := EnsureRange(AFromPage, D.MinPage, D.MaxPage);
    D.LastPage := EnsureRange(AToPage, D.FirstPage, D.MaxPage);
    D.EditFrom.Text := D.FirstPage.ToString;
    D.EditTo.Text := D.LastPage.ToString;
    D.EditCopies.Text := Max(1, ACopies).ToString;
    D.CheckBoxCollate.IsChecked := ACollate;
    AddRange(TPrintRange.prAllPages, 'All pages');
    if AOptions and FMUX_poPageNums <> 0 then
      AddRange(TPrintRange.prPageNums, 'Page range');
    if AOptions and FMUX_poSelection <> 0 then
      AddRange(TPrintRange.prSelection, 'Selection');
    if D.ComboBoxRange.ItemIndex < 0 then
      D.ComboBoxRange.ItemIndex := 0;
    D.RangeChange(nil);
    try
      if D.ShowModal <> mrOK then
        Exit;
    finally
      D.UpdatePaper := nil;
    end;
    Index := D.ComboBoxPrinter.ItemIndex + First;
    Path := NextFile;
    if (Index = 0) and (AlwaysAsk or (Path = '')) and not ChoosePDF(Path) then
      Exit;
    FileConfirmed := Index = 0;
    if FileConfirmed then
      NextFile := Path
    else
      NextFile := '';
    ActiveDevice := Index;
    APrinterIndex := Index;
    APrintToFile := Index = 0;
    ACollate := D.CheckBoxCollate.IsChecked;
    ACopies := D.Copies;
    Copies := ACopies;
    Collate := ACollate;
    APrintRange := D.Ranges[D.ComboBoxRange.ItemIndex];
    if APrintRange = TPrintRange.prPageNums then
    begin
      AFromPage := D.FirstPage;
      AToPage := D.LastPage;
    end;
    PaperIndex := D.PaperIds[D.ComboBoxPaper.ItemIndex];
    Orientation := D.ComboBoxOrientation.ItemIndex;
    Result := True;
  finally
    D.Free;
  end;
end;

constructor TJob.Create;
begin
  inherited;
  Fd := -1;
end;

destructor TJob.Destroy;
begin
  if Context <> nil then
    FmuxDestroyContext(Context);
  if Document <> nil then
    FmuxDestroyPDFContext(Document);
  CloseFd(Fd);
  if Temp <> '' then
    DeleteFile(Temp);
  inherited;
end;

function WriteJob(UserData, Data: Pointer; Length: Cardinal): Boolean; cdecl;
var
  Job: TJob;
begin
  Job := TJob(UserData);
  // AbortDoc is followed by the canvas' Restore and EndDoc. Keep the
  // context valid through that sequence, but discard all remaining bytes.
  Result := Job.Cancelled or WriteAll(Job.Fd, Data, Length);
  if not Result then
    Job.Failed := True;
end;

function BeginDoc(Printer: Pointer; var Ctx: Pointer): Boolean; cdecl;
var
  Job: TJob;
  Template: UTF8String;
  Dir: string;
  Size: TPointF;
begin
  Result := False;
  if (Current <> nil) or not Devices.Contains(Printer) then
    Exit;
  Ctx := nil;
  PrintError := '';
  Job := TJob.Create;
  Current := Job;
  try
    try
      Job.Device := TDevice(Printer);
      Job.Copies := Copies;
      Job.Collate := Collate;
      Job.Media := Papers[PaperIndex].Media;
      if Job.Device.Queue = '' then
      begin
        if FileConfirmed or not AlwaysAsk then
          Job.Output := NextFile;
        NextFile := '';
        FileConfirmed := False;
        if (Job.Output = '') and not ChoosePDF(Job.Output) then
          Exit;
        Dir := ExtractFilePath(Job.Output);
      end
      else
        Dir := TPath.GetTempPath;
      // A file destination is replaced atomically only after the PDF is complete.
      Template := UTF8String(IncludeTrailingPathDelimiter(Dir) + '.firelinux-XXXXXX');
      Job.Fd := mkstemp(PAnsiChar(Template));
      if Job.Fd < 0 then
        RaiseLastOSError;
      Job.Temp := string(Template);
      Size := Papers[PaperIndex].MM;
      if Orientation = 1 then
        Size := PointF(Size.Y, Size.X);
      Job.Document := FmuxCreatePDFContext(Job, WriteJob, Size.X * PointsPerInch / MMPerInch,
        Size.Y * PointsPerInch / MMPerInch);
      if Job.Document = nil then
        raise EWriteError.Create('Cannot create a PDF surface');
      Job.Context := FmuxCreateContext(Job.Document);
      if Job.Context = nil then
        raise EWriteError.Create('Cannot create a printer context');
      if Orientation = 1 then
        SetPrintLandscape(Job.Context, Size.Y * PointsPerInch / MMPerInch);
      Ctx := Job.Context;
      Result := True;
    except
      on E: Exception do
        Error(E.Message);
    end;
  finally
    if not Result then
      FreeAndNil(Current);
  end;
end;

function BeginPage(Ctx: Pointer): Boolean; cdecl;
begin
  Result := False;
  if (Current = nil) or (Current.Context <> Ctx) or Current.Cancelled or Current.Failed then
    Exit;
  Result := CairoPDFPage(Ctx);
  Current.Failed := not Result;
end;

procedure AbortDoc(Printer: Pointer); cdecl;
begin
  if (Current <> nil) and (Current.Device = Printer) then
    Current.Cancelled := True;
end;

function TJob.Finish: Boolean;
var
  Reply: string;
begin
  Result := False;
  if Cancelled then
    Exit;
  if Failed or not CairoPDFPage(Context) then
    raise EWriteError.Create('Failed to write the printed page');
  FmuxDestroyContext(Context);
  Context := nil;
  if not FinishCairoPDF(Document) then
    raise EWriteError.Create('Failed to finish the PDF');
  FmuxDestroyPDFContext(Document);
  Document := nil;
  CloseFd(Fd);
  if Output <> '' then
  begin
    if not RenameFile(Temp, Output) then
      RaiseLastOSError;
    Temp := '';
  end
  else if not CupsSubmit(Device.Queue, Temp, Media, Copies, Collate, Reply) then
  begin
    if Reply = '' then
      Reply := 'Could not run lp';
    Error(Reply);
    Exit;
  end;
  Result := True;
end;

function EndDoc(Printer: Pointer): Boolean; cdecl;
begin
  Result := False;
  if (Current = nil) or (Printer <> Current.Device) then
    Exit;
  try
    try
      Result := Current.Finish;
    except
      on E: Exception do
        Error(E.Message);
    end;
  finally
    FreeAndNil(Current);
  end;
end;

function PrinterRun(ShowPrintDialog: Boolean; NumberOfPage: Integer; Data: Pointer; Proc: TFmuxPrintProc): Boolean; cdecl;
var
  First, Last, Count, Index, Page: Integer;
  ToFile, Sort: Boolean;
  Selection: TPrintRange;
  Context: Pointer;
  Printer: TDevice;
begin
  Result := False;
  if (NumberOfPage <= 0) or not Assigned(Proc) or (Current <> nil) then
    Exit;
  if Devices.Count = 0 then
    RefreshDevices;
  Index := ActiveDevice;
  First := 1;
  Last := NumberOfPage;
  Sort := Collate;
  Count := Copies;
  Selection := TPrintRange.prAllPages;
  ToFile := Index = 0;
  if ShowPrintDialog and not PrintDialog(Sort, ToFile, First, Last, Count, 1, Last,
    Selection, FMUX_poPrintToFile or FMUX_poPageNums, Index) then
    Exit;
  Printer := Devices[Index];
  if not BeginDoc(Printer, Context) then
    Exit;
  try
    for Page := First to Last do
    begin
      if (Page > First) and not BeginPage(Context) then
        Exit;
      Proc(Page, Data, Context);
      if (Current = nil) or Current.Cancelled then
        Exit;
    end;
    Result := EndDoc(Printer);
  finally
    if Current <> nil then
    begin
      AbortDoc(Printer);
      EndDoc(Printer);
    end;
  end;
end;

procedure AssignPrintingApi;
begin
  FMUX.Api.FmuxEnumPrinters := EnumPrinters;
  FMUX.Api.FmuxIsDefaultPrinter := IsDefaultPrinter;
  FMUX.Api.FmuxGetPageSettings := GetPageSettings;
  FMUX.Api.FmuxPrintDialog := PrintDialog;
  FMUX.Api.FmuxPageSetupDefault := PageDefaults;
  FMUX.Api.FmuxPageSetupDialog := PageSetup;
  FMUX.Api.FmuxPrinterRun := PrinterRun;
  FMUX.Api.FmuxGetOrientation := GetOrientation;
  FMUX.Api.FmuxSetOrientation := SetOrientation;
  FMUX.Api.FmuxBeginDoc := BeginDoc;
  FMUX.Api.FmuxAbortDoc := AbortDoc;
  FMUX.Api.FmuxEndDoc := EndDoc;
  FMUX.Api.FmuxBeginPage := BeginPage;
  FMUX.Api.FmuxEnumPaperSizes := EnumPaperSizes;
  FMUX.Api.FmuxAddCustomPaperSize := AddCustomPaperSize;
  FMUX.Api.FmuxSelectFormatByPaperSize := SelectFormat;
  FMUX.Api.FmuxSetAlwaysAskOutputFile := SetAlwaysAsk;
end;

initialization
  Devices := TList<TDevice>.Create;
  Handles := TObjectDictionary<string, TDevice>.Create([doOwnsValues]);
  InitPaper;

finalization
  Current.Free;
  Devices.Free;
  Handles.Free;

end.

