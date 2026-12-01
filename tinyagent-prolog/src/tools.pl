:- module(ta_tools, [
    tool_schema/3,
    agent_tool/2,
    tools_for_agent/2,
    format_tools_markdown/2,
    format_tool_arg_summary/3,
    format_tool_result_summary/4,
    get_active_task_md/1,
    dispatch_tool/4,
    session_replay_transcript/0,
    run_subproc_merged/4,
    set_active_child/1,
    clear_active_child/0,
    kill_active_child/0
]).

:- use_module(library(lists)).
:- use_module(library(http/json)).
:- use_module(library(process)).
:- use_module(library(readutil)).
:- use_module(library(filesex)).
:- use_module(util).
:- use_module(term).
:- use_module(session).

:- discontiguous exec_tool/3.

:- dynamic active_child_pid/1.

set_active_child(PID) :-
    retractall(active_child_pid(_)),
    assertz(active_child_pid(PID)).

clear_active_child :-
    retractall(active_child_pid(_)).

kill_active_child :-
    ( active_child_pid(PID) ->
        kill_pgrp_sig(PID, '-TERM')
    ;   true
    ).

kill_pgrp_sig(PID, Sig) :-
    format(atom(Neg), '-~d', [PID]),
    catch(
        ( process_create(path(kill), [Sig, '--', Neg], [stdout(null), stderr(null), process(KP)]),
          process_wait(KP, _)
        ),
        _, true
    ).

kill_pgrp_and_reap(PID, GraceSec) :-
    kill_pgrp_sig(PID, '-TERM'),
    catch(process_wait(PID, _, [timeout(GraceSec)]), _, true),
    ( catch(process_wait(PID, Status, [timeout(0)]), _, Status = exited) ->
        ( Status == timeout ->
            kill_pgrp_sig(PID, '-KILL'),
            catch(process_wait(PID, _), _, true)
        ;   true
        )
    ;   true
    ).

% ── Declarative tool schema facts & agent capability rules ───────────────────

tool_schema(bash,
    "Run a shell command with bash -c. Returns stdout+stderr and exit status.",
    j{type:"object", properties:j{
        command:j{type:"string", description:"Shell command to execute"},
        timeout_s:j{type:"integer", description:"Timeout in seconds (default 120)"}
    }, required:["command"]}).

tool_schema(grep,
    "Search files using ripgrep (rg), respecting .gitignore.",
    j{type:"object", properties:j{
        pattern:j{type:"string", description:"Regex pattern to search for"},
        path:j{type:"string", description:"Optional file or directory path"},
        glob:j{type:"string", description:"Optional glob filter"},
        case_insensitive:j{type:"boolean", description:"Case-insensitive search"}
    }, required:["pattern"]}).

tool_schema(read,
    "Read a text file with optional line offset and limit (default 2000 lines). Rejects binary files.",
    j{type:"object", properties:j{
        path:j{type:"string", description:"File path to read"},
        offset:j{type:"integer", description:"Line offset to start reading from (0-based)"},
        limit:j{type:"integer", description:"Maximum number of lines to read (default 2000)"}
    }, required:["path"]}).

tool_schema(write,
    "Write content to a file, creating parent directories and overwriting if it exists.",
    j{type:"object", properties:j{
        path:j{type:"string", description:"File path to write"},
        content:j{type:"string", description:"Full file contents"}
    }, required:["path", "content"]}).

tool_schema(read_history,
    "Read rendered summaries of earlier session log entries, or expand a single entry by index.",
    j{type:"object", properties:j{
        offset:j{type:"integer", description:"0-based entry index to start scanning from (default 0)"},
        limit:j{type:"integer", description:"Max entries to return (default 20)"},
        types:j{type:"array", items:j{type:"string"}, description:"Filter by entry types"},
        role:j{type:"string", description:"Filter message entries by role"},
        query:j{type:"string", description:"Case-insensitive substring filter"},
        expand_index:j{type:"integer", description:"Return full JSON of this single 0-based entry index"}
    }}).

tool_schema(task_create,
    "Create a new active task list for this session, archiving any existing active task list.",
    j{type:"object", properties:j{
        title:j{type:"string", description:"Task list title"},
        items:j{type:"array", items:j{type:"string"}, description:"Task item descriptions"}
    }, required:["title", "items"]}).

tool_schema(task_update,
    "Update the status or text of an item in the active task list.",
    j{type:"object", properties:j{
        id:j{type:"string", description:"Task item id (e.g. t1)"},
        status:j{type:"string", enum:["pending","in_progress","done","skipped"], description:"New status"},
        text:j{type:"string", description:"New text"}
    }, required:["id"]}).

tool_schema(task_list,
    "Return the active task list formatted as markdown.",
    j{type:"object", properties:j{}}).

tool_schema(task_get_active,
    "Return the active task list JSON verbatim, or null if none exists.",
    j{type:"object", properties:j{}}).

tool_schema(delegate,
    "Delegate a task to a specialist sub-agent (explorer or planner) and return its final summary.",
    j{type:"object", properties:j{
        agent:j{type:"string", enum:["explorer","planner"], description:"Target specialist agent"},
        brief:j{type:"string", description:"Clear brief describing what the sub-agent should do"}
    }, required:["agent", "brief"]}).

agent_tool(explorer, T) :- member(T, [bash, grep, read, read_history]).
agent_tool(planner,  T) :- member(T, [grep, read, read_history, task_create, task_update, task_list, task_get_active, delegate]).
agent_tool(coder,    T) :- tool_schema(T, _, _).

tools_for_agent(Agent, Tools) :-
    findall(tool(Name, Desc, Schema), (
        agent_tool(Agent, Name),
        tool_schema(Name, Desc, Schema)
    ), Tools).

format_tools_markdown(Agent, Md) :-
    findall(Line, (
        agent_tool(Agent, Name),
        tool_schema(Name, Desc, _),
        format(string(Line), '- `~w`: ~s', [Name, Desc])
    ), Lines),
    atomics_to_string(Lines, "\n", Md).

% ── Transcript summaries ─────────────────────────────────────────────────────

format_tool_arg_summary(ToolName, InputDict, Summary) :-
    ( is_dict(InputDict) -> D = InputDict ; D = j{} ),
    ( ToolName == bash ->
        ( get_dict(command, D, Raw0) -> to_str(Raw0, Raw) ; Raw = "" )
    ; ( ToolName == read ; ToolName == write ) ->
        ( get_dict(path, D, Raw0) -> to_str(Raw0, Raw) ; Raw = "" )
    ; ToolName == grep ->
        ( get_dict(pattern, D, P0) -> to_str(P0, Pat) ; Pat = "" ),
        ( get_dict(path, D, Path0), to_str(Path0, Path), Path \= "" ->
            format(string(Raw), '~s in ~s', [Pat, Path])
        ;   Raw = Pat
        )
    ; ToolName == read_history ->
        ( get_dict(expand_index, D, EI), integer(EI) ->
            format(string(Raw), 'expand ~d', [EI])
        ;   ( get_dict(offset, D, Off), integer(Off) -> true ; Off = 0 ),
            ( get_dict(limit, D, Lim), integer(Lim), Lim > 0 -> true ; Lim = 20 ),
            format(string(Raw), '~d+~d', [Off, Lim])
        )
    ; ToolName == task_create ->
        ( get_dict(title, D, Raw0) -> to_str(Raw0, Raw) ; Raw = "" )
    ; ToolName == task_update ->
        ( get_dict(id, D, Id0) -> to_str(Id0, Id) ; Id = "" ),
        ( get_dict(status, D, St0), to_str(St0, St), St \= "" ->
            format(string(Raw), '~s ~s', [Id, St])
        ;   format(string(Raw), '~s text', [Id])
        )
    ;   Raw = ""
    ),
    truncate_chars(Raw, 80, true, Summary).

to_str(V, S) :-
    ( string(V) -> S = V
    ; atom(V) -> atom_string(V, S)
    ; number(V) -> number_string(V, S)
    ; S = ""
    ).

format_tool_result_summary(ToolName, Res, Summary, IsErrStyle) :-
    Res = tres(Content, IsErr, _Trunc, OrigBytes, Hint, Cancelled),
    ( ( Cancelled == true ; Content == "[cancelled by user]" ) ->
        Summary = "cancelled", IsErrStyle = false
    ; Hint \= "" ->
        Summary = Hint, IsErrStyle = false
    ; IsErr == true ->
        first_line_truncated(Content, 80, FL),
        format(string(Summary), 'error: ~s', [FL]),
        IsErrStyle = true
    ; ToolName == bash ->
        ( string_concat("killed after ", _, Content) ->
            first_line_truncated(Content, 80, Summary), IsErrStyle = false
        ;   extract_bash_exit(Content, ExitStr, Body),
            count_lines_spec(Body, Lines),
            format(string(Summary), '~s · ~d lines', [ExitStr, Lines]),
            IsErrStyle = false
        )
    ; ToolName == read ->
        count_lines_spec(Content, Lines),
        format(string(Summary), '~d lines', [Lines]),
        IsErrStyle = false
    ; ToolName == write ->
        ( catch(atom_json_dict(Content, WD, [default_tag(j)]), _, fail), get_dict(bytes_written, WD, NB) ->
            N = NB
        ;   N = OrigBytes
        ),
        format(string(Summary), '~d bytes', [N]),
        IsErrStyle = false
    ; ToolName == grep ->
        count_lines_spec(Content, N),
        trim_ws(Content, Tr),
        ( ( N =:= 0 ; Tr == "" ) -> Summary = "no matches"
        ; format(string(Summary), '~d matches', [N])
        ),
        IsErrStyle = false
    ; ToolName == read_history ->
        trim_ws(Content, Tr),
        ( string_concat("{", _, Tr) -> Summary = "1 entries"
        ; count_lines_spec(Content, N), format(string(Summary), '~d entries', [N])
        ),
        IsErrStyle = false
    ;   Summary = "ok", IsErrStyle = false
    ).

extract_bash_exit(Content, ExitStr, Body) :-
    ( sub_string(Content, Before, 6, After, "\nexit="),
      \+ (sub_string(Content, B2, 6, _, "\nexit="), B2 > Before) ->
        sub_string(Content, 0, Before, _, B0),
        string_concat(B0, "\n", Body),
        Start is Before + 1,
        Len is After + 5,
        sub_string(Content, Start, Len, 0, Ex0),
        trim_ws(Ex0, ExitStr)
    ; string_concat("exit=", _, Content) ->
        trim_ws(Content, ExitStr),
        Body = ""
    ;   ExitStr = "exit=0", Body = Content
    ).

% ── Replay on --resume ───────────────────────────────────────────────────────

session_replay_transcript :-
    session_info(_, _, _, _, RootAgent),
    atom_string(RootAgent, RootStr),
    session_entries(Entries),
    replay_entries(Entries, RootStr, []).

replay_entries([], _, _).
replay_entries([entry(_, _, D)|Rest], RootStr, TNames) :-
    get_dict(type, D, Typ),
    ( Typ == "message", get_dict(role, D, "user") ->
        ( get_dict(agent, D, Ag), Ag == RootStr ->
            extract_text_blocks(D, Txt),
            ( use_color -> format(string(Out), '\x1b[1m>\x1b[0m ~s\n', [Txt])
            ; format(string(Out), '> ~s\n', [Txt])
            ),
            write_stdout(Out)
        ;   true
        ),
        replay_entries(Rest, RootStr, TNames)
    ; Typ == "message", get_dict(role, D, "assistant") ->
        ( get_dict(agent, D, AgStr), atom_string(AgAtom, AgStr) -> true ; AgAtom = coder ),
        extract_text_blocks(D, Txt),
        ( Txt \= "" ->
            print_agent_prefix(AgAtom),
            write_stdout(Txt),
            ( string_concat(_, "\n", Txt) -> true ; write_stdout("\n") )
        ;   true
        ),
        ( get_dict(stop_reason, D, "cancelled") -> print_cancelled_line ; true ),
        replay_entries(Rest, RootStr, TNames)
    ; Typ == "tool_use" ->
        get_dict(call_id, D, CID),
        get_dict(name, D, NameStr),
        atom_string(NameAtom, NameStr),
        ( NameAtom == delegate -> true
        ;   ( get_dict(input, D, Inp) -> true ; Inp = j{} ),
            format_tool_arg_summary(NameAtom, Inp, ASum),
            print_tool_call_line(NameAtom, ASum)
        ),
        replay_entries(Rest, RootStr, [CID-NameAtom|TNames])
    ; Typ == "tool_result" ->
        get_dict(call_id, D, CID),
        ( memberchk(CID-TName, TNames) -> true ; TName = unknown ),
        ( TName == delegate -> true
        ;   ( get_dict(content, D, C) -> true ; C = "" ),
            ( get_dict(is_error, D, IE) -> true ; IE = false ),
            ( get_dict(truncated, D, Tr) -> true ; Tr = false ),
            ( get_dict(original_bytes, D, OB) -> true ; OB = 0 ),
            format_tool_result_summary(TName, tres(C, IE, Tr, OB, "", false), RSum, ErrStyle),
            print_tool_result_line(RSum, ErrStyle)
        ),
        replay_entries(Rest, RootStr, TNames)
    ; Typ == "delegate_start" ->
        get_dict(to, D, To),
        get_dict(brief, D, Brief),
        print_delegate_start_line(To, Brief),
        replay_entries(Rest, RootStr, TNames)
    ; Typ == "delegate_end" ->
        get_dict(summary, D, Sum),
        utf8_byte_length(Sum, Len),
        print_delegate_end_line(Len),
        replay_entries(Rest, RootStr, TNames)
    ;   replay_entries(Rest, RootStr, TNames)
    ).

extract_text_blocks(D, Txt) :-
    ( get_dict(content, D, C) ->
        ( is_list(C) ->
            findall(T, (member(B, C), is_dict(B), get_dict(type, B, "text"), get_dict(text, B, T)), Parts),
            atomics_to_string(Parts, "", Txt)
        ;   to_str(C, Txt)
        )
    ;   Txt = ""
    ).

% ── Subprocess execution with process-group timeout & SIGINT cancel ──────────

run_subproc_merged(ExeSpec, Args, TimeoutS, Result) :-
    catch(
        ( process_create(ExeSpec, Args, [
              detached(true),
              stdin(null),
              stdout(pipe(Out)),
              stderr(pipe(Err)),
              process(PID)
          ]),
          set_stream(Out, encoding(octet)),
          set_stream(Err, encoding(octet)),
          set_active_child(PID),
          get_time(StartT),
          Deadline is StartT + TimeoutS,
          catch(
              drain_pipes([Out, Err], PID, Deadline, TimeoutS, [], Bytes, DrainStatus),
              ta_cancelled,
              ( kill_pgrp_and_reap(PID, 0.5),
                Bytes = [],
                DrainStatus = cancelled
              )
          ),
          clear_active_child,
          catch(close(Out), _, true),
          catch(close(Err), _, true),
          ( DrainStatus == cancelled ->
              Result = subproc("", 0, false, true, false, "")
          ; DrainStatus == timed_out ->
              kill_pgrp_and_reap(PID, 2.0),
              Result = subproc("", 0, true, false, false, "")
          ;   catch(process_wait(PID, WaitSt), _, WaitSt = exit(1)),
              ( WaitSt = exit(Code) -> true
              ; WaitSt = killed(Sig) -> Code is 128 + Sig
              ; Code = 1
              ),
              bytes_to_utf8_string(Bytes, OutStr),
              Result = subproc(OutStr, Code, false, false, false, "")
          )
        ),
        E,
        ( clear_active_child,
          format(string(EMsg), '~w', [E]),
          Result = subproc("", 127, false, false, true, EMsg)
        )
    ).

drain_pipes([], _, _, _, Acc, BytesOut, eof) :- !,
    reverse(Acc, BytesOut).
drain_pipes(Streams, PID, Deadline, TimeoutS, Acc, BytesOut, Status) :-
    get_time(Now),
    ( TimeoutS > 0, Now >= Deadline ->
        reverse(Acc, BytesOut),
        Status = timed_out
    ;   Rem is max(0.01, min(0.05, Deadline - Now)),
        wait_for_input(Streams, Ready, Rem),
        ( Ready == [] ->
            drain_pipes(Streams, PID, Deadline, TimeoutS, Acc, BytesOut, Status)
        ;   read_ready_pipes(Ready, Streams, Streams1, Acc, Acc1),
            drain_pipes(Streams1, PID, Deadline, TimeoutS, Acc1, BytesOut, Status)
        )
    ).

read_ready_pipes([], Streams, Streams, Acc, Acc).
read_ready_pipes([S|Rs], Streams0, StreamsOut, Acc0, AccOut) :-
    fill_buffer(S),
    read_pending_codes(S, Chunk, []),
    ( Chunk == [] ->
        select(S, Streams0, Streams1),
        Acc1 = Acc0
    ;   Streams1 = Streams0,
        reverse(Chunk, RChunk),
        append(RChunk, Acc0, Acc1)
    ),
    read_ready_pipes(Rs, Streams1, StreamsOut, Acc1, AccOut).

bytes_to_utf8_string(Bytes, Str) :-
    decode_utf8_safe(Bytes, Codes),
    string_codes(Str, Codes).

decode_utf8_safe([], []).
decode_utf8_safe([B0|Bs], [B0|Rest]) :- B0 < 0x80, !, decode_utf8_safe(Bs, Rest).
decode_utf8_safe([B0,B1|Bs], [CP|Rest]) :-
    B0 >= 0xC0, B0 < 0xE0, !,
    CP is ((B0 /\ 0x1F) << 6) \/ (B1 /\ 0x3F),
    decode_utf8_safe(Bs, Rest).
decode_utf8_safe([B0,B1,B2|Bs], [CP|Rest]) :-
    B0 >= 0xE0, B0 < 0xF0, !,
    CP is ((B0 /\ 0x0F) << 12) \/ ((B1 /\ 0x3F) << 6) \/ (B2 /\ 0x3F),
    decode_utf8_safe(Bs, Rest).
decode_utf8_safe([B0,B1,B2,B3|Bs], [CP|Rest]) :-
    B0 >= 0xF0, B0 < 0xF8, !,
    CP is ((B0 /\ 0x07) << 18) \/ ((B1 /\ 0x3F) << 12) \/ ((B2 /\ 0x3F) << 6) \/ (B3 /\ 0x3F),
    decode_utf8_safe(Bs, Rest).
decode_utf8_safe([_|Bs], [0xFFFD|Rest]) :- decode_utf8_safe(Bs, Rest).

truncate_output(Str, Out, Trunc, OrigBytes) :-
    utf8_byte_length(Str, OrigBytes),
    ( OrigBytes > 102400 ->
        sub_string(Str, 0, 102400, _, S1), T1 = true
    ;   S1 = Str, T1 = false
    ),
    split_string(S1, "\n", "", Parts),
    length(Parts, NP),
    ( NP > 2001 ->
        take_n_2000(2000, Parts, Kept),
        atomics_to_string(Kept, "\n", S2),
        T2 = true
    ;   S2 = S1, T2 = T1
    ),
    Trunc = T2,
    ( Trunc == true ->
        format(string(Out), '~s\n[output truncated: ~d bytes total]', [S2, OrigBytes])
    ;   Out = S2
    ).

take_n_2000(0, _, []) :- !.
take_n_2000(_, [], []) :- !.
take_n_2000(N, [H|T], [H|R]) :- N1 is N - 1, take_n_2000(N1, T, R).

% ── Tool dispatch & implementations ──────────────────────────────────────────

dispatch_tool(Agent, ToolName, InputDict, Res) :-
    ( \+ agent_tool(Agent, ToolName) ->
        format(string(Msg), 'unknown or disallowed tool: ~w', [ToolName]),
        Res = tres(Msg, true, false, 0, "", false)
    ;   ( is_dict(InputDict) -> D = InputDict ; D = j{} ),
        exec_tool(ToolName, D, Res)
    ).

exec_tool(bash, D, Res) :- !,
    ( get_dict(command, D, Cmd0), to_str(Cmd0, Cmd), Cmd \= "" ->
        ( get_dict(timeout_s, D, TO0), integer(TO0), TO0 > 0 -> TO = TO0 ; TO = 120 ),
        run_subproc_merged(path(bash), ['-c', Cmd], TO, subproc(OutStr, Code, TimedOut, Cancelled, SpawnErr, EMsg)),
        ( SpawnErr == true ->
            Res = tres(EMsg, true, false, 0, "", false)
        ; Cancelled == true ->
            Res = tres("[cancelled by user]", true, false, 19, "cancelled", true)
        ; TimedOut == true ->
            format(string(Msg), 'killed after ~ds timeout', [TO]),
            Res = tres(Msg, true, false, 0, Msg, false)
        ;   truncate_output(OutStr, Body, Trunc, Orig),
            count_lines_spec(OutStr, Lines),
            ( Body == "" ->
                format(string(Content), 'exit=~d', [Code])
            ; string_concat(_, "\n", Body) ->
                format(string(Content), '~sexit=~d', [Body, Code])
            ;   format(string(Content), '~s\nexit=~d', [Body, Code])
            ),
            format(string(Hint), 'exit=~d · ~d lines', [Code, Lines]),
            Res = tres(Content, false, Trunc, Orig, Hint, false)
        )
    ;   Res = tres("missing required parameter: command", true, false, 0, "", false)
    ).

exec_tool(grep, D, Res) :- !,
    ( get_dict(pattern, D, Pat0), to_str(Pat0, Pat), Pat \= "" ->
        ( get_dict(path, D, P0), to_str(P0, Path), Path \= "" -> HasPath = true ; HasPath = false, Path = "" ),
        ( get_dict(glob, D, G0), to_str(G0, Glob), Glob \= "" -> HasGlob = true ; HasGlob = false, Glob = "" ),
        ( get_dict(case_insensitive, D, true) -> CI = true ; CI = false ),
        build_rg_args(CI, HasGlob, Glob, Pat, HasPath, Path, RgArgs),
        run_subproc_merged(path(rg), RgArgs, 60, SR0),
        ( (SR0 = subproc(_, 127, _, _, _, _) ; SR0 = subproc(_, _, _, _, true, _)) ->
            build_grep_args(CI, HasGlob, Glob, Pat, HasPath, Path, GArgs),
            run_subproc_merged(path(grep), GArgs, 60, SR)
        ;   SR = SR0
        ),
        SR = subproc(OutStr, Code, TimedOut, Cancelled, _SpawnErr, _),
        ( Cancelled == true ->
            Res = tres("[cancelled by user]", true, false, 19, "cancelled", true)
        ; TimedOut == true ->
            Res = tres("grep timed out", true, false, 0, "", false)
        ; Code >= 2 ->
            trim_ws(OutStr, Tr),
            ( Tr == "" -> format(string(Msg), 'grep failed with exit ~d', [Code]) ; Msg = Tr ),
            Res = tres(Msg, true, false, 0, "", false)
        ;   truncate_output(OutStr, Body, Trunc, Orig),
            Res = tres(Body, false, Trunc, Orig, "", false)
        )
    ;   Res = tres("missing required parameter: pattern", true, false, 0, "", false)
    ).

build_rg_args(CI, HasGlob, Glob, Pat, HasPath, Path, Args) :-
    A0 = ['--line-number', '--no-heading', '--color=never'],
    ( CI == true -> append(A0, ['-i'], A1) ; A1 = A0 ),
    ( HasGlob == true -> append(A1, ['-g', Glob], A2) ; A2 = A1 ),
    append(A2, ['--', Pat], A3),
    ( HasPath == true -> append(A3, [Path], Args) ; Args = A3 ).

build_grep_args(CI, HasGlob, Glob, Pat, HasPath, Path, Args) :-
    A0 = ['-R', '-n'],
    ( CI == true -> append(A0, ['-i'], A1) ; A1 = A0 ),
    ( HasGlob == true -> format(string(Inc), '--include=~s', [Glob]), append(A1, [Inc], A2) ; A2 = A1 ),
    ( HasPath == true -> P = Path ; P = "." ),
    append(A2, ['--', Pat, P], Args).

exec_tool(read, D, Res) :- !,
    ( get_dict(path, D, P0), to_str(P0, Path), Path \= "" ->
        ( get_dict(offset, D, Off0), integer(Off0), Off0 >= 0 -> Off = Off0 ; Off = 0 ),
        ( get_dict(limit, D, Lim0), integer(Lim0), Lim0 > 0 -> Lim = Lim0 ; Lim = 2000 ),
        ( exists_directory(Path) ->
            format(string(Msg), 'cannot read directory: ~s', [Path]),
            Res = tres(Msg, true, false, 0, "", false)
        ; \+ exists_file(Path) ->
            format(string(Msg), 'failed to read ~s', [Path]),
            Res = tres(Msg, true, false, 0, "", false)
        ; file_has_nul(Path) ->
            format(string(Msg), 'cannot read binary file: ~s', [Path]),
            Res = tres(Msg, true, false, 0, "", false)
        ; catch(read_file_to_string(Path, Content, [encoding(utf8)]), _, fail) ->
            utf8_byte_length(Content, Orig),
            ( Content == "" ->
                Res = tres("", false, false, 0, "", false)
            ;   split_lines_preserve(Content, Lines),
                length(Lines, Total),
                ( Off >= Total ->
                    Res = tres("", false, false, Orig, "", false)
                ;   drop_n_tools(Off, Lines, Tail),
                    take_n_2000(Lim, Tail, Sliced),
                    atomics_to_string(Sliced, "", Out),
                    ( Off + Lim < Total -> Trunc = true ; Trunc = false ),
                    Res = tres(Out, false, Trunc, Orig, "", false)
                )
            )
        ;   format(string(Msg), 'failed to read ~s', [Path]),
            Res = tres(Msg, true, false, 0, "", false)
        )
    ;   Res = tres("missing required parameter: path", true, false, 0, "", false)
    ).

file_has_nul(Path) :-
    setup_call_cleanup(
        open(Path, read, In, [type(binary)]),
        check_nul_stream(In, 8192),
        close(In)
    ).

check_nul_stream(_, 0) :- !, fail.
check_nul_stream(In, N) :-
    get_byte(In, B),
    ( B =:= -1 -> fail
    ; B =:= 0 -> true
    ; N1 is N - 1, check_nul_stream(In, N1)
    ).

split_lines_preserve(Str, Lines) :-
    string_codes(Str, Codes),
    split_codes_nl(Codes, [], Lines).

split_codes_nl([], [], []) :- !.
split_codes_nl([], Acc, [Line]) :- !, reverse(Acc, R), string_codes(Line, R).
split_codes_nl([10|T], Acc, [Line|Rest]) :- !,
    reverse([10|Acc], R),
    string_codes(Line, R),
    split_codes_nl(T, [], Rest).
split_codes_nl([C|T], Acc, Lines) :-
    split_codes_nl(T, [C|Acc], Lines).

drop_n_tools(0, L, L) :- !.
drop_n_tools(_, [], []) :- !.
drop_n_tools(N, [_|T], R) :- N1 is N - 1, drop_n_tools(N1, T, R).

exec_tool(write, D, Res) :- !,
    ( get_dict(path, D, P0), to_str(P0, Path), Path \= "" ->
        ( get_dict(content, D, C0), to_str(C0, Content) ->
            file_directory_name(Path, Parent),
            ( Parent \= "", Parent \= ".", Parent \= "/", \+ exists_directory(Parent) ->
                make_directory_path(Parent)
            ;   true
            ),
            ( catch(
                  setup_call_cleanup(
                      open(Path, write, Out, [encoding(utf8)]),
                      write(Out, Content),
                      close(Out)
                  ),
                  _, fail
              ) ->
                utf8_byte_length(Content, N),
                format(string(OutJson), '{"bytes_written":~d}', [N]),
                Res = tres(OutJson, false, false, N, "", false)
            ;   format(string(Msg), 'failed to write ~s', [Path]),
                Res = tres(Msg, true, false, 0, "", false)
            )
        ;   Res = tres("missing required parameter: content", true, false, 0, "", false)
        )
    ;   Res = tres("missing required parameter: path", true, false, 0, "", false)
    ).

% read_history — powered by Prolog backtracking + findall/3!
exec_tool(read_history, D, Res) :- !,
    session_entries(Entries),
    ( get_dict(expand_index, D, EI), integer(EI) ->
        ( member(entry(EI, Raw, _), Entries) ->
            utf8_byte_length(Raw, OB),
            Res = tres(Raw, false, false, OB, "", false)
        ;   format(string(Msg), 'expand_index ~d out of range', [EI]),
            Res = tres(Msg, true, false, 0, "", false)
        )
    ;   ( get_dict(offset, D, Off0), integer(Off0), Off0 >= 0 -> Off = Off0 ; Off = 0 ),
        ( get_dict(limit, D, Lim0), integer(Lim0), Lim0 > 0 -> Lim = Lim0 ; Lim = 20 ),
        ( get_dict(types, D, Ts), is_list(Ts) -> Types = Ts ; Types = [] ),
        ( get_dict(role, D, R0), to_str(R0, RoleF) -> true ; RoleF = "" ),
        ( get_dict(query, D, Q0), to_str(Q0, QueryF) -> string_lower(QueryF, QLow) ; QLow = "" ),
        findall(CID-TN, (
            member(entry(_, _, ED), Entries),
            get_dict(type, ED, "tool_use"),
            get_dict(call_id, ED, CID),
            get_dict(name, ED, TN)
        ), TMap),
        findall(Rendered, (
            member(entry(Idx, _, ED), Entries),
            Idx >= Off,
            get_dict(type, ED, Typ),
            ( Types == [] ; member(Typ, Types) ),
            ( RoleF == "" ; (Typ == "message", get_dict(role, ED, RoleF)) ),
            render_history_entry(Idx, ED, TMap, Rendered),
            ( QLow == "" ; (string_lower(Rendered, RLow), sub_string(RLow, _, _, _, QLow)) )
        ), AllMatched),
        take_n_2000(Lim, AllMatched, Capped),
        atomics_to_string(Capped, "\n", Out),
        utf8_byte_length(Out, OB),
        Res = tres(Out, false, false, OB, "", false)
    ).

render_history_entry(Idx, D, TMap, Line) :-
    get_dict(type, D, Typ),
    ( get_dict(ts, D, Ts) -> true ; Ts = "" ),
    ( Typ == "session_start" ->
        Who = "-",
        ( get_dict(cwd, D, Cwd) -> true ; Cwd = "" ),
        ( get_dict(agent, D, Ag) -> true ; Ag = "" ),
        ( get_dict(model, D, Mod) -> true ; Mod = "" ),
        format(string(Prev), 'cwd=~s agent=~s model=~s', [Cwd, Ag, Mod])
    ; Typ == "message" ->
        ( get_dict(agent, D, Ag) -> true ; Ag = "" ),
        ( get_dict(role, D, Role) -> true ; Role = "" ),
        format(string(Who), '~s/~s', [Ag, Role]),
        message_preview(D, Prev)
    ; Typ == "tool_use" ->
        ( get_dict(agent, D, Ag) -> true ; Ag = "" ),
        ( get_dict(name, D, Name) -> true ; Name = "" ),
        format(string(Who), '~s/~s', [Ag, Name]),
        ( get_dict(input, D, Inp) ->
            with_output_to(string(Prev), json_write_dict(current_output, Inp, [width(0)]))
        ;   Prev = "{}"
        )
    ; Typ == "tool_result" ->
        ( get_dict(agent, D, Ag) -> true ; Ag = "" ),
        ( get_dict(call_id, D, CID), memberchk(CID-TN, TMap) -> true ; TN = "tool" ),
        format(string(Who), '~s/~s', [Ag, TN]),
        ( get_dict(content, D, Prev) -> true ; Prev = "" )
    ; Typ == "delegate_start" ->
        ( get_dict(from, D, F) -> true ; F = "" ),
        ( get_dict(to, D, T) -> true ; T = "" ),
        format(string(Who), '~s→~s', [F, T]),
        ( get_dict(brief, D, Prev) -> true ; Prev = "" )
    ; Typ == "delegate_end" ->
        ( get_dict(from, D, F) -> true ; F = "" ),
        ( get_dict(to, D, T) -> true ; T = "" ),
        format(string(Who), '~s→~s', [F, T]),
        ( get_dict(summary, D, Prev) -> true ; Prev = "" )
    ;   Who = "-", Prev = ""
    ),
    truncate_chars(Prev, 200, true, ShortPrev),
    format(string(Line), '[~d] ~s ~s ~s: ~s', [Idx, Ts, Typ, Who, ShortPrev]).

message_preview(D, Prev) :-
    ( get_dict(content, D, C) ->
        ( is_list(C) ->
            findall(P, (
                member(B, C), is_dict(B), get_dict(type, B, BT),
                ( BT == "text", get_dict(text, B, P)
                ; BT == "tool_use", get_dict(name, B, N), format(string(P), '[tool_use ~s]', [N])
                ; BT == "tool_result", get_dict(content, B, P)
                )
            ), Parts),
            atomics_to_string(Parts, " ", Prev)
        ;   to_str(C, Prev)
        )
    ;   Prev = ""
    ).

% ── Task list tools ──────────────────────────────────────────────────────────

session_task_dir(TDir) :-
    session_id(Id),
    sessions_dir(SDir),
    format(string(TDir), '~s/~s', [SDir, Id]).

find_active_task_file(Path) :-
    session_task_dir(TDir),
    exists_directory(TDir),
    directory_files(TDir, Files),
    findall(Name, (
        member(NA, Files),
        atom_string(NA, Name),
        string_concat("tasks-", _, Name),
        string_concat(_, ".json", Name),
        format(string(FP), '~s/~s', [TDir, Name]),
        exists_file(FP)
    ), Matches),
    Matches \= [],
    sort(Matches, Sorted),
    last(Sorted, Best),
    format(string(Path), '~s/~s', [TDir, Best]).

task_mark("done",        "x") :- !.
task_mark("in_progress", "~") :- !.
task_mark("skipped",     "-") :- !.
task_mark(_,             " ").

format_task_list_md(TL, Md) :-
    get_dict(items, TL, Items),
    findall(Line, (
        member(It, Items),
        get_dict(id, It, Id),
        get_dict(status, It, St),
        get_dict(text, It, Txt),
        task_mark(St, M),
        format(string(Line), '- [~s] ~s ~s', [M, Id, Txt])
    ), Lines),
    atomics_to_string(Lines, "\n", Md).

get_active_task_md(Md) :-
    ( find_active_task_file(Path),
      catch(read_file_to_string(Path, S, [encoding(utf8)]), _, fail),
      catch(atom_json_dict(S, TL, [default_tag(j)]), _, fail) ->
        format_task_list_md(TL, Md)
    ;   Md = "none"
    ).

exec_tool(task_create, D, Res) :- !,
    ( get_dict(title, D, T0), to_str(T0, Title), Title \= "" ->
        ( get_dict(items, D, Items0), is_list(Items0) ->
            session_task_dir(TDir),
            ensure_private_dir(TDir),
            ( find_active_task_file(OldPath) ->
                format(string(ArchDir), '~s/archive', [TDir]),
                ensure_private_dir(ArchDir),
                file_base_name(OldPath, Base),
                format(string(Dst), '~s/~s', [ArchDir, Base]),
                rename_file(OldPath, Dst)
            ;   true
            ),
            generate_uuid(Uid),
            now_rfc3339_ms(Now),
            session_id(Sid),
            build_task_items(Items0, 1, Items),
            TL = j{id:Uid, session_id:Sid, created_at:Now, updated_at:Now, title:Title, items:Items},
            format(string(NewPath), '~s/tasks-~s.json', [TDir, Uid]),
            setup_call_cleanup(
                open(NewPath, write, Out, [encoding(utf8)]),
                ( json_write_dict(Out, TL, []), nl(Out) ),
                close(Out)
            ),
            set_file_mode(NewPath, '600'),
            format_task_list_md(TL, Md),
            utf8_byte_length(Md, OB),
            Res = tres(Md, false, false, OB, "", false)
        ;   Res = tres("missing required parameter: items", true, false, 0, "", false)
        )
    ;   Res = tres("missing required parameter: title", true, false, 0, "", false)
    ).

build_task_items([], _, []).
build_task_items([Txt0|Rest], N, [j{id:Id, status:"pending", text:Txt}|Items]) :-
    to_str(Txt0, Txt),
    format(string(Id), 't~d', [N]),
    N1 is N + 1,
    build_task_items(Rest, N1, Items).

exec_tool(task_update, D, Res) :- !,
    ( get_dict(id, D, Id0), to_str(Id0, TId), TId \= "" ->
        ( find_active_task_file(Path),
          catch(read_file_to_string(Path, S, [encoding(utf8)]), _, fail),
          catch(atom_json_dict(S, TL, [default_tag(j)]), _, fail) ->
            get_dict(items, TL, Items),
            ( get_dict(status, D, St0), to_str(St0, NewSt), NewSt \= "" ->
                ( memberchk(NewSt, ["pending","in_progress","done","skipped"]) ->
                    StOpt = some(NewSt)
                ;   format(string(EM), 'invalid status: ~s', [NewSt]),
                    Res = tres(EM, true, false, 0, "", false),
                    StOpt = invalid
                )
            ;   StOpt = none
            ),
            ( StOpt == invalid -> true
            ;   ( get_dict(text, D, Tx0), to_str(Tx0, NewTx), NewTx \= "" -> TxOpt = some(NewTx) ; TxOpt = none ),
                ( update_task_item(Items, TId, StOpt, TxOpt, Items1) ->
                    now_rfc3339_ms(Now),
                    put_dict(j{items:Items1, updated_at:Now}, TL, TL1),
                    setup_call_cleanup(
                        open(Path, write, Out, [encoding(utf8)]),
                        ( json_write_dict(Out, TL1, []), nl(Out) ),
                        close(Out)
                    ),
                    format_task_list_md(TL1, Md),
                    utf8_byte_length(Md, OB),
                    Res = tres(Md, false, false, OB, "", false)
                ;   format(string(EM), 'task not found: ~s', [TId]),
                    Res = tres(EM, true, false, 0, "", false)
                )
            )
        ;   Res = tres("no active task list", true, false, 0, "", false)
        )
    ;   Res = tres("missing required parameter: id", true, false, 0, "", false)
    ).

update_task_item([It|Rest], TId, StOpt, TxOpt, [It2|Rest]) :-
    get_dict(id, It, TId), !,
    ( StOpt = some(S) -> put_dict(status, It, S, It1) ; It1 = It ),
    ( TxOpt = some(T) -> put_dict(text, It1, T, It2) ; It2 = It1 ).
update_task_item([It|Rest], TId, StOpt, TxOpt, [It|Rest1]) :-
    update_task_item(Rest, TId, StOpt, TxOpt, Rest1).

exec_tool(task_list, _, Res) :- !,
    ( find_active_task_file(Path),
      catch(read_file_to_string(Path, S, [encoding(utf8)]), _, fail),
      catch(atom_json_dict(S, TL, [default_tag(j)]), _, fail) ->
        format_task_list_md(TL, Md),
        utf8_byte_length(Md, OB),
        Res = tres(Md, false, false, OB, "", false)
    ;   Res = tres("no active task list", false, false, 19, "", false)
    ).

exec_tool(task_get_active, _, Res) :- !,
    ( find_active_task_file(Path),
      catch(read_file_to_string(Path, S, [encoding(utf8)]), _, fail) ->
        utf8_byte_length(S, OB),
        Res = tres(S, false, false, OB, "", false)
    ;   Res = tres("null", false, false, 4, "", false)
    ).
