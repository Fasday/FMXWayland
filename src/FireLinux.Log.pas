/// <summary>Diagnostics of FireLinux: messages for the FMUX callback or stderr, prefixed "FireLinux:".</summary>
/// <remarks>The environment variable FIRELINUX_LOG selects the level: 0 = errors only, 1 = also warnings and
/// "not implemented" notes (default), 2 = also debug messages, 3 = also traces of input and frames.</remarks>
unit FireLinux.Log;

interface

type
  /// <summary>Severity of a message.</summary>
  TWlLogLevel = (Error, Warning, Debug, Trace);

  TWlLogProc = procedure(S: PChar); cdecl;

procedure SetWlLogHandler(Handler: TWlLogProc);

/// <summary>True when messages of ALevel are written.</summary>
function WlLogEnabled(const ALevel: TWlLogLevel): Boolean;
/// <summary>Writes a message of ALevel (if that level is enabled).</summary>

procedure WlLog(const ALevel: TWlLogLevel; const AMessage: string); overload;
/// <summary>Writes a formatted message of ALevel (if that level is enabled).</summary>

procedure WlLog(const ALevel: TWlLogLevel; const AFormat: string; const AArgs: array of const); overload;
/// <summary>Writes a warning once per AKey (later calls with the same key are ignored).</summary>

procedure WlLogOnce(const AKey, AMessage: string);
/// <summary>Called by the generated stubs of FMUX.Api: notes once that an FMUX function is not implemented.</summary>

procedure FmuxStubCalled(const AName: string);

implementation

uses
  System.SysUtils, System.SyncObjs, System.Generics.Collections;

var
  GLevel: Integer;
  GHandler: TWlLogProc;
  GLock: TCriticalSection;
  GOnce: TDictionary<string, Boolean>;

threadvar
  GInLogHandler: Boolean;

procedure SetWlLogHandler(Handler: TWlLogProc);
begin
  GLock.Enter;
  try
    GHandler := Handler;
  finally
    GLock.Leave;
  end;
end;

function WlLogEnabled(const ALevel: TWlLogLevel): Boolean;
begin
  Result := Ord(ALevel) <= GLevel;
end;

procedure WlLog(const ALevel: TWlLogLevel; const AMessage: string);
const
  CPrefix: array[TWlLogLevel] of string = ('error: ', 'warning: ', 'debug: ', 'trace: ');
var
  Handler: TWlLogProc;
  Line: string;
begin
  if not WlLogEnabled(ALevel) then
    Exit;
  Line := 'FireLinux: ' + CPrefix[ALevel] + AMessage;
  GLock.Enter;
  try
    Handler := GHandler;
  finally
    GLock.Leave;
  end;
  // Never run application code under the lock. A handler can replace itself.
  if Assigned(Handler) and not GInLogHandler then
  begin
    GInLogHandler := True;
    try
      try
        Handler(PChar(Line));
        Exit;
      except
        // A failing logger must not unwind through a native event callback.
      end;
    finally
      GInLogHandler := False;
    end;
  end;
  GLock.Enter;
  try
    try
      Writeln(ErrOutput, Line);
      Flush(ErrOutput);
    except
      on E: EInOutError do
        ; // A GUI application can run with stderr closed.
    end;
  finally
    GLock.Leave;
  end;
end;

procedure WlLog(const ALevel: TWlLogLevel; const AFormat: string; const AArgs: array of const);
begin
  if WlLogEnabled(ALevel) then
    WlLog(ALevel, Format(AFormat, AArgs));
end;

procedure WlLogOnce(const AKey, AMessage: string);
var
  First: Boolean;
begin
  GLock.Enter;
  try
    First := not GOnce.ContainsKey(AKey);
    if First then
      GOnce.Add(AKey, True);
  finally
    GLock.Leave;
  end;
  if First then
    WlLog(TWlLogLevel.Warning, AMessage);
end;

procedure FmuxStubCalled(const AName: string);
begin
  WlLogOnce('stub:' + AName, AName + ' is not implemented (stub returns zero)');
end;

initialization
  GLevel := StrToIntDef(GetEnvironmentVariable('FIRELINUX_LOG'), 1);
  GLock := TCriticalSection.Create;
  GOnce := TDictionary<string, Boolean>.Create;

finalization
  FreeAndNil(GOnce);
  FreeAndNil(GLock);

end.

