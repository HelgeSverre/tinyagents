:- module(ta_agent, [
    run_agent_loop/4
]).

:- use_module(library(lists)).
:- use_module(util).
:- use_module(prompts).
:- use_module(term).
:- use_module(session).
:- use_module(tools).
:- use_module(provider).

run_agent_loop(Cfg, Agent, IsSubagent, Result) :-
    agent_loop(1, Cfg, Agent, IsSubagent, "", Result).

agent_loop(Round, _, _, IsSubagent, _, Result) :-
    Round > 50, !,
    ( IsSubagent == false -> print_error_line("stopped after 50 model round-trips") ; true ),
    Result = turn_res(loop_cap, "", "stopped after 50 model round-trips").

agent_loop(Round, Cfg, Agent, IsSubagent, LastText0, Result) :-
    get_dict(context_window, Cfg, CtxWin),
    get_dict(agents, Cfg, Agents),
    get_dict(Agent, Agents, ACfg),
    get_dict(model, ACfg, Model),
    atom_string(Agent, AgentStr),

    session_build_request(Agent, CtxWin, Messages, Manifest),
    session_info(_, _, Cwd, Branch, _),
    format_tools_markdown(Agent, ToolsMd),
    get_active_task_md(TaskMd),
    render_system_prompt(Agent, Model, Cwd, Branch, ToolsMd, TaskMd, Manifest, SysPrompt),

    provider_stream(Cfg, Agent, SysPrompt, Messages, StreamOut),
    StreamOut = stream_res(Status, ErrMsg, Text, Calls, UsageOpt, StopReason),

    ( Status == cancelled ->
        ( Text \= "" ->
            session_append_entry(j{
                type: "message",
                role: "assistant",
                agent: AgentStr,
                content: [j{type:"text", text:Text}],
                stop_reason: "cancelled"
            })
        ;   true
        ),
        ( IsSubagent == false -> print_cancelled_line ; true ),
        Result = turn_res(cancelled, "", "")
    ; Status == error ->
        ( IsSubagent == false -> print_error_line(ErrMsg) ; true ),
        Result = turn_res(error, "", ErrMsg)
    ;   ( Text \= "" -> LastText1 = Text, TextBlks = [j{type:"text", text:Text}]
        ; LastText1 = LastText0, TextBlks = []
        ),
        maplist(call_to_block, Calls, CallBlks),
        append(TextBlks, CallBlks, AsstBlks),
        ( AsstBlks \= [] ->
            Msg0 = j{type:"message", role:"assistant", agent:AgentStr, content:AsstBlks, stop_reason:StopReason},
            ( UsageOpt = some(U) -> put_dict(usage, Msg0, U, Msg1) ; Msg1 = Msg0 ),
            session_append_entry(Msg1)
        ;   true
        ),
        ( Calls == [] ->
            ( StopReason == "max_tokens" -> FinalSt = max_tokens ; FinalSt = end_turn ),
            Result = turn_res(FinalSt, LastText1, "")
        ;   execute_calls(Calls, Cfg, Agent, AgentStr, IsSubagent, CallOutcome),
            ( CallOutcome == continue ->
                Round1 is Round + 1,
                agent_loop(Round1, Cfg, Agent, IsSubagent, LastText1, Result)
            ;   Result = CallOutcome
            )
        )
    ).

call_to_block(call(CID, Name, InpDict), j{type:"tool_use", id:CID, name:Name, input:InpDict}).

execute_calls([], _, _, _, _, continue).
execute_calls([call(CID, NameStr, InpDict)|Rest], Cfg, Agent, AgentStr, IsSubagent, Outcome) :-
    session_append_entry(j{
        type: "tool_use",
        agent: AgentStr,
        call_id: CID,
        name: NameStr,
        input: InpDict
    }),
    atom_string(ToolAtom, NameStr),
    ( ToolAtom == delegate ->
        execute_delegate(Cfg, Agent, AgentStr, CID, InpDict, DelRes, DelAbort),
        ( DelAbort = abort(cancelled, _) ->
            session_append_entry(j{
                type: "tool_result", agent: AgentStr, call_id: CID,
                is_error: true, content: "[cancelled by user]", truncated: false, original_bytes: 19
            }),
            ( IsSubagent == false -> print_cancelled_line ; true ),
            Outcome = turn_res(cancelled, "", "")
        ; DelAbort = abort(error, EM) ->
            Outcome = turn_res(error, "", EM)
        ;   DelRes = tres(DC, DIE, DTr, DOB, _, _),
            session_append_entry(j{
                type: "tool_result", agent: AgentStr, call_id: CID,
                is_error: DIE, content: DC, truncated: DTr, original_bytes: DOB
            }),
            execute_calls(Rest, Cfg, Agent, AgentStr, IsSubagent, Outcome)
        )
    ;   format_tool_arg_summary(ToolAtom, InpDict, ArgSum),
        print_tool_call_line(ToolAtom, ArgSum),
        dispatch_tool(Agent, ToolAtom, InpDict, Res),
        format_tool_result_summary(ToolAtom, Res, ResSum, ErrStyle),
        print_tool_result_line(ResSum, ErrStyle),
        Res = tres(RC, RIE, RTr, ROB, _, Cancelled),
        session_append_entry(j{
            type: "tool_result", agent: AgentStr, call_id: CID,
            is_error: RIE, content: RC, truncated: RTr, original_bytes: ROB
        }),
        ( Cancelled == true ->
            ( IsSubagent == false -> print_cancelled_line ; true ),
            Outcome = turn_res(cancelled, "", "")
        ;   execute_calls(Rest, Cfg, Agent, AgentStr, IsSubagent, Outcome)
        )
    ).

execute_delegate(Cfg, Caller, CallerStr, CID, InpDict, Res, Abort) :-
    ( is_dict(InpDict), get_dict(agent, InpDict, T0), string(T0) -> TargetStr = T0 ; TargetStr = "" ),
    ( is_dict(InpDict), get_dict(brief, InpDict, B0), string(B0) -> Brief = B0 ; Brief = "" ),
    print_delegate_start_line(TargetStr, Brief),
    ( \+ agent_tool(Caller, delegate) ->
        format(string(Msg), '~w cannot delegate', [Caller]),
        reject_delegate(Msg, Res, Abort)
    ; \+ (atom_string(TargetAtom, TargetStr), memberchk(TargetAtom, [coder, planner, explorer])) ->
        format(string(Msg), 'unknown agent: ~s', [TargetStr]),
        reject_delegate(Msg, Res, Abort)
    ; atom_string(TargetAtom, TargetStr), TargetAtom == Caller ->
        format(string(Msg), 'cannot delegate to self (~s)', [TargetStr]),
        reject_delegate(Msg, Res, Abort)
    ; atom_string(TargetAtom, TargetStr), TargetAtom == coder ->
        reject_delegate("cannot delegate to coder (only explorer or planner)", Res, Abort)
    ;   atom_string(TargetAtom, TargetStr),
        session_append_entry(j{
            type: "delegate_start",
            from: CallerStr,
            to: TargetStr,
            parent_call_id: CID,
            brief: Brief
        }),
        session_append_entry(j{
            type: "message",
            role: "user",
            agent: TargetStr,
            content: [j{type:"text", text:Brief}]
        }),
        run_agent_loop(Cfg, TargetAtom, true, SubRes),
        SubRes = turn_res(SubSt, SubTxt, SubErr),
        ( SubSt == cancelled ->
            print_delegate_cancelled_line,
            Res = tres("", true, false, 0, "", true),
            Abort = abort(cancelled, "")
        ; SubSt == error ->
            print_delegate_error_line(SubErr),
            Res = tres("", true, false, 0, "", false),
            Abort = abort(error, SubErr)
        ; SubSt == loop_cap ->
            Msg = "sub-agent stopped after 50 model round-trips",
            print_delegate_error_line(Msg),
            utf8_byte_length(Msg, OB),
            Res = tres(Msg, true, false, OB, "", false),
            Abort = none
        ;   session_append_entry(j{
                type: "delegate_end",
                from: CallerStr,
                to: TargetStr,
                parent_call_id: CID,
                summary: SubTxt
            }),
            utf8_byte_length(SubTxt, Len),
            print_delegate_end_line(Len),
            Res = tres(SubTxt, false, false, Len, "", false),
            Abort = none
        )
    ).

reject_delegate(Msg, tres(Msg, true, false, OB, "", false), none) :-
    format(string(ES), 'error: ~s', [Msg]),
    print_tool_result_line(ES, true),
    utf8_byte_length(Msg, OB).
