:- module(ta_provider, [
    provider_debug_prompt/6,
    provider_stream/5
]).

:- use_module(library(lists)).
:- use_module(library(http/json)).
:- use_module(library(process)).
:- use_module(library(readutil)).
:- use_module(util).
:- use_module(term).
:- use_module(tools).

% ── Payload builders (OpenAI Chat Completions & Anthropic Messages) ──────────

build_openai_payload(Cfg, Agent, Model, SysPrompt, Messages, Stream, MaxTok, PayloadDict) :-
    openai_messages(SysPrompt, Messages, WireMsgs),
    tools_for_agent(Agent, Tools),
    maplist(openai_tool_dict, Tools, WireTools),
    Base0 = j{
        model: Model,
        stream: Stream,
        max_completion_tokens: MaxTok,
        messages: WireMsgs,
        tools: WireTools
    },
    ( Stream == true ->
        put_dict(stream_options, Base0, j{include_usage: true}, Base1)
    ;   Base1 = Base0
    ),
    get_dict(reasoning_effort, Cfg, RE),
    ( RE \= "" ->
        put_dict(reasoning_effort, Base1, RE, PayloadDict)
    ;   PayloadDict = Base1
    ).

openai_tool_dict(tool(Name, Desc, Schema), j{type:"function", function:j{name:NameStr, description:Desc, parameters:Schema}}) :-
    atom_string(Name, NameStr).

openai_messages(SysPrompt, Messages, [j{role:"system", content:SysPrompt}|Rest]) :-
    openai_msg_list(Messages, Rest).

openai_msg_list([], []).
openai_msg_list([msg("user", Blocks)|Rest], Out) :- !,
    findall(j{role:"tool", tool_call_id:Id, content:TC}, (
        member(B, Blocks),
        get_dict(type, B, "tool_result"),
        get_dict(tool_use_id, B, Id),
        ( get_dict(content, B, C0) -> true ; C0 = "" ),
        ( get_dict(is_error, B, true) -> format(string(TC), 'Error: ~s', [C0]) ; TC = C0 )
    ), ToolMsgs),
    findall(T, (member(B, Blocks), get_dict(type, B, "text"), get_dict(text, B, T)), Texts),
    atomics_to_string(Texts, "", UserText),
    ( UserText \= "" ->
        append(ToolMsgs, [j{role:"user", content:UserText}], ThisMsgs)
    ;   ThisMsgs = ToolMsgs
    ),
    openai_msg_list(Rest, RestWire),
    append(ThisMsgs, RestWire, Out).

openai_msg_list([msg("assistant", Blocks)|Rest], [AsstMsg|RestWire]) :- !,
    findall(T, (member(B, Blocks), get_dict(type, B, "text"), get_dict(text, B, T)), Texts),
    atomics_to_string(Texts, "", AsstText),
    findall(j{id:Id, type:"function", function:j{name:Name, arguments:ArgsStr}}, (
        member(B, Blocks),
        get_dict(type, B, "tool_use"),
        get_dict(id, B, Id),
        get_dict(name, B, Name),
        ( get_dict(input, B, Inp) -> true ; Inp = j{} ),
        with_output_to(string(ArgsStr), json_write_dict(current_output, Inp, [width(0)]))
    ), ToolCalls),
    ( AsstText \= "" -> Content = AsstText
    ; ToolCalls \= [] -> Content = null
    ; Content = ""
    ),
    ( ToolCalls \= [] ->
        AsstMsg = j{role:"assistant", content:Content, tool_calls:ToolCalls}
    ;   AsstMsg = j{role:"assistant", content:Content}
    ),
    openai_msg_list(Rest, RestWire).

openai_msg_list([_|Rest], Out) :-
    openai_msg_list(Rest, Out).

build_anthropic_payload(Agent, Model, SysPrompt, Messages, Stream, MaxTok, PayloadDict) :-
    merge_same_role(Messages, Merged),
    maplist(anthropic_msg_dict, Merged, WireMsgs),
    tools_for_agent(Agent, Tools),
    maplist(anthropic_tool_dict, Tools, WireTools),
    PayloadDict = j{
        model: Model,
        max_tokens: MaxTok,
        stream: Stream,
        system: SysPrompt,
        messages: WireMsgs,
        tools: WireTools
    }.

anthropic_tool_dict(tool(Name, Desc, Schema), j{name:NameStr, description:Desc, input_schema:Schema}) :-
    atom_string(Name, NameStr).

% Rule 5: merge consecutive same-role messages
merge_same_role([], []).
merge_same_role([msg(_, [])|Rest], Out) :- !, merge_same_role(Rest, Out).
merge_same_role([msg(R, B1), msg(R, B2)|Rest], Out) :- !,
    append(B1, B2, B12),
    merge_same_role([msg(R, B12)|Rest], Out).
merge_same_role([M|Rest], [M|Out]) :-
    merge_same_role(Rest, Out).

anthropic_msg_dict(msg("user", Blocks), j{role:"user", content:Ordered}) :- !,
    findall(j{type:"tool_result", tool_use_id:Id, content:C, is_error:IE}, (
        member(B, Blocks), get_dict(type, B, "tool_result"),
        get_dict(tool_use_id, B, Id),
        ( get_dict(content, B, C) -> true ; C = "" ),
        ( get_dict(is_error, B, IE) -> true ; IE = false )
    ), TRs),
    findall(j{type:"text", text:T}, (
        member(B, Blocks), get_dict(type, B, "text"),
        get_dict(text, B, T), T \= ""
    ), Texts),
    append(TRs, Texts, Ordered).

anthropic_msg_dict(msg("assistant", Blocks), j{role:"assistant", content:OutBlks}) :-
    findall(OB, (
        member(B, Blocks),
        get_dict(type, B, BT),
        ( BT == "text", get_dict(text, B, T), T \= "" ->
            OB = j{type:"text", text:T}
        ; BT == "tool_use", get_dict(id, B, Id), get_dict(name, B, Name) ->
            ( get_dict(input, B, Inp) -> true ; Inp = j{} ),
            OB = j{type:"tool_use", id:Id, name:Name, input:Inp}
        )
    ), OutBlks).

% ── curl -K - config & temp body file ────────────────────────────────────────

curl_quote(Str, Quoted) :-
    string_codes(Str, Codes),
    curl_escape_codes(Codes, EscCodes),
    string_codes(Esc, EscCodes),
    format(string(Quoted), '"~s"', [Esc]).

curl_escape_codes([], []).
curl_escape_codes([92|T], [92, 92|R]) :- !, curl_escape_codes(T, R).
curl_escape_codes([34|T], [92, 34|R]) :- !, curl_escape_codes(T, R).
curl_escape_codes([C|T], [C|R]) :- curl_escape_codes(T, R).

write_temp_body(PayloadDict, Path) :-
    get_home_dir(Home),
    format(string(Base), '~s/.tinyagent', [Home]),
    ensure_private_dir(Base),
    generate_uuid(Uid),
    format(string(Path), '~s/.req-~s.json', [Base, Uid]),
    setup_call_cleanup(
        open(Path, write, Out, [encoding(utf8)]),
        json_write_dict(Out, PayloadDict, [width(0)]),
        close(Out)
    ),
    set_file_mode(Path, '600').

build_curl_config(Cfg, Prov, BodyPath, CfgStr) :-
    ( Prov == anthropic ->
        get_dict(anthropic_base_url, Cfg, Base),
        format(string(Url), '~s/v1/messages', [Base]),
        get_dict(anthropic_api_key, Cfg, Key),
        format(string(AuthHdr), 'x-api-key: ~s', [Key]),
        Extra = 'header = "anthropic-version: 2023-06-01"\n'
    ;   get_dict(openai_base_url, Cfg, Base),
        format(string(Url), '~s/chat/completions', [Base]),
        get_dict(openai_api_key, Cfg, Key),
        format(string(AuthHdr), 'Authorization: Bearer ~s', [Key]),
        Extra = ""
    ),
    curl_quote(Url, QUrl),
    curl_quote(AuthHdr, QAuth),
    format(string(AtBody), '@~s', [BodyPath]),
    curl_quote(AtBody, QBody),
    format(string(CfgStr),
        'url = ~s\nheader = "Content-Type: application/json"\nheader = "Expect:"\nheader = ~s\n~sdata-binary = ~s\n',
        [QUrl, QAuth, Extra, QBody]).

% ── HTTP header stripping & error extraction ─────────────────────────────────

find_header_end(Bytes, HdrBytes, BodyBytes) :-
    append(H1, [13, 10, 13, 10 | B1], Bytes),
    ( append(H2, [10, 10 | B2], Bytes), length(H2, L2), length(H1, L1), L2 < L1 ->
        HdrBytes = H2, BodyBytes = B2
    ;   HdrBytes = H1, BodyBytes = B1
    ), !.
find_header_end(Bytes, HdrBytes, BodyBytes) :-
    append(HdrBytes, [10, 10 | BodyBytes], Bytes), !.

parse_http_status(HdrBytes, Status) :-
    ( append(LineB, [10|_], HdrBytes) -> true ; LineB = HdrBytes ),
    string_codes(Line, LineB),
    split_string(Line, " \r\t", " \r\t", Parts),
    ( Parts = [_, CodeStr | _], number_string(N, CodeStr), integer(N) ->
        Status = N
    ;   Status = 0
    ).

strip_all_headers(Bytes, Status, BodyBytes) :-
    strip_headers_loop(Bytes, 0, Status, BodyBytes).

strip_headers_loop(Bytes, PrevSt, Status, BodyBytes) :-
    ( find_header_end(Bytes, Hdr, Rem) ->
        parse_http_status(Hdr, St),
        ( St >= 100, St < 200 ->
            strip_headers_loop(Rem, St, Status, BodyBytes)
        ;   Status = St, BodyBytes = Rem
        )
    ;   Status = PrevSt, BodyBytes = Bytes
    ).

extract_http_error(Status, BodyStr, Msg) :-
    trim_ws(BodyStr, Tr),
    ( Tr \= "" ->
        ( catch(atom_json_dict(Tr, D, [default_tag(j)]), _, fail), is_dict(D) ->
            ( get_dict(error, D, ED), is_dict(ED), get_dict(message, ED, M0), M0 \= "" ->
                Msg = M0
            ; get_dict(message, D, M1), M1 \= "" ->
                Msg = M1
            ;   first_line_truncated(Tr, 200, FL),
                format(string(Msg), 'HTTP ~d: ~s', [Status, FL])
            )
        ;   first_line_truncated(Tr, 200, FL),
            format(string(Msg), 'HTTP ~d: ~s', [Status, FL])
        )
    ;   format(string(Msg), 'HTTP ~d', [Status])
    ).

% ── Non-streaming --debug-prompt ─────────────────────────────────────────────

provider_debug_prompt(Cfg, Agent, SysPrompt, UserText, RawJson, ErrMsg) :-
    get_dict(agents, Cfg, Agents),
    get_dict(Agent, Agents, ACfg),
    get_dict(provider, ACfg, Prov),
    get_dict(model, ACfg, Model),
    Msgs = [msg("user", [j{type:"text", text:UserText}])],
    ( Prov == anthropic ->
        build_anthropic_payload(Agent, Model, SysPrompt, Msgs, false, 1024, Payload)
    ;   build_openai_payload(Cfg, Agent, Model, SysPrompt, Msgs, false, 1024, Payload)
    ),
    setup_call_cleanup(
        write_temp_body(Payload, BodyPath),
        run_debug_curl(Cfg, Prov, BodyPath, RawJson, ErrMsg),
        catch(delete_file(BodyPath), _, true)
    ).

run_debug_curl(Cfg, Prov, BodyPath, RawJson, ErrMsg) :-
    build_curl_config(Cfg, Prov, BodyPath, CfgStr),
    process_create(path(curl), ['-sS', '-i', '--connect-timeout', '30', '-K', '-'], [
        stdin(pipe(In)),
        stdout(pipe(Out)),
        stderr(pipe(Err)),
        process(PID)
    ]),
    set_stream(In, encoding(utf8)),
    write(In, CfgStr),
    close(In),
    set_stream(Out, encoding(octet)),
    read_stream_to_codes(Out, OutBytes),
    close(Out),
    read_string(Err, _, ErrRaw),
    close(Err),
    process_wait(PID, ExitSt),
    ( ExitSt \= exit(0) ->
        trim_ws(ErrRaw, TrE),
        ( TrE == "" -> format(string(ErrMsg), 'curl failed (~w)', [ExitSt]) ; ErrMsg = TrE ),
        RawJson = ""
    ;   strip_all_headers(OutBytes, HttpSt, BodyBytes),
        utf8_bytes_to_str(BodyBytes, BodyStr),
        ( HttpSt >= 200, HttpSt < 300 ->
            RawJson = BodyStr, ErrMsg = ""
        ;   extract_http_error(HttpSt, BodyStr, ErrMsg),
            RawJson = ""
        )
    ).

utf8_bytes_to_str(Bytes, Str) :-
    decode_u8(Bytes, Codes),
    string_codes(Str, Codes).

decode_u8([], []).
decode_u8([B0|Bs], [B0|R]) :- B0 < 0x80, !, decode_u8(Bs, R).
decode_u8([B0,B1|Bs], [CP|R]) :-
    B0 >= 0xC0, B0 < 0xE0, !,
    CP is ((B0 /\ 0x1F) << 6) \/ (B1 /\ 0x3F), decode_u8(Bs, R).
decode_u8([B0,B1,B2|Bs], [CP|R]) :-
    B0 >= 0xE0, B0 < 0xF0, !,
    CP is ((B0 /\ 0x0F) << 12) \/ ((B1 /\ 0x3F) << 6) \/ (B2 /\ 0x3F), decode_u8(Bs, R).
decode_u8([B0,B1,B2,B3|Bs], [CP|R]) :-
    B0 >= 0xF0, B0 < 0xF8, !,
    CP is ((B0 /\ 0x07) << 18) \/ ((B1 /\ 0x3F) << 12) \/ ((B2 /\ 0x3F) << 6) \/ (B3 /\ 0x3F), decode_u8(Bs, R).
decode_u8([_|Bs], [0xFFFD|R]) :- decode_u8(Bs, R).

% ── DCG SSE line parser ──────────────────────────────────────────────────────

sse_line(blank)      --> [].
sse_line(event(Ev))  --> "event:", opt_sp, rest_codes(Cs), { string_codes(S, Cs), trim_ws(S, Ev) }.
sse_line(data(Dat))  --> "data:", opt_one_sp, rest_codes(Cs), { string_codes(Dat, Cs) }.
sse_line(comment)    --> ":", rest_codes(_).
sse_line(other)      --> rest_codes(_).

opt_sp --> [32], !, opt_sp.
opt_sp --> [].

opt_one_sp --> [32], !.
opt_one_sp --> [].

rest_codes(Cs, Cs, []).

% ── Streaming SSE provider call ──────────────────────────────────────────────

:- dynamic
    st_text_rev/1,
    st_prefix_printed/0,
    st_ended_nl/0,
    st_stop_reason/1,
    st_usage/1,
    st_done_seen/0,
    st_error/1,
    st_cid_idx/2,
    st_call_order/1,
    st_call_info/3. % st_call_info(CID, Name, ArgsChunksRev)

reset_stream_state :-
    retractall(st_text_rev(_)),
    retractall(st_prefix_printed),
    retractall(st_ended_nl),
    retractall(st_stop_reason(_)),
    retractall(st_usage(_)),
    retractall(st_done_seen),
    retractall(st_error(_)),
    retractall(st_cid_idx(_, _)),
    retractall(st_call_order(_)),
    retractall(st_call_info(_, _, _)),
    assertz(st_text_rev([])),
    assertz(st_stop_reason("end_turn")),
    assertz(st_call_order([])).

provider_stream(Cfg, Agent, SysPrompt, Messages, Outcome) :-
    get_dict(agents, Cfg, Agents),
    get_dict(Agent, Agents, ACfg),
    get_dict(provider, ACfg, Prov),
    get_dict(model, ACfg, Model),
    ( Prov == anthropic ->
        build_anthropic_payload(Agent, Model, SysPrompt, Messages, true, 32000, Payload)
    ;   build_openai_payload(Cfg, Agent, Model, SysPrompt, Messages, true, 32000, Payload)
    ),
    reset_stream_state,
    setup_call_cleanup(
        write_temp_body(Payload, BodyPath),
        run_stream_curl(Cfg, Prov, Agent, BodyPath, Outcome),
        catch(delete_file(BodyPath), _, true)
    ).

run_stream_curl(Cfg, Prov, Agent, BodyPath, Outcome) :-
    build_curl_config(Cfg, Prov, BodyPath, CfgStr),
    get_dict(idle_timeout_s, Cfg, IdleS),
    process_create(path(curl), ['-sS', '-N', '-i', '--connect-timeout', '30', '-K', '-'], [
        detached(true),
        stdin(pipe(In)),
        stdout(pipe(Out)),
        stderr(pipe(Err)),
        process(PID)
    ]),
    set_stream(In, encoding(utf8)),
    write(In, CfgStr),
    close(In),
    set_stream(Out, encoding(octet)),
    set_active_child(PID),
    get_time(Now),
    catch(
        stream_loop(Out, Prov, Agent, IdleS, Now, true, 0, [], [], "", [], LoopStatus),
        ta_cancelled,
        ( kill_curl_group(PID),
          LoopStatus = cancelled
        )
    ),
    clear_active_child,
    ( st_prefix_printed, \+ st_ended_nl -> write_stdout("\n") ; true ),
    catch(read_string(Err, _, ErrRaw), _, ErrRaw = ""),
    catch(close(Out), _, true),
    catch(close(Err), _, true),
    ( LoopStatus == cancelled ->
        collect_stream_text(PartialTxt),
        Outcome = stream_res(cancelled, "", PartialTxt, [], none, "cancelled")
    ; LoopStatus == idle_timeout ->
        kill_curl_group(PID),
        format(string(EM), 'no data from ~w for ~ds', [Prov, IdleS]),
        Outcome = stream_res(error, EM, "", [], none, "")
    ; LoopStatus = http_error(HttpSt, ErrBodyBytes) ->
        kill_curl_group(PID),
        utf8_bytes_to_str(ErrBodyBytes, ErrBodyStr),
        extract_http_error(HttpSt, ErrBodyStr, EM),
        Outcome = stream_res(error, EM, "", [], none, "")
    ; st_error(SErr) ->
        kill_curl_group(PID),
        Outcome = stream_res(error, SErr, "", [], none, "")
    ;   catch(process_wait(PID, ExitSt), _, ExitSt = exit(1)),
        ( (LoopStatus == headers_eof ; (ExitSt \= exit(0), \+ st_done_seen)) ->
            trim_ws(ErrRaw, TrE),
            ( TrE == "" -> format(string(EM), 'transport error (curl ~w)', [ExitSt]) ; EM = TrE ),
            Outcome = stream_res(error, EM, "", [], none, "")
        ;   collect_stream_text(FullTxt),
            collect_tool_calls(Calls),
            st_stop_reason(SR0),
            ( Calls \= [] -> SR = "tool_use" ; SR = SR0 ),
            ( st_usage(U) -> Usage = some(U) ; Usage = none ),
            Outcome = stream_res(ok, "", FullTxt, Calls, Usage, SR)
        )
    ).

kill_curl_group(PID) :-
    format(atom(Neg), '-~d', [PID]),
    catch((process_create(path(kill), ['-TERM', '--', Neg], [stdout(null), stderr(null), process(K1)]), process_wait(K1, _)), _, true),
    catch(process_wait(PID, St, [timeout(0.2)]), _, St = exited),
    ( St == timeout ->
        catch((process_create(path(kill), ['-KILL', '--', Neg], [stdout(null), stderr(null), process(K2)]), process_wait(K2, _)), _, true),
        catch(process_wait(PID, _), _, true)
    ;   true
    ).

stream_loop(Out, Prov, Agent, IdleS, LastData, InHdr, HttpSt, RawBuf, ErrBuf, CurEv, DataLines, FinalStatus) :-
    ( st_error(_) -> FinalStatus = ok
    ; st_done_seen -> FinalStatus = ok
    ;   wait_for_input([Out], Ready, 0.1),
        ( Ready == [] ->
            get_time(Now),
            ( Now - LastData >= IdleS ->
                FinalStatus = idle_timeout
            ;   stream_loop(Out, Prov, Agent, IdleS, LastData, InHdr, HttpSt, RawBuf, ErrBuf, CurEv, DataLines, FinalStatus)
            )
        ;   fill_buffer(Out),
            read_pending_codes(Out, Chunk, []),
            ( Chunk == [] ->
                % EOF
                ( InHdr == true ->
                    FinalStatus = headers_eof
                ; (HttpSt < 200 ; HttpSt >= 300) ->
                    FinalStatus = http_error(HttpSt, ErrBuf)
                ;   % Flush trailing buffered SSE frame
                    ( RawBuf \= [] ->
                        append(RawBuf, [10], RawEnd),
                        drain_sse_bytes(RawEnd, Prov, Agent, CurEv, DataLines, _, CurEv1, DataLines1)
                    ;   CurEv1 = CurEv, DataLines1 = DataLines
                    ),
                    ( DataLines1 \= [] ->
                        reverse(DataLines1, DLs),
                        atomics_to_string(DLs, "\n", Joined),
                        process_sse_frame(Prov, Agent, CurEv1, Joined)
                    ;   true
                    ),
                    FinalStatus = ok
                )
            ;   get_time(Now),
                append(RawBuf, Chunk, Buf1),
                ( InHdr == true ->
                    try_consume_headers(Buf1, HttpSt, InHdr1, HttpSt1, Buf2)
                ;   InHdr1 = false, HttpSt1 = HttpSt, Buf2 = Buf1
                ),
                ( InHdr1 == true ->
                    stream_loop(Out, Prov, Agent, IdleS, Now, true, HttpSt1, Buf2, ErrBuf, CurEv, DataLines, FinalStatus)
                ; (HttpSt1 < 200 ; HttpSt1 >= 300) ->
                    append(ErrBuf, Buf2, ErrBuf1),
                    stream_loop(Out, Prov, Agent, IdleS, Now, false, HttpSt1, [], ErrBuf1, CurEv, DataLines, FinalStatus)
                ;   drain_sse_bytes(Buf2, Prov, Agent, CurEv, DataLines, Buf3, CurEv1, DataLines1),
                    stream_loop(Out, Prov, Agent, IdleS, Now, false, HttpSt1, Buf3, ErrBuf, CurEv1, DataLines1, FinalStatus)
                )
            )
        )
    ).

try_consume_headers(Buf, PrevSt, InHdrOut, StOut, RemOut) :-
    ( find_header_end(Buf, Hdr, Rem) ->
        parse_http_status(Hdr, St),
        ( St >= 100, St < 200 ->
            try_consume_headers(Rem, St, InHdrOut, StOut, RemOut)
        ;   InHdrOut = false, StOut = St, RemOut = Rem
        )
    ;   InHdrOut = true, StOut = PrevSt, RemOut = Buf
    ).

drain_sse_bytes(Buf, Prov, Agent, CurEv0, Data0, RemOut, CurEvOut, DataOut) :-
    ( (st_error(_) ; st_done_seen) ->
        RemOut = Buf, CurEvOut = CurEv0, DataOut = Data0
    ; append(LineRaw, [10|Rest], Buf) ->
        ( append(LineClean, [13], LineRaw) -> true ; LineClean = LineRaw ),
        utf8_bytes_to_str(LineClean, LineStr),
        string_codes(LineStr, LineCodes),
        phrase(sse_line(Parsed), LineCodes),
        ( Parsed == blank ->
            ( Data0 \= [] ->
                reverse(Data0, DLs),
                atomics_to_string(DLs, "\n", Joined),
                process_sse_frame(Prov, Agent, CurEv0, Joined)
            ;   true
            ),
            drain_sse_bytes(Rest, Prov, Agent, "", [], RemOut, CurEvOut, DataOut)
        ; Parsed = event(Ev) ->
            drain_sse_bytes(Rest, Prov, Agent, Ev, Data0, RemOut, CurEvOut, DataOut)
        ; Parsed = data(Dat) ->
            drain_sse_bytes(Rest, Prov, Agent, CurEv0, [Dat|Data0], RemOut, CurEvOut, DataOut)
        ;   drain_sse_bytes(Rest, Prov, Agent, CurEv0, Data0, RemOut, CurEvOut, DataOut)
        )
    ;   RemOut = Buf, CurEvOut = CurEv0, DataOut = Data0
    ).

emit_stream_text(_, "") :- !.
emit_stream_text(Agent, Txt) :-
    ( st_prefix_printed -> true
    ; print_agent_prefix(Agent), assertz(st_prefix_printed)
    ),
    write_stdout(Txt),
    retract(st_text_rev(Prev)),
    assertz(st_text_rev([Txt|Prev])),
    retractall(st_ended_nl),
    ( string_concat(_, "\n", Txt) -> assertz(st_ended_nl) ; true ).

register_tool_start(Idx, CID, Name) :-
    retractall(st_cid_idx(Idx, _)),
    assertz(st_cid_idx(Idx, CID)),
    ( st_call_info(CID, _, _) -> true
    ;   assertz(st_call_info(CID, Name, [])),
        retract(st_call_order(Ord)),
        append(Ord, [CID], Ord1),
        assertz(st_call_order(Ord1))
    ).

append_tool_args(Idx, Chunk) :-
    ( Chunk \= "", st_cid_idx(Idx, CID), retract(st_call_info(CID, Name, Chunks)) ->
        assertz(st_call_info(CID, Name, [Chunk|Chunks]))
    ;   true
    ).

process_sse_frame(openai, Agent, _, DataStr) :- !,
    trim_ws(DataStr, Tr),
    ( Tr == "" -> true
    ; Tr == "[DONE]" -> assertz(st_done_seen)
    ; catch(atom_json_dict(Tr, D, [default_tag(j)]), _, fail), is_dict(D) ->
        ( get_dict(error, D, ED), is_dict(ED), get_dict(message, ED, EM) ->
            assertz(st_error(EM))
        ;   ( get_dict(usage, D, UD), is_dict(UD) ->
                ( get_dict(prompt_tokens, UD, PT), integer(PT) -> true ; PT = 0 ),
                ( get_dict(completion_tokens, UD, CT), integer(CT) -> true ; CT = 0 ),
                ( get_dict(prompt_tokens_details, UD, Det), is_dict(Det), get_dict(cached_tokens, Det, CR), integer(CR) -> true ; CR = 0 ),
                retractall(st_usage(_)),
                assertz(st_usage(j{in:PT, out:CT, cache_read:CR}))
            ;   true
            ),
            ( get_dict(choices, D, [C0|_]), is_dict(C0) ->
                ( get_dict(finish_reason, C0, FR), string(FR), FR \= "" ->
                    map_openai_finish(FR, Mapped),
                    retractall(st_stop_reason(_)),
                    assertz(st_stop_reason(Mapped))
                ;   true
                ),
                ( get_dict(delta, C0, Delta), is_dict(Delta) ->
                    ( get_dict(content, Delta, Txt), string(Txt), Txt \= "" ->
                        emit_stream_text(Agent, Txt)
                    ;   true
                    ),
                    ( get_dict(tool_calls, Delta, TCs), is_list(TCs) ->
                        maplist(handle_openai_tc_delta, TCs)
                    ;   true
                    )
                ;   true
                )
            ;   true
            )
        )
    ;   true
    ).

process_sse_frame(anthropic, Agent, Ev0, DataStr) :-
    trim_ws(DataStr, Tr),
    ( Tr == "" -> true
    ; catch(atom_json_dict(Tr, D, [default_tag(j)]), _, fail), is_dict(D) ->
        ( Ev0 \= "" -> Ev = Ev0
        ; get_dict(type, D, Ev) -> true
        ; Ev = ""
        ),
        handle_anthropic_event(Ev, Agent, D)
    ;   true
    ).

map_openai_finish("stop",       "end_turn") :- !.
map_openai_finish("tool_calls", "tool_use") :- !.
map_openai_finish("length",     "max_tokens") :- !.
map_openai_finish(_,            "end_turn").

handle_openai_tc_delta(TC) :-
    is_dict(TC), !,
    ( get_dict(index, TC, Idx), integer(Idx) -> true ; Idx = 0 ),
    ( get_dict(function, TC, Fn), is_dict(Fn) -> true ; Fn = j{} ),
    ( get_dict(id, TC, CID), string(CID), CID \= "" ->
        ( get_dict(name, Fn, Name), string(Name) -> true ; Name = "" ),
        register_tool_start(Idx, CID, Name)
    ;   true
    ),
    ( get_dict(arguments, Fn, ArgChunk), string(ArgChunk), ArgChunk \= "" ->
        append_tool_args(Idx, ArgChunk)
    ;   true
    ).
handle_openai_tc_delta(_).

handle_anthropic_event("error", _, D) :- !,
    ( get_dict(error, D, ED), is_dict(ED), get_dict(message, ED, EM) ->
        assertz(st_error(EM))
    ;   assertz(st_error("anthropic stream error"))
    ).
handle_anthropic_event("message_start", _, D) :- !,
    ( get_dict(message, D, M), is_dict(M), get_dict(usage, M, U), is_dict(U) ->
        ( get_dict(input_tokens, U, IT), integer(IT) -> true ; IT = 0 ),
        ( get_dict(output_tokens, U, OT), integer(OT) -> true ; OT = 0 ),
        ( get_dict(cache_read_input_tokens, U, CR), integer(CR) -> true ; CR = 0 ),
        retractall(st_usage(_)),
        assertz(st_usage(j{in:IT, out:OT, cache_read:CR}))
    ;   true
    ).
handle_anthropic_event("content_block_start", Agent, D) :- !,
    ( get_dict(index, D, Idx), integer(Idx) -> true ; Idx = 0 ),
    ( get_dict(content_block, D, CB), is_dict(CB), get_dict(type, CB, CBT) ->
        ( CBT == "tool_use" ->
            ( get_dict(id, CB, CID) -> true ; CID = "" ),
            ( get_dict(name, CB, Name) -> true ; Name = "" ),
            register_tool_start(Idx, CID, Name)
        ; CBT == "text", get_dict(text, CB, Txt), string(Txt), Txt \= "" ->
            emit_stream_text(Agent, Txt)
        ;   true
        )
    ;   true
    ).
handle_anthropic_event("content_block_delta", Agent, D) :- !,
    ( get_dict(index, D, Idx), integer(Idx) -> true ; Idx = 0 ),
    ( get_dict(delta, D, Delta), is_dict(Delta), get_dict(type, Delta, DT) ->
        ( DT == "text_delta", get_dict(text, Delta, Txt), string(Txt), Txt \= "" ->
            emit_stream_text(Agent, Txt)
        ; DT == "input_json_delta", get_dict(partial_json, Delta, PJ), string(PJ), PJ \= "" ->
            append_tool_args(Idx, PJ)
        ;   true
        )
    ;   true
    ).
handle_anthropic_event("message_delta", _, D) :- !,
    ( get_dict(delta, D, Delta), is_dict(Delta), get_dict(stop_reason, Delta, SR), string(SR), SR \= "" ->
        retractall(st_stop_reason(_)),
        assertz(st_stop_reason(SR))
    ;   true
    ),
    ( get_dict(usage, D, U), is_dict(U) ->
        ( st_usage(OldU) -> U0 = OldU ; U0 = j{in:0, out:0, cache_read:0} ),
        ( get_dict(output_tokens, U, OT), integer(OT) -> put_dict(out, U0, OT, U1) ; U1 = U0 ),
        ( get_dict(input_tokens, U, IT), integer(IT) -> put_dict(in, U1, IT, U2) ; U2 = U1 ),
        retractall(st_usage(_)),
        assertz(st_usage(U2))
    ;   true
    ).
handle_anthropic_event("message_stop", _, _) :- !,
    assertz(st_done_seen).
handle_anthropic_event(_, _, _).

collect_stream_text(Txt) :-
    st_text_rev(Rev),
    reverse(Rev, Parts),
    atomics_to_string(Parts, "", Txt).

collect_tool_calls(Calls) :-
    st_call_order(Ord),
    findall(call(CID, Name, InpDict), (
        member(CID, Ord),
        st_call_info(CID, Name, RevChunks),
        reverse(RevChunks, Chunks),
        atomics_to_string(Chunks, "", RawArgs0),
        trim_ws(RawArgs0, RawArgs),
        ( RawArgs \= "", catch(atom_json_dict(RawArgs, Parsed, [default_tag(j)]), _, fail), is_dict(Parsed) ->
            InpDict = Parsed
        ;   InpDict = j{}
        )
    ), Calls).
