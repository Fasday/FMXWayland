unit FireLinux.PrintDialog;

interface

uses
  System.Classes, System.Types, System.UITypes, FMX.Types, FMX.Controls,
  FMX.Forms, FMX.Controls.Presentation, FMX.Layouts, FMX.StdCtrls, FMX.Edit,
  FMX.ListBox;

type
  TFireLinuxPrintDialog = class(TForm)
    ComboBoxPrinter: TComboBox;
    LabelPrinter: TLabel;
    LayoutPrinter: TLayout;
    ComboBoxPaper: TComboBox;
    LabelPaper: TLabel;
    LayoutPaper: TLayout;
    ComboBoxOrientation: TComboBox;
    LabelOrientation: TLabel;
    LayoutOrientation: TLayout;
    ComboBoxRange: TComboBox;
    LabelRange: TLabel;
    LayoutRange: TLayout;
    EditFrom: TEdit;
    LabelTo: TLabel;
    EditTo: TEdit;
    LabelPages: TLabel;
    LayoutPages: TLayout;
    EditCopies: TEdit;
    CheckBoxCollate: TCheckBox;
    LabelCopies: TLabel;
    LayoutCopies: TLayout;
    EditLeft: TEdit;
    LabelRight: TLabel;
    EditRight: TEdit;
    LabelHorizontal: TLabel;
    LayoutHorizontal: TLayout;
    EditTop: TEdit;
    LabelBottom: TLabel;
    EditBottom: TEdit;
    LabelVertical: TLabel;
    LayoutVertical: TLayout;
    ButtonAccept: TButton;
    ButtonCancel: TButton;
    LayoutActions: TLayout;
    LabelStatus: TLabel;
    LayoutContent: TLayout;
    procedure AcceptClick(Sender: TObject);
    procedure RangeChange(Sender: TObject);
    procedure PrinterChange(Sender: TObject);
  public
    Setup: Boolean;
    MinPage, MaxPage, FirstPage, LastPage, Copies: Integer;
    MarginMM, MinMM: TRectF;
    FirstDevice: Integer;
    UpdatePaper: procedure(Dialog: TFireLinuxPrintDialog);
    PaperIds: TArray<Integer>;
    PaperMM: TArray<TPointF>;
    Ranges: TArray<TPrintRange>;
    procedure Configure(PageSetup: Boolean);
  end;

implementation

uses
  System.SysUtils, System.Math;

{$R *.fmx}

procedure TFireLinuxPrintDialog.Configure(PageSetup: Boolean);
begin
  Setup := PageSetup;
  LayoutPrinter.Visible := not Setup;
  LayoutRange.Visible := not Setup;
  LayoutCopies.Visible := not Setup;
  LayoutHorizontal.Visible := Setup;
  LayoutVertical.Visible := Setup;
  RangeChange(nil);
  if Setup then
  begin
    Caption := 'Page setup';
    ButtonAccept.Text := 'OK';
    ClientHeight := 286;
  end;
end;

procedure TFireLinuxPrintDialog.PrinterChange(Sender: TObject);
begin
  if Assigned(UpdatePaper) and (ComboBoxPrinter.ItemIndex >= 0) then
    UpdatePaper(Self);
end;

procedure TFireLinuxPrintDialog.RangeChange(Sender: TObject);
var
  I: Integer;
begin
  I := ComboBoxRange.ItemIndex;
  LayoutPages.Visible := not Setup and (I >= 0) and (I < Length(Ranges)) and
    (Ranges[I] = TPrintRange.prPageNums);
end;

procedure TFireLinuxPrintDialog.AcceptClick(Sender: TObject);
var
  Size: TPointF;

  function Margin(Edit: TEdit; Minimum: Single; out Value: Single): Boolean;
  begin
    Result := TryStrToFloat(Edit.Text.Trim, Value) and not IsNan(Value) and
      not IsInfinite(Value) and (Value >= 0) and (Value >= Minimum);
  end;

begin
  LabelStatus.Text := 'Select paper and orientation.';
  if (ComboBoxPaper.ItemIndex < 0) or (ComboBoxOrientation.ItemIndex < 0) then
    Exit;
  Size := PaperMM[ComboBoxPaper.ItemIndex];
  if Setup then
  begin
    LabelStatus.Text := 'Check the margins in millimetres.';
    if not Margin(EditLeft, MinMM.Left, MarginMM.Left) or
      not Margin(EditTop, MinMM.Top, MarginMM.Top) or
      not Margin(EditRight, MinMM.Right, MarginMM.Right) or
      not Margin(EditBottom, MinMM.Bottom, MarginMM.Bottom) then
      Exit;
  end
  else
  begin
    LabelStatus.Text := 'Select a printer and page range.';
    if (ComboBoxPrinter.ItemIndex < 0) or (ComboBoxRange.ItemIndex < 0) then
      Exit;
    LabelStatus.Text := 'Enter a copy count from 1 to 999.';
    if not TryStrToInt(EditCopies.Text, Copies) or not InRange(Copies, 1, 999) then
      Exit;
    if LayoutPages.Visible then
    begin
      LabelStatus.Text := 'Check the first and last page numbers.';
      if not TryStrToInt(EditFrom.Text, FirstPage) or not TryStrToInt(EditTo.Text, LastPage) or
        (FirstPage < MinPage) or (LastPage < FirstPage) or (LastPage > MaxPage) then
        Exit;
    end;
  end;
  LabelStatus.Text := 'Margins leave no printable area.';
  if (MarginMM.Left + MarginMM.Right >= Size.X) or (MarginMM.Top + MarginMM.Bottom >= Size.Y) then
    Exit;
  LabelStatus.Text := '';
  ModalResult := mrOK;
end;

end.

