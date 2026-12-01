:- use_module(library(lists)).
:- use_module(library(process)).
:- use_module(library(readutil)).
:- use_module(util).
:- use_module(prompts).
:- use_module(term).
:- use_module(session).
:- use_module(tools).
:- use_module(provider).
:- use_module(agent).

:- dynamic in_active_turn/0.

% Declarative default models by (provider, agent)
default_model(openai,    _,        "gpt-6-luna").
default_model(anthropic, explorer, "claude-haiku-5-5").
default_model(anthropic, planner,  "claude-opus-5-5").
default_model(anthropic, coder,    "claude-opus-5-5").

agent_upper(coder,    'CODER').
agent_upper(planner,  'PLANNER').
agent_upper(explorer, 'EXPLORER').

handle_sigint(_) :-
    kill_active_child,
    ( in_active_turn ->
        throw(ta_cancelled)
    ;   term_restore_exact,
        halt(0)
    ).

handle_sigterm(_) :-
    kill_active_child,
    term_restore_exact,
    halt(143).

handle_sighup(_) :-
    kill_active_child,
    term_restore_exact,
    halt(129).

install_signals :-
    on_signal(int,  _, handle_sigint),
    on_signal(term, _, handle_sigterm),
    on_signal(hup,  _, handle_sighup).

main :-
    prompt(_, ''),
    init_terminal_caps,
    install_signals,
    current_prolog_flag(argv, Argv),
    ( parse_cli(Argv, Opts) ->
        true
    ;   exit_with(2)
    ),
    ( get_dict(show_help, Opts, true) ->
        print_help,
        exit_with(0)
    ;   true
    ),
    ( load_config(Cfg) ->
        true
    ;   exit_with(2)
    ),
    working_directory(CwdAtom, CwdAtom),
    atom_string(CwdAtom, Cwd0),
    strip_trailing_slash(Cwd0, Cwd),
    ( get_dict(has_debug_prompt, Opts, true) ->
        run_debug_prompt_mode(Cfg, Cwd, Opts)
    ;   init_or_resume_session(Cfg, Cwd, Opts, ActiveAgent, FinalCwd),
        ( get_dict(has_prompt, Opts, true) ->
            run_prompt_mode(Cfg, ActiveAgent, Opts)
        ;   run_repl_mode(Cfg, ActiveAgent, FinalCwd, Opts)
        )
    ).

exit_with(Code) :-
    term_restore_exact,
    halt(Code).

print_help :-
    write_stdout(
        "tinyagent-prolog — minimal AI coding agent (SWI-Prolog track)\n\n"
    ),
    write_stdout("Usage:\n  tinyagent-prolog [options]\n\nOptions:\n"),
    write_stdout("  --agent <coder|planner|explorer>  Select session agent (default: coder)\n"),
    write_stdout("  --resume <id|last>                Resume an existing session\n"),
    write_stdout("  --prompt <text>                   Run one headless turn and exit\n"),
    write_stdout("  --debug-prompt <text>             Send one non-streaming request and print raw JSON to stderr\n"),
    write_stdout("  -h, --help                        Show this help message\n").

% ── CLI parsing ──────────────────────────────────────────────────────────────

parse_cli(Argv, Opts) :-
    Init = opts{
        agent: coder,
        agent_explicit: false,
        has_resume: false,
        resume_spec: "",
        has_prompt: false,
        prompt_text: "",
        has_debug_prompt: false,
        debug_prompt_text: "",
        show_help: false
    },
    parse_cli_loop(Argv, Init, Opts).

parse_cli_loop([], Opts, Opts).
parse_cli_loop([A|Rest], Opts0, OptsOut) :-
    atom_string(A, S),
    ( (S == "-h" ; S == "--help") ->
        put_dict(show_help, Opts0, true, Opts1),
        parse_cli_loop(Rest, Opts1, OptsOut)
    ; S == "--agent" ->
        ( Rest = [V|Rest1] ->
            ( memberchk(V, [coder, planner, explorer]) ->
                put_dict(opts{agent:V, agent_explicit:true}, Opts0, Opts1),
                parse_cli_loop(Rest1, Opts1, OptsOut)
            ;   format(string(EM), 'error: unknown agent: ~w\n', [V]),
                write_stderr(EM), fail
            )
        ;   write_stderr("error: missing value for --agent\n"), fail
        )
    ; S == "--resume" ->
        ( Rest = [V|Rest1] ->
            atom_string(V, VS),
            put_dict(opts{has_resume:true, resume_spec:VS}, Opts0, Opts1),
            parse_cli_loop(Rest1, Opts1, OptsOut)
        ;   write_stderr("error: missing value for --resume\n"), fail
        )
    ; S == "--prompt" ->
        ( Rest = [V|Rest1] ->
            atom_string(V, VS),
            put_dict(opts{has_prompt:true, prompt_text:VS}, Opts0, Opts1),
            parse_cli_loop(Rest1, Opts1, OptsOut)
        ;   write_stderr("error: missing value for --prompt\n"), fail
        )
    ; S == "--debug-prompt" ->
        ( Rest = [V|Rest1] ->
            atom_string(V, VS),
            put_dict(opts{has_debug_prompt:true, debug_prompt_text:VS}, Opts0, OptsOut),
            parse_cli_loop(Rest1, Opts1, OptsOut)
        ;   write_stderr("error: missing value for --debug-prompt\n"), fail
        )
    ;   format(string(EM), 'error: unknown flag: ~s\n', [S]),
        write_stderr(EM), fail
    ).

% ── Environment config resolution ────────────────────────────────────────────

parse_provider_str("openai",    openai) :- !.
parse_provider_str("anthropic", anthropic) :- !.

load_config(Cfg) :-
    ( env_non_empty('TINYAGENT_PROVIDER', GPStr) ->
        ( parse_provider_str(GPStr, GProv) -> true
        ; format(string(EM), 'error: unknown provider in TINYAGENT_PROVIDER: ~s\n', [GPStr]),
          write_stderr(EM), fail
        )
    ;   GProv = openai
    ),
    ( env_non_empty('TINYAGENT_MODEL', GM0) -> GModel = some(GM0) ; GModel = none ),
    resolve_agent_cfg(coder,    GProv, GModel, ACoder),
    resolve_agent_cfg(planner,  GProv, GModel, APlanner),
    resolve_agent_cfg(explorer, GProv, GModel, AExplorer),
    ( env_non_empty('OPENAI_API_KEY', OKey) -> true ; OKey = "" ),
    ( env_non_empty('ANTHROPIC_API_KEY', AKey) -> true ; AKey = "" ),
    ( env_non_empty('OPENAI_BASE_URL', OBU0) -> strip_trailing_slash(OBU0, OBU) ; OBU = "https://api.openai.com/v1" ),
    ( env_non_empty('ANTHROPIC_BASE_URL', ABU0) -> strip_trailing_slash(ABU0, ABU) ; ABU = "https://api.anthropic.com" ),
    ( getenv('OPENAI_REASONING_EFFORT', REAtom) -> atom_string(REAtom, RE) ; RE = "none" ),
    parse_env_int('TINYAGENT_CONTEXT_WINDOW', 1000000, CtxWin),
    parse_env_int('TINYAGENT_IDLE_TIMEOUT', 120, IdleS),
    Cfg = cfg{
        agents: agents{coder:ACoder, planner:APlanner, explorer:AExplorer},
        openai_api_key: OKey,
        anthropic_api_key: AKey,
        openai_base_url: OBU,
        anthropic_base_url: ABU,
        reasoning_effort: RE,
        context_window: CtxWin,
        idle_timeout_s: IdleS
    }.

resolve_agent_cfg(Agent, GProv, GModel, acfg{provider:Prov, model:Model}) :-
    agent_upper(Agent, Upper),
    atomic_list_concat(['TINYAGENT_', Upper, '_PROVIDER'], PVar),
    ( env_non_empty(PVar, APStr) ->
        ( parse_provider_str(APStr, Prov) -> true
        ; format(string(EM), 'error: unknown provider in ~w: ~s\n', [PVar, APStr]),
          write_stderr(EM), fail
        )
    ;   Prov = GProv
    ),
    atomic_list_concat(['TINYAGENT_', Upper, '_MODEL'], MVar),
    ( env_non_empty(MVar, AM) -> Model = AM
    ; GModel = some(GM) -> Model = GM
    ; default_model(Prov, Agent, Model)
    ).

validate_keys(Cfg) :-
    get_dict(agents, Cfg, Agents),
    findall(P, (member(A, [coder, planner, explorer]), get_dict(A, Agents, AC), get_dict(provider, AC, P)), Provs),
    ( memberchk(openai, Provs), get_dict(openai_api_key, Cfg, "") ->
        write_stderr("error: missing API key: OPENAI_API_KEY is not set\n"), fail
    ; memberchk(anthropic, Provs), get_dict(anthropic_api_key, Cfg, "") ->
        write_stderr("error: missing API key: ANTHROPIC_API_KEY is not set\n"), fail
    ;   true
    ).

detect_git_branch(Branch) :-
    run_subproc_merged(path(git), ['rev-parse', '--abbrev-ref', 'HEAD'], 5, subproc(Out, Code, TO, _, SE, _)),
    ( SE == false, TO == false, Code =:= 0, trim_ws(Out, Tr), Tr \= "" ->
        Branch = Tr
    ;   Branch = null
    ).

% ── Entrypoint modes ─────────────────────────────────────────────────────────

run_debug_prompt_mode(Cfg, Cwd, Opts) :-
    ( validate_keys(Cfg) -> true ; exit_with(2) ),
    detect_git_branch(Branch),
    get_dict(agents, Cfg, Agents),
    get_dict(coder, Agents, ACfg),
    get_dict(model, ACfg, Model),
    format_tools_markdown(coder, ToolsMd),
    render_system_prompt(coder, Model, Cwd, Branch, ToolsMd, "none", "", SysPrompt),
    get_dict(debug_prompt_text, Opts, UserText),
    provider_debug_prompt(Cfg, coder, SysPrompt, UserText, RawJson, ErrMsg),
    ( ErrMsg \= "" ->
        format(string(EM), 'error: ~s\n', [ErrMsg]),
        write_stderr(EM),
        exit_with(1)
    ;   write_stderr(RawJson),
        ( string_concat(_, "\n", RawJson) -> true ; write_stderr("\n") ),
        exit_with(0)
    ).

init_or_resume_session(Cfg, Cwd, Opts, ActiveAgent, FinalCwd) :-
    ( get_dict(has_resume, Opts, true) ->
        get_dict(resume_spec, Opts, Spec),
        ( session_load(Spec, meta(_, _, SessCwd, _, OrigAgent, _)) ->
            true
        ;   format(string(EM), 'error: session not found: ~s\n', [Spec]),
            write_stderr(EM),
            exit_with(2)
        ),
        ( get_dict(agent_explicit, Opts, true), get_dict(agent, Opts, ReqAg), ReqAg \== OrigAgent ->
            format(string(EM), 'error: --agent ~w conflicts with resumed session agent ~w\n', [ReqAg, OrigAgent]),
            write_stderr(EM),
            exit_with(2)
        ;   true
        ),
        ActiveAgent = OrigAgent,
        ( SessCwd \= "", exists_directory(SessCwd) ->
            working_directory(_, SessCwd),
            FinalCwd = SessCwd
        ; SessCwd \= "" ->
            format(string(WM), 'warning: session directory no longer exists: ~s\n', [SessCwd]),
            write_stderr(WM),
            FinalCwd = Cwd
        ;   FinalCwd = Cwd
        )
    ;   get_dict(agent, Opts, ActiveAgent),
        detect_git_branch(Branch),
        get_dict(agents, Cfg, Agents),
        get_dict(ActiveAgent, Agents, ACfg),
        get_dict(model, ACfg, Model),
        session_init_new(Cwd, Branch, ActiveAgent, Model, _),
        FinalCwd = Cwd
    ).

run_prompt_mode(Cfg, ActiveAgent, Opts) :-
    ( validate_keys(Cfg) -> true ; exit_with(2) ),
    get_dict(prompt_text, Opts, Text),
    atom_string(ActiveAgent, AgentStr),
    session_append_entry(j{
        type: "message",
        role: "user",
        agent: AgentStr,
        content: [j{type:"text", text:Text}]
    }),
    assertz(in_active_turn),
    catch(
        run_agent_loop(Cfg, ActiveAgent, false, TurnRes),
        ta_cancelled,
        TurnRes = turn_res(cancelled, "", "")
    ),
    retractall(in_active_turn),
    session_path(SPath),
    format(string(SP), 'session: ~s\n', [SPath]),
    write_stderr(SP),
    ( TurnRes = turn_res(end_turn, _, _) -> exit_with(0) ; exit_with(1) ).

run_repl_mode(Cfg, ActiveAgent, Cwd, Opts) :-
    get_dict(agents, Cfg, Agents),
    get_dict(ActiveAgent, Agents, ACfg),
    get_dict(model, ACfg, Model),
    get_dict(context_window, Cfg, CtxWin),
    session_last_used_tokens(ActiveAgent, Used0),
    format_status_line(Cwd, ActiveAgent, Model, Used0, CtxWin, Status0),
    print_status_line(Status0),
    ( get_dict(has_resume, Opts, true) -> session_replay_transcript ; true ),
    repl_loop(Cfg, ActiveAgent, Model, Cwd, CtxWin, Used0, Status0, false).

repl_loop(Cfg, Agent, Model, Cwd, CtxWin, Used, StatusLine, KeysChecked) :-
    editor_read_line(StatusLine, Res),
    ( Res == eof ->
        exit_with(0)
    ;   Res = line(RawLine),
        trim_spaces_only(RawLine, Trimmed),
        ( Trimmed == "" ->
            repl_loop(Cfg, Agent, Model, Cwd, CtxWin, Used, StatusLine, KeysChecked)
        ;   editor_add_history(Trimmed),
            ( string_concat("/", _, Trimmed) ->
                handle_command(Trimmed),
                repl_loop(Cfg, Agent, Model, Cwd, CtxWin, Used, StatusLine, KeysChecked)
            ;   ( KeysChecked == false ->
                    ( validate_keys(Cfg) -> true ; exit_with(2) )
                ;   true
                ),
                term_enter_cooked_turn,
                atom_string(Agent, AgentStr),
                session_append_entry(j{
                    type: "message",
                    role: "user",
                    agent: AgentStr,
                    content: [j{type:"text", text:Trimmed}]
                }),
                assertz(in_active_turn),
                catch(
                    run_agent_loop(Cfg, Agent, false, TurnRes),
                    ta_cancelled,
                    TurnRes = turn_res(cancelled, "", "")
                ),
                retractall(in_active_turn),
                ( TurnRes = turn_res(cancelled, _, _) ->
                    Used1 = Used
                ;   session_last_used_tokens(Agent, Used1)
                ),
                format_status_line(Cwd, Agent, Model, Used1, CtxWin, Status1),
                print_status_line(Status1),
                repl_loop(Cfg, Agent, Model, Cwd, CtxWin, Used1, Status1, true)
            )
        )
    ).

handle_command("/help") :- !, write_stdout("/help\n/exit\n/quit\n").
handle_command("/exit") :- !, exit_with(0).
handle_command("/quit") :- !, exit_with(0).
handle_command(Cmd) :-
    format(string(Out), 'unknown command: ~s  (try /help)\n', [Cmd]),
    write_stdout(Out).
