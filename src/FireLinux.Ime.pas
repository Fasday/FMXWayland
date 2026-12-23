unit FireLinux.Ime;

interface

uses
  FMX.Text;

procedure SetFireLinuxPreeditFormat(Service: TTextService; Cursor: Integer; const Attributes: TArray<TMarkedTextAttribute>);

implementation

uses
  System.Classes, System.SysUtils, System.Math, System.Types, System.UITypes,
  FMX.Controls, FMX.Edit, FMX.Edit.Style.New, FMX.Forms, FMX.Graphics, FMX.Memo,
  FMX.Memo.Style.New, FMX.Platform, FMX.Platform.Linux, FMX.Presentation.Factory,
  FMX.Presentation.Style, FMX.Text.IMERender, FMX.Text.TextEditor,
  FMX.TextLayout, FMX.Types, FMUX.Api;

type
  TFireLinuxTextService = class(TTextService)
  private
    FForm: TCommonCustomForm;
    FWindow: Pointer;
    FMarked: string;
    FAttributes: TArray<TMarkedTextAttribute>;
    FPreeditCaret: Integer;
    FHasFormat, FHiddenCaret: Boolean;
    procedure UpdateCaretVisibility;
    procedure EndComposition;
  protected
    procedure CaretPositionChanged; override;
    function GetMarketTextAttributes: TArray<TMarkedTextAttribute>; override;
  public
    procedure EnterControl(const FormHandle: TWindowHandle); override;
    procedure ExitControl(const FormHandle: TWindowHandle); override;
    procedure InternalSetMarkedText(const AMarkedText: string); override;
    function InternalGetMarkedText: string; override;
    function HasMarkedText: Boolean; override;
    function TargetClausePosition: TPoint; override;
    procedure DrawSingleLine(const Canvas: TCanvas; const ARect: TRectF; const FirstVisibleChar: Integer; const Font: TFont; const AOpacity: Single; const Flags: TFillTextFlags; const ATextAlign, AVTextAlign: TTextAlign; const AWordWrap: Boolean); overload; override;
    procedure DrawSingleLine(const Canvas: TCanvas; const S: string; const ARect: TRectF; const Font: TFont; const AOpacity: Single; const Flags: TFillTextFlags; const ATextAlign, AVTextAlign: TTextAlign; const AWordWrap: Boolean); overload; override;
  end;

  TFireLinuxTextPlatformService = class(TInterfacedObject, IFMXTextService)
    function GetTextServiceClass: TTextServiceClass;
  end;

  TFireLinuxIMELayout = class(TIMETextLayout)
  protected
    procedure ApplyMarkedTextAttribute(const ACanvas: TCanvas; const AAttribute: TMarkedTextAttribute); override;
  end;

  TFireLinuxTextEditor = class(TTextEditor)
  protected
    function CreateIMETextLayout: TIMETextLayout; override;
  end;

  TFireLinuxStyledEdit = class(TStyledEdit)
  protected
    function CreateEditor: TTextEditor; override;
  end;

  TFireLinuxStyledMemo = class(TStyledMemo)
  protected
    function CreateEditor: TTextEditor; override;
  end;

var
  GPreviousInit: TProcedure;

procedure SetFireLinuxPreeditFormat(Service: TTextService; Cursor: Integer; const Attributes: TArray<TMarkedTextAttribute>);
begin
  if Service is TFireLinuxTextService then
  begin
    TFireLinuxTextService(Service).FHasFormat := True;
    TFireLinuxTextService(Service).FPreeditCaret := Cursor;
    TFireLinuxTextService(Service).FAttributes := Attributes;
  end;
end;

procedure StyleUnderline(const Brush: TStrokeBrush; Attribute: TMarkedTextAttribute);
begin
  Brush.Kind := TBrushKind.Solid;
  Brush.Dash := TStrokeDash.Solid;
  Brush.Thickness := 1;
  case Attribute of
    TMarkedTextAttribute.Input:
      Brush.Kind := TBrushKind.None;
    TMarkedTextAttribute.TargetConverted:
      Brush.Thickness := 2;
    TMarkedTextAttribute.TargetNotConverted:
      Brush.Thickness := 3;
    TMarkedTextAttribute.InputError:
      begin
        Brush.Thickness := 2;
        Brush.Dash := TStrokeDash.Dot;
      end;
  end;
end;

procedure TFireLinuxIMELayout.ApplyMarkedTextAttribute(const ACanvas: TCanvas; const AAttribute: TMarkedTextAttribute);
begin
  StyleUnderline(ACanvas.Stroke, AAttribute);
end;

function TFireLinuxTextEditor.CreateIMETextLayout: TIMETextLayout;
begin
  Result := TFireLinuxIMELayout.Create;
end;

function TFireLinuxStyledEdit.CreateEditor: TTextEditor;
begin
  Result := TFireLinuxTextEditor.Create(PresentedControl, Content, Model, Self, False);
end;

function TFireLinuxStyledMemo.CreateEditor: TTextEditor;
begin
  Result := TFireLinuxTextEditor.Create(PresentedControl, Content, Model, Self);
end;

function TFireLinuxTextPlatformService.GetTextServiceClass: TTextServiceClass;
begin
  Result := TFireLinuxTextService;
end;

procedure StartPreedit(Data: Pointer; Value: PChar); cdecl;
var
  Service: TFireLinuxTextService;
  TextInput: ITextInput;
  Form: TCommonCustomForm;
  Key: Word;
  C: Char;
begin
  Service := TFireLinuxTextService(Data);
  Form := Service.FForm;
  if (Form = nil) or not Supports(Service.Owner, ITextInput, TextInput) then
    Exit;
  // The editor's regular key path replaces a selection, including undo bookkeeping.
  if TextInput.GetSelection <> '' then
  begin
    Key := vkDelete;
    C := #0;
    Form.KeyDown(Key, C, []);
    if Service.FForm <> Form then
      Exit;
    Form.KeyUp(Key, C, []);
  end;
  if Service.FForm = Form then
    TextInput.StartIMEInput;
end;

procedure ChangePreedit(Data: Pointer; Value: PChar); cdecl;
begin
  if Value = nil then
    TFireLinuxTextService(Data).EndComposition
  else
    TFireLinuxTextService(Data).InternalSetMarkedText(string(Value));
end;

procedure CommitPreedit(Data: Pointer; Value: PChar); cdecl;
var
  Service: TFireLinuxTextService;
  Form: TCommonCustomForm;
  Key: Word;
  C, UnitOfText: Char;
begin
  Service := TFireLinuxTextService(Data);
  Form := Service.FForm;
  Service.EndComposition;
  if Form = nil then
    Exit;
  for UnitOfText in string(Value) do
  begin
    if Service.FForm <> Form then
      Break;
    Key := 0;
    C := UnitOfText;
    Form.KeyDown(Key, C, []);
    if Service.FForm <> Form then
      Break;
    Form.KeyUp(Key, C, []);
  end;
end;

procedure TFireLinuxTextService.EnterControl(const FormHandle: TWindowHandle);
var
  Control: TControl;
begin
  if not (FormHandle is TLinuxWindowHandle) or not (Owner.GetObject is TControl) then
    Exit;
  Control := TControl(Owner.GetObject);
  if (Control.Root = nil) or not (Control.Root.GetObject is TCommonCustomForm) then
    Exit;
  FForm := TCommonCustomForm(Control.Root.GetObject);
  FWindow := TLinuxWindowHandle(FormHandle).Window;
  FmuxImeEnterControl(FWindow, StartPreedit, ChangePreedit, CommitPreedit, Control.AbsoluteRect.Round, Self);
end;

procedure TFireLinuxTextService.ExitControl(const FormHandle: TWindowHandle);
var
  Window: Pointer;
begin
  Window := FWindow;
  FWindow := nil;
  FForm := nil;
  if Window <> nil then
    FmuxImeExitControl(Window);
  EndComposition;
end;

procedure TFireLinuxTextService.CaretPositionChanged;
begin
  if FWindow <> nil then
    FmuxImeSetCaretPos(CaretPosition);
end;

procedure TFireLinuxTextService.UpdateCaretVisibility;
var
  CaretOwner: ICaret;
  Caret: TCustomCaret;
  Hide: Boolean;
begin
  if not Supports(Owner, ICaret, CaretOwner) then
    Exit;
  Caret := CaretOwner.GetObject;
  if Caret = nil then
    Exit;
  Hide := FHasFormat and HasMarkedText and (FPreeditCaret = -1);
  if Hide and not Caret.TemporarilyHidden then
  begin
    FHiddenCaret := True;
    Caret.TemporarilyHidden := True;
  end
  else if not Hide and FHiddenCaret then
  begin
    FHiddenCaret := False;
    Caret.TemporarilyHidden := False;
  end;
end;

procedure TFireLinuxTextService.EndComposition;
var
  TextInput: ITextInput;
begin
  FMarked := '';
  FAttributes := nil;
  FHasFormat := False;
  UpdateCaretVisibility;
  if Supports(Owner, ITextInput, TextInput) then
    TextInput.EndIMEInput;
end;

procedure TFireLinuxTextService.InternalSetMarkedText(const AMarkedText: string);
var
  TextInput: ITextInput;
begin
  FMarked := AMarkedText;
  if FMarked = '' then
  begin
    FAttributes := nil;
    FHasFormat := False;
  end;
  UpdateCaretVisibility;
  if Supports(Owner, ITextInput, TextInput) then
    TextInput.IMEStateUpdated;
end;

function TFireLinuxTextService.InternalGetMarkedText: string;
begin
  Result := FMarked;
end;

function TFireLinuxTextService.HasMarkedText: Boolean;
begin
  Result := FMarked <> '';
end;

function TFireLinuxTextService.GetMarketTextAttributes: TArray<TMarkedTextAttribute>;
var
  I: Integer;
begin
  if Length(FAttributes) = Length(FMarked) then
    Exit(FAttributes);
  SetLength(Result, Length(FMarked));
  for I := 0 to High(Result) do
    Result[I] := TMarkedTextAttribute.Converted;
end;

function TFireLinuxTextService.TargetClausePosition: TPoint;
begin
  Result := CaretPosition;
  if not HasMarkedText then
    Exit;
  if not MarkedTextPosition.IsInvalid then
    Result := MarkedTextPosition;
  if FHasFormat then
    Inc(Result.X, EnsureRange(FPreeditCaret, 0, Length(FMarked)))
  else
    Inc(Result.X, Length(FMarked));
end;

procedure RenderImeLine(const Canvas: TCanvas; const S: string; const R: TRectF; const Font: TFont; Opacity: Single; Flags: TFillTextFlags; Horizontal, Vertical: TTextAlign; WordWrap: Boolean; MarkStart: Integer; const Attributes: TArray<TMarkedTextAttribute>);
var
  Layout: TTextLayout;
  Saved: TCanvasSaveState;
  Span: TRectF;
  I, Stop, First, Last: Integer;
begin
  Layout := TTextLayoutManager.TextLayoutByCanvas(Canvas.ClassType).Create;
  try
    Layout.BeginUpdate;
    try
      Layout.Text := S;
      Layout.TopLeft := R.TopLeft;
      Layout.MaxSize := R.Size;
      Layout.WordWrap := WordWrap;
      Layout.HorizontalAlign := Horizontal;
      Layout.VerticalAlign := Vertical;
      Layout.Font := Font;
      Layout.Color := Canvas.Fill.Color;
      Layout.Opacity := Opacity;
      Layout.RightToLeft := TFillTextFlag.RightToLeft in Flags;
    finally
      Layout.EndUpdate;
    end;
    Layout.RenderLayout(Canvas);
    Saved := Canvas.SaveState;
    try
      Canvas.Stroke.Color := Layout.Color;
      I := 0;
      while I < Length(Attributes) do
      begin
        Stop := I + 1;
        while (Stop < Length(Attributes)) and (Attributes[Stop] = Attributes[I]) do
          Inc(Stop);
        First := Max(0, MarkStart + I);
        Last := Min(Length(S), MarkStart + Stop);
        if (Last > First) and (Attributes[I] <> TMarkedTextAttribute.Input) then
        begin
          StyleUnderline(Canvas.Stroke, Attributes[I]);
          for Span in Layout.RegionForRange(TTextRange.Create(First, Last - First)) do
            Canvas.DrawLine(PointF(Span.Left, Span.Bottom), Span.BottomRight, Opacity);
        end;
        I := Stop;
      end;
    finally
      Canvas.RestoreState(Saved);
    end;
  finally
    Layout.Free;
  end;
end;

procedure TFireLinuxTextService.DrawSingleLine(const Canvas: TCanvas; const ARect: TRectF; const FirstVisibleChar: Integer; const Font: TFont; const AOpacity: Single; const Flags: TFillTextFlags; const ATextAlign, AVTextAlign: TTextAlign; const AWordWrap: Boolean);
var
  Start: Integer;
begin
  Start := Max(0, FirstVisibleChar - 1);
  RenderImeLine(Canvas, Copy(CombinedText, Start + 1, MaxInt), ARect, Font, AOpacity, Flags,
    ATextAlign, AVTextAlign, AWordWrap, CaretPosition.X - Start, MarketTextAttributes);
end;

procedure TFireLinuxTextService.DrawSingleLine(const Canvas: TCanvas; const S: string; const ARect: TRectF; const Font: TFont; const AOpacity: Single; const Flags: TFillTextFlags; const ATextAlign, AVTextAlign: TTextAlign; const AWordWrap: Boolean);
begin
  RenderImeLine(Canvas, S, ARect, Font, AOpacity, Flags, ATextAlign, AVTextAlign, AWordWrap,
    CaretPosition.X, MarketTextAttributes);
end;

procedure InstallIme;
var
  Service: IFMXTextService;
  Services: TPlatformServices;
  Factory: TPresentationProxyFactory;
begin
  Services := TPlatformServices.Current;
  if Services.SupportsPlatformService(IFMXTextService, Service) and
    (Service.GetTextServiceClass.ClassName = 'TLinuxTextService') then
  begin
    Services.RemovePlatformService(IFMXTextService);
    Services.AddPlatformService(IFMXTextService, TFireLinuxTextPlatformService.Create);
    Factory := TPresentationProxyFactory.Current;
    if Factory.FindPresentationProxyClass(Factory.GeneratePresentationName(TEdit, TControlType.Styled)) =
      TStyledPresentationProxy<TStyledEdit>then
      Factory.Replace(TEdit, TControlType.Styled, TStyledPresentationProxy<TFireLinuxStyledEdit>);
    if Factory.FindPresentationProxyClass(Factory.GeneratePresentationName(TMemo, TControlType.Styled)) =
      TStyledPresentationProxy<TStyledMemo>then
      Factory.Replace(TMemo, TControlType.Styled, TStyledPresentationProxy<TFireLinuxStyledMemo>);
  end;
end;

procedure InitializeIme;
begin
  InstallIme;
  if Assigned(GPreviousInit) then
    GPreviousInit;
end;

initialization
  GPreviousInit := TProcedure(InitProc);
  InitProc := @InitializeIme;

finalization
  if InitProc = @InitializeIme then
    InitProc := @GPreviousInit;

end.

