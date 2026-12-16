// Client binding generated from protocols/text-input-unstable-v1.xml.
// The protocol copyright and license are reproduced below.
// Copyright © 2012, 2013 Intel Corporation
//
// Permission is hereby granted, free of charge, to any person obtaining a
// copy of this software and associated documentation files (the "Software"),
// to deal in the Software without restriction, including without limitation
// the rights to use, copy, modify, merge, publish, distribute, sublicense,
// and/or sell copies of the Software, and to permit persons to whom the
// Software is furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice (including the next
// paragraph) shall be included in all copies or substantial portions of the
// Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL
// THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
// FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
// DEALINGS IN THE SOFTWARE.

unit FireLinux.Wayland.Protocol.TextInputUnstableV1;

interface

uses
  FireLinux.Wayland.Client, FireLinux.Wayland.Protocol.Wayland;

type
  Pzwp_text_input_v1 = type Pointer;

  Pzwp_text_input_manager_v1 = type Pointer;

  Tzwp_text_input_v1_listener = record
    enter: procedure(Data: Pointer; Input: Pzwp_text_input_v1; ASurface: Pwl_surface); cdecl;
    leave: procedure(Data: Pointer; Input: Pzwp_text_input_v1); cdecl;
    modifiers_map: procedure(Data: Pointer; Input: Pzwp_text_input_v1; AMap: Pwl_array); cdecl;
    input_panel_state: procedure(Data: Pointer; Input: Pzwp_text_input_v1; AState: UInt32); cdecl;
    preedit_string: procedure(Data: Pointer; Input: Pzwp_text_input_v1; ASerial: UInt32; AText: PAnsiChar; ACommit: PAnsiChar); cdecl;
    preedit_styling: procedure(Data: Pointer; Input: Pzwp_text_input_v1; AIndex: UInt32; ALength: UInt32; AStyle: UInt32); cdecl;
    preedit_cursor: procedure(Data: Pointer; Input: Pzwp_text_input_v1; AIndex: Int32); cdecl;
    commit_string: procedure(Data: Pointer; Input: Pzwp_text_input_v1; ASerial: UInt32; AText: PAnsiChar); cdecl;
    cursor_position: procedure(Data: Pointer; Input: Pzwp_text_input_v1; AIndex: Int32; AAnchor: Int32); cdecl;
    delete_surrounding_text: procedure(Data: Pointer; Input: Pzwp_text_input_v1; AIndex: Int32; ALength: UInt32); cdecl;
    keysym: procedure(Data: Pointer; Input: Pzwp_text_input_v1; ASerial: UInt32; ATime: UInt32; ASym: UInt32; AState: UInt32; AModifiers: UInt32); cdecl;
    language: procedure(Data: Pointer; Input: Pzwp_text_input_v1; ASerial: UInt32; ALanguage: PAnsiChar); cdecl;
    text_direction: procedure(Data: Pointer; Input: Pzwp_text_input_v1; ASerial: UInt32; ADirection: UInt32); cdecl;
  end;

var
  zwp_text_input_v1_interface, zwp_text_input_manager_v1_interface: Twl_interface;

function zwp_text_input_manager_v1_create_text_input(Manager: Pzwp_text_input_manager_v1): Pzwp_text_input_v1;

procedure zwp_text_input_v1_add_listener(Input: Pzwp_text_input_v1; const Listener: Tzwp_text_input_v1_listener; Data: Pointer);

procedure zwp_text_input_v1_activate(Input: Pzwp_text_input_v1; ASeat: Pwl_seat; ASurface: Pwl_surface);

procedure zwp_text_input_v1_deactivate(Input: Pzwp_text_input_v1; ASeat: Pwl_seat);

procedure zwp_text_input_v1_show_input_panel(Input: Pzwp_text_input_v1);

procedure zwp_text_input_v1_hide_input_panel(Input: Pzwp_text_input_v1);

procedure zwp_text_input_v1_reset(Input: Pzwp_text_input_v1);

procedure zwp_text_input_v1_set_surrounding_text(Input: Pzwp_text_input_v1; AText: PAnsiChar; ACursor: UInt32; AAnchor: UInt32);

procedure zwp_text_input_v1_set_content_type(Input: Pzwp_text_input_v1; AHint: UInt32; APurpose: UInt32);

procedure zwp_text_input_v1_set_cursor_rectangle(Input: Pzwp_text_input_v1; AX: Int32; AY: Int32; AWidth: Int32; AHeight: Int32);

procedure zwp_text_input_v1_set_preferred_language(Input: Pzwp_text_input_v1; ALanguage: PAnsiChar);

procedure zwp_text_input_v1_commit_state(Input: Pzwp_text_input_v1; ASerial: UInt32);

procedure zwp_text_input_v1_invoke_action(Input: Pzwp_text_input_v1; AButton: UInt32; AIndex: UInt32);

implementation

var
  zwp_text_input_v1_requests: array[0..10] of Twl_message;
  zwp_text_input_v1_events: array[0..12] of Twl_message;
  zwp_text_input_manager_v1_requests: array[0..0] of Twl_message;
  ArgumentTypes: array[0..41] of Pwl_interface;

procedure InitInterfaces;
begin
  ArgumentTypes[0] := @wl_seat_interface;
  ArgumentTypes[1] := @wl_surface_interface;
  zwp_text_input_v1_requests[0].name := 'activate';
  zwp_text_input_v1_requests[0].signature := 'oo';
  zwp_text_input_v1_requests[0].types := @ArgumentTypes[0];
  ArgumentTypes[2] := @wl_seat_interface;
  zwp_text_input_v1_requests[1].name := 'deactivate';
  zwp_text_input_v1_requests[1].signature := 'o';
  zwp_text_input_v1_requests[1].types := @ArgumentTypes[2];
  zwp_text_input_v1_requests[2].name := 'show_input_panel';
  zwp_text_input_v1_requests[2].signature := '';
  zwp_text_input_v1_requests[3].name := 'hide_input_panel';
  zwp_text_input_v1_requests[3].signature := '';
  zwp_text_input_v1_requests[4].name := 'reset';
  zwp_text_input_v1_requests[4].signature := '';
  zwp_text_input_v1_requests[5].name := 'set_surrounding_text';
  zwp_text_input_v1_requests[5].signature := 'suu';
  zwp_text_input_v1_requests[5].types := @ArgumentTypes[3];
  zwp_text_input_v1_requests[6].name := 'set_content_type';
  zwp_text_input_v1_requests[6].signature := 'uu';
  zwp_text_input_v1_requests[6].types := @ArgumentTypes[6];
  zwp_text_input_v1_requests[7].name := 'set_cursor_rectangle';
  zwp_text_input_v1_requests[7].signature := 'iiii';
  zwp_text_input_v1_requests[7].types := @ArgumentTypes[8];
  zwp_text_input_v1_requests[8].name := 'set_preferred_language';
  zwp_text_input_v1_requests[8].signature := 's';
  zwp_text_input_v1_requests[8].types := @ArgumentTypes[12];
  zwp_text_input_v1_requests[9].name := 'commit_state';
  zwp_text_input_v1_requests[9].signature := 'u';
  zwp_text_input_v1_requests[9].types := @ArgumentTypes[13];
  zwp_text_input_v1_requests[10].name := 'invoke_action';
  zwp_text_input_v1_requests[10].signature := 'uu';
  zwp_text_input_v1_requests[10].types := @ArgumentTypes[14];
  ArgumentTypes[16] := @wl_surface_interface;
  zwp_text_input_v1_events[0].name := 'enter';
  zwp_text_input_v1_events[0].signature := 'o';
  zwp_text_input_v1_events[0].types := @ArgumentTypes[16];
  zwp_text_input_v1_events[1].name := 'leave';
  zwp_text_input_v1_events[1].signature := '';
  zwp_text_input_v1_events[2].name := 'modifiers_map';
  zwp_text_input_v1_events[2].signature := 'a';
  zwp_text_input_v1_events[2].types := @ArgumentTypes[17];
  zwp_text_input_v1_events[3].name := 'input_panel_state';
  zwp_text_input_v1_events[3].signature := 'u';
  zwp_text_input_v1_events[3].types := @ArgumentTypes[18];
  zwp_text_input_v1_events[4].name := 'preedit_string';
  zwp_text_input_v1_events[4].signature := 'uss';
  zwp_text_input_v1_events[4].types := @ArgumentTypes[19];
  zwp_text_input_v1_events[5].name := 'preedit_styling';
  zwp_text_input_v1_events[5].signature := 'uuu';
  zwp_text_input_v1_events[5].types := @ArgumentTypes[22];
  zwp_text_input_v1_events[6].name := 'preedit_cursor';
  zwp_text_input_v1_events[6].signature := 'i';
  zwp_text_input_v1_events[6].types := @ArgumentTypes[25];
  zwp_text_input_v1_events[7].name := 'commit_string';
  zwp_text_input_v1_events[7].signature := 'us';
  zwp_text_input_v1_events[7].types := @ArgumentTypes[26];
  zwp_text_input_v1_events[8].name := 'cursor_position';
  zwp_text_input_v1_events[8].signature := 'ii';
  zwp_text_input_v1_events[8].types := @ArgumentTypes[28];
  zwp_text_input_v1_events[9].name := 'delete_surrounding_text';
  zwp_text_input_v1_events[9].signature := 'iu';
  zwp_text_input_v1_events[9].types := @ArgumentTypes[30];
  zwp_text_input_v1_events[10].name := 'keysym';
  zwp_text_input_v1_events[10].signature := 'uuuuu';
  zwp_text_input_v1_events[10].types := @ArgumentTypes[32];
  zwp_text_input_v1_events[11].name := 'language';
  zwp_text_input_v1_events[11].signature := 'us';
  zwp_text_input_v1_events[11].types := @ArgumentTypes[37];
  zwp_text_input_v1_events[12].name := 'text_direction';
  zwp_text_input_v1_events[12].signature := 'uu';
  zwp_text_input_v1_events[12].types := @ArgumentTypes[39];
  ArgumentTypes[41] := @zwp_text_input_v1_interface;
  zwp_text_input_manager_v1_requests[0].name := 'create_text_input';
  zwp_text_input_manager_v1_requests[0].signature := 'n';
  zwp_text_input_manager_v1_requests[0].types := @ArgumentTypes[41];
  zwp_text_input_v1_interface.name := 'zwp_text_input_v1';
  zwp_text_input_v1_interface.version := 1;
  zwp_text_input_v1_interface.methods := @zwp_text_input_v1_requests[0];
  zwp_text_input_v1_interface.method_count := 11;
  zwp_text_input_v1_interface.events := @zwp_text_input_v1_events[0];
  zwp_text_input_v1_interface.event_count := 13;
  zwp_text_input_manager_v1_interface.name := 'zwp_text_input_manager_v1';
  zwp_text_input_manager_v1_interface.version := 1;
  zwp_text_input_manager_v1_interface.methods := @zwp_text_input_manager_v1_requests[0];
  zwp_text_input_manager_v1_interface.method_count := 1;
end;

function zwp_text_input_manager_v1_create_text_input(Manager: Pzwp_text_input_manager_v1): Pzwp_text_input_v1;
var
  Arg: Twl_argument;
begin
  Arg.o := nil;
  Result := Pzwp_text_input_v1(WlProxyMarshalFlags(Pwl_proxy(Manager), 0, @zwp_text_input_v1_interface, 1, 0, @Arg));
end;

procedure zwp_text_input_v1_add_listener(Input: Pzwp_text_input_v1; const Listener: Tzwp_text_input_v1_listener; Data: Pointer);
begin
  wl_proxy_add_listener(Pwl_proxy(Input), @Listener, Data);
end;

procedure zwp_text_input_v1_activate(Input: Pzwp_text_input_v1; ASeat: Pwl_seat; ASurface: Pwl_surface);
var
  Args: array[0..1] of Twl_argument;
begin
  Args[0].o := ASeat;
  Args[1].o := ASurface;
  WlProxyMarshalFlags(Pwl_proxy(Input), 0, nil, 1, 0, @Args[0]);
end;

procedure zwp_text_input_v1_deactivate(Input: Pzwp_text_input_v1; ASeat: Pwl_seat);
var
  Args: array[0..0] of Twl_argument;
begin
  Args[0].o := ASeat;
  WlProxyMarshalFlags(Pwl_proxy(Input), 1, nil, 1, 0, @Args[0]);
end;

procedure zwp_text_input_v1_show_input_panel(Input: Pzwp_text_input_v1);
begin
  WlProxyMarshalFlags(Pwl_proxy(Input), 2, nil, 1, 0, nil);
end;

procedure zwp_text_input_v1_hide_input_panel(Input: Pzwp_text_input_v1);
begin
  WlProxyMarshalFlags(Pwl_proxy(Input), 3, nil, 1, 0, nil);
end;

procedure zwp_text_input_v1_reset(Input: Pzwp_text_input_v1);
begin
  WlProxyMarshalFlags(Pwl_proxy(Input), 4, nil, 1, 0, nil);
end;

procedure zwp_text_input_v1_set_surrounding_text(Input: Pzwp_text_input_v1; AText: PAnsiChar; ACursor: UInt32; AAnchor: UInt32);
var
  Args: array[0..2] of Twl_argument;
begin
  Args[0].s := AText;
  Args[1].u := ACursor;
  Args[2].u := AAnchor;
  WlProxyMarshalFlags(Pwl_proxy(Input), 5, nil, 1, 0, @Args[0]);
end;

procedure zwp_text_input_v1_set_content_type(Input: Pzwp_text_input_v1; AHint: UInt32; APurpose: UInt32);
var
  Args: array[0..1] of Twl_argument;
begin
  Args[0].u := AHint;
  Args[1].u := APurpose;
  WlProxyMarshalFlags(Pwl_proxy(Input), 6, nil, 1, 0, @Args[0]);
end;

procedure zwp_text_input_v1_set_cursor_rectangle(Input: Pzwp_text_input_v1; AX: Int32; AY: Int32; AWidth: Int32; AHeight: Int32);
var
  Args: array[0..3] of Twl_argument;
begin
  Args[0].i := AX;
  Args[1].i := AY;
  Args[2].i := AWidth;
  Args[3].i := AHeight;
  WlProxyMarshalFlags(Pwl_proxy(Input), 7, nil, 1, 0, @Args[0]);
end;

procedure zwp_text_input_v1_set_preferred_language(Input: Pzwp_text_input_v1; ALanguage: PAnsiChar);
var
  Args: array[0..0] of Twl_argument;
begin
  Args[0].s := ALanguage;
  WlProxyMarshalFlags(Pwl_proxy(Input), 8, nil, 1, 0, @Args[0]);
end;

procedure zwp_text_input_v1_commit_state(Input: Pzwp_text_input_v1; ASerial: UInt32);
var
  Args: array[0..0] of Twl_argument;
begin
  Args[0].u := ASerial;
  WlProxyMarshalFlags(Pwl_proxy(Input), 9, nil, 1, 0, @Args[0]);
end;

procedure zwp_text_input_v1_invoke_action(Input: Pzwp_text_input_v1; AButton: UInt32; AIndex: UInt32);
var
  Args: array[0..1] of Twl_argument;
begin
  Args[0].u := AButton;
  Args[1].u := AIndex;
  WlProxyMarshalFlags(Pwl_proxy(Input), 10, nil, 1, 0, @Args[0]);
end;

initialization
  InitInterfaces;

end.

