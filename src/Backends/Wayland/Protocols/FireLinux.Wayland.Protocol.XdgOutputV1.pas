// Client binding for xdg-output-unstable-v1. Bind at most version 2 so
// zxdg_output_v1.done commits a complete snapshot even with wl_output v1.
unit FireLinux.Wayland.Protocol.XdgOutputV1;

interface

uses
  FireLinux.Wayland.Client, FireLinux.Wayland.Protocol.Wayland;

type
  TXdgOutputListener = record
    Position: procedure(Data: Pointer; Output: Pwl_proxy; X, Y: Int32); cdecl;
    Size: procedure(Data: Pointer; Output: Pwl_proxy; Width, Height: Int32); cdecl;
    Done: procedure(Data: Pointer; Output: Pwl_proxy); cdecl; name: procedure(Data: Pointer; Output: Pwl_proxy; Text: PAnsiChar); cdecl;
    Description: procedure(Data: Pointer; Output: Pwl_proxy; Text: PAnsiChar); cdecl;
  end;

var
  zxdg_output_manager_v1_interface: Twl_interface;

function BindXdgOutput(Manager: Pwl_proxy; Output: Pwl_output; Listener: Pointer; Data: Pointer): Pwl_proxy;

procedure DestroyXdgProxy(var Proxy: Pwl_proxy);

implementation

var
  OutputInterface: Twl_interface;
  Types: array[0..3] of Pwl_interface;
  Requests: array[0..1] of Twl_message;
  Events: array[0..4] of Twl_message;

function BindXdgOutput(Manager: Pwl_proxy; Output: Pwl_output; Listener: Pointer; Data: Pointer): Pwl_proxy;
var
  Args: array[0..1] of Twl_argument;
begin
  Args[0] := Default(Twl_argument);
  Args[1].o := Output;
  Result := WlProxyMarshalFlags(Manager, 1, @OutputInterface, wl_proxy_get_version(Manager), 0, @Args[0]);
  if Result <> nil then
    wl_proxy_add_listener(Result, Listener, Data);
end;

procedure DestroyXdgProxy(var Proxy: Pwl_proxy);
begin
  if Proxy = nil then
    Exit;
  WlProxyMarshalFlags(Proxy, 0, nil, wl_proxy_get_version(Proxy), WL_MARSHAL_FLAG_DESTROY, nil);
  Proxy := nil;
end;

procedure InitMessage(var Msg: Twl_message; Name, Signature: PAnsiChar; Index: Integer = 0);
begin
  Msg.name := Name;
  Msg.signature := Signature;
  Msg.types := @Types[Index];
end;

initialization
  Types[2] := @OutputInterface;
  Types[3] := @wl_output_interface;
  InitMessage(Requests[0], 'destroy', '');
  InitMessage(Requests[1], 'get_xdg_output', 'no', 2);
  InitMessage(Events[0], 'logical_position', 'ii');
  InitMessage(Events[1], 'logical_size', 'ii');
  InitMessage(Events[2], 'done', '');
  InitMessage(Events[3], 'name', '2s');
  InitMessage(Events[4], 'description', '2s');
  zxdg_output_manager_v1_interface.name := 'zxdg_output_manager_v1';
  zxdg_output_manager_v1_interface.version := 2;
  zxdg_output_manager_v1_interface.method_count := 2;
  zxdg_output_manager_v1_interface.methods := @Requests[0];
  OutputInterface.name := 'zxdg_output_v1';
  OutputInterface.version := 2;
  OutputInterface.method_count := 1;
  OutputInterface.methods := @Requests[0];
  OutputInterface.event_count := 5;
  OutputInterface.events := @Events[0];

end.

