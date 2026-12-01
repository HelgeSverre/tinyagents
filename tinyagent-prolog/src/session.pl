:- module(ta_session, [
    sessions_dir/1,
    session_init_new/5,
    session_load/2,
    session_append_entry/1,
    session_entries/1,
    session_info/5,
    session_path/1,
    session_id/1,
    session_last_used_tokens/2,
    session_build_request/4
]).

:- use_module(library(lists)).
:- use_module(library(http/json)).
:- use_module(library(readutil)).
:- use_module(util).

:- dynamic
    cur_session_id/1,
    cur_session_path/1,
    cur_session_created/0,
    cur_session_cwd/1,
    cur_session_branch/1,
    cur_session_agent/1,
    cur_session_model/1,
    cur_entry/3. % cur_entry(Index0, RawLine, Dict)

sessions_dir(Dir) :-
    get_home_dir(Home),
    format(string(Dir), '~s/.tinyagent/sessions', [Home]).

clear_session_state :-
    retractall(cur_session_id(_)),
    retractall(cur_session_path(_)),
    retractall(cur_session_created),
    retractall(cur_session_cwd(_)),
    retractall(cur_session_branch(_)),
    retractall(cur_session_agent(_)),
    retractall(cur_session_model(_)),
    retractall(cur_entry(_, _, _)).

session_init_new(Cwd, Branch, Agent, Model, Path) :-
    clear_session_state,
    generate_ulid(Id),
    sessions_dir(SDir),
    format(string(Path), '~s/~s.jsonl', [SDir, Id]),
    assertz(cur_session_id(Id)),
    assertz(cur_session_path(Path)),
    assertz(cur_session_cwd(Cwd)),
    assertz(cur_session_branch(Branch)),
    assertz(cur_session_agent(Agent)),
    assertz(cur_session_model(Model)).

session_path(Path) :- cur_session_path(Path).
session_id(Id) :- cur_session_id(Id).
session_info(Id, Path, Cwd, Branch, Agent) :-
    cur_session_id(Id),
    cur_session_path(Path),
    cur_session_cwd(Cwd),
    cur_session_branch(Branch),
    cur_session_agent(Agent).

session_entries(Entries) :-
    findall(entry(Idx, Raw, Dict), cur_entry(Idx, Raw, Dict), Entries).

next_entry_index(Next) :-
    findall(I, cur_entry(I, _, _), Is),
    ( Is == [] -> Next = 0 ; max_list(Is, M), Next is M + 1 ).

ensure_session_started :-
    ( cur_session_created -> true
    ;   get_home_dir(Home),
        format(string(BaseDir), '~s/.tinyagent', [Home]),
        ensure_private_dir(BaseDir),
        sessions_dir(SDir),
        ensure_private_dir(SDir),
        assertz(cur_session_created),
        cur_session_cwd(Cwd),
        cur_session_branch(Branch),
        cur_session_agent(Agent),
        cur_session_model(Model),
        atom_string(Agent, AgentStr),
        generate_ulid(Id),
        now_rfc3339_ms(Ts),
        StartDict = j{
            type: "session_start",
            id: Id,
            ts: Ts,
            cwd: Cwd,
            git_branch: Branch,
            agent: AgentStr,
            model: Model
        },
        write_entry_raw(StartDict)
    ).

session_append_entry(Dict0) :-
    ensure_session_started,
    ( get_dict(id, Dict0, _) -> Dict1 = Dict0 ; generate_ulid(Id), put_dict(id, Dict0, Id, Dict1) ),
    ( get_dict(ts, Dict1, _) -> Dict2 = Dict1 ; now_rfc3339_ms(Ts), put_dict(ts, Dict1, Ts, Dict2) ),
    write_entry_raw(Dict2).

write_entry_raw(Dict) :-
    cur_session_path(Path),
    with_output_to(string(Line), json_write_dict(current_output, Dict, [width(0)])),
    ( exists_file(Path) -> Existed = true ; Existed = false ),
    setup_call_cleanup(
        open(Path, append, Out, [encoding(utf8)]),
        ( write(Out, Line), nl(Out) ),
        close(Out)
    ),
    ( Existed == false -> set_file_mode(Path, '600') ; true ),
    next_entry_index(Idx),
    assertz(cur_entry(Idx, Line, Dict)).

% ── Session discovery & loading (--resume) ───────────────────────────────────

session_load(Spec, Meta) :-
    resolve_resume_path(Spec, Path, Id),
    read_file_to_string(Path, Content, [encoding(utf8)]),
    clear_session_state,
    assertz(cur_session_id(Id)),
    assertz(cur_session_path(Path)),
    assertz(cur_session_created),
    split_string(Content, "\n", "\r", Lines),
    load_jsonl_lines(Lines, 0),
    ( cur_entry(0, _, D0), get_dict(type, D0, "session_start") ->
        ( get_dict(cwd, D0, Cwd0) -> Cwd = Cwd0 ; Cwd = "" ),
        ( get_dict(git_branch, D0, Br0) -> Branch = Br0 ; Branch = null ),
        ( get_dict(agent, D0, AgStr), atom_string(AgAtom, AgStr), memberchk(AgAtom, [coder, planner, explorer]) ->
            Agent = AgAtom
        ;   Agent = coder
        ),
        ( get_dict(model, D0, Mod0) -> Model = Mod0 ; Model = "" )
    ;   Cwd = "", Branch = null, Agent = coder, Model = ""
    ),
    assertz(cur_session_cwd(Cwd)),
    assertz(cur_session_branch(Branch)),
    assertz(cur_session_agent(Agent)),
    assertz(cur_session_model(Model)),
    Meta = meta(Id, Path, Cwd, Branch, Agent, Model).

load_jsonl_lines([], _).
load_jsonl_lines([Line|Rest], Idx) :-
    trim_ws(Line, Trimmed),
    ( Trimmed == "" ->
        load_jsonl_lines(Rest, Idx)
    ; catch(atom_json_dict(Trimmed, Dict, [default_tag(j)]), _, fail) ->
        assertz(cur_entry(Idx, Trimmed, Dict)),
        Idx1 is Idx + 1,
        load_jsonl_lines(Rest, Idx1)
    ;   load_jsonl_lines(Rest, Idx)
    ).

resolve_resume_path(Spec, Path, Id) :-
    sessions_dir(SDir),
    exists_directory(SDir),
    ( Spec == "last" ->
        directory_files(SDir, Files),
        findall(MTime-Name, (
            member(NameAtom, Files),
            atom_string(NameAtom, Name),
            string_concat(_, ".jsonl", Name),
            format(string(FP), '~s/~s', [SDir, Name]),
            exists_file(FP),
            time_file(FP, MTime)
        ), Pairs),
        Pairs \= [],
        sort(Pairs, Sorted),
        last(Sorted, _-BestName),
        string_concat(Id, ".jsonl", BestName),
        format(string(Path), '~s/~s', [SDir, BestName])
    ;   ( string_concat(Clean, ".jsonl", Spec) -> true ; Clean = Spec ),
        format(string(Exact), '~s/~s.jsonl', [SDir, Clean]),
        ( exists_file(Exact) ->
            Path = Exact, Id = Clean
        ;   directory_files(SDir, Files),
            findall(Name, (
                member(NameAtom, Files),
                atom_string(NameAtom, Name),
                string_concat(_, ".jsonl", Name),
                string_concat(Clean, _, Name)
            ), [Only]),
            string_concat(Id, ".jsonl", Only),
            format(string(Path), '~s/~s', [SDir, Only])
        )
    ).

session_last_used_tokens(Agent, Used) :-
    atom_string(Agent, AgentStr),
    findall(Total, (
        cur_entry(_, _, D),
        get_dict(type, D, "message"),
        get_dict(role, D, "assistant"),
        get_dict(agent, D, AgentStr),
        get_dict(usage, D, U),
        is_dict(U),
        ( get_dict(in, U, In) -> true ; In = 0 ),
        ( get_dict(out, U, Out) -> true ; Out = 0 ),
        Total is In + Out
    ), Totals),
    ( Totals == [] -> Used = 0 ; last(Totals, Used) ).

% ── Safe buffer (30%) + request repair (rules 0-4) + history manifest ────────

session_build_request(Agent, ContextWindow, Messages, Manifest) :-
    atom_string(Agent, AgentStr),
    session_entries(AllEntries),
    length(AllEntries, TotalN),
    LastIdx is max(0, TotalN - 1),
    collect_own_entries(AllEntries, AgentStr, 0, Own),
    ( Own == [] ->
        Messages = [],
        format(string(Manifest), 'History: entries 0..~d are all in context.', [LastIdx])
    ;   Budget is max(1, (ContextWindow * 30) // 100),
        length(Own, NOwn),
        reverse(Own, OwnRev),
        walk_budget(OwnRev, Budget, 0, 0, FitCount),
        KS0 is max(0, NOwn - FitCount),
        ( KS0 >= NOwn -> KS1 is NOwn - 1 ; KS1 = KS0 ),
        ensure_has_user(Own, KS1, KS2),
        drop_until_user(Own, KS2, KeptStart),
        ( KeptStart =:= 0 ->
            format(string(Manifest), 'History: entries 0..~d are all in context.', [LastIdx])
        ;   ( nth0(KeptStart, Own, own(FirstOrig, _, _)) -> true ; FirstOrig = LastIdx ),
            K is max(0, FirstOrig - 1),
            K1 is K + 1,
            format(string(Manifest),
                'History: entries 0..~d are not in context; call read_history to fetch them. Entries ~d..~d follow.',
                [K, K1, LastIdx])
        ),
        drop_n_elems(KeptStart, Own, KeptSlice),
        repair_slice(KeptSlice, Messages)
    ).

collect_own_entries([], _, _, []).
collect_own_entries([entry(Idx, Raw, D)|Rest], AgentStr, Depth, Out) :-
    get_dict(type, D, Typ),
    ( Typ == "delegate_start", get_dict(from, D, AgentStr) ->
        D1 is Depth + 1,
        collect_own_entries(Rest, AgentStr, D1, Out)
    ; Typ == "delegate_end", get_dict(from, D, AgentStr) ->
        D1 is max(0, Depth - 1),
        collect_own_entries(Rest, AgentStr, D1, Out)
    ; Depth =:= 0,
      get_dict(agent, D, AgentStr),
      ( Typ == "message" ; Typ == "tool_result" ) ->
        utf8_byte_length(Raw, BL),
        Tok is max(1, (BL + 3) // 4),
        Out = [own(Idx, D, Tok)|OutRest],
        collect_own_entries(Rest, AgentStr, Depth, OutRest)
    ;   collect_own_entries(Rest, AgentStr, Depth, Out)
    ).

walk_budget([], _, _, Count, Count).
walk_budget([own(_, _, Tok)|Rest], Budget, Run, Count, Final) :-
    Run1 is Run + Tok,
    ( Run1 =< Budget ->
        Count1 is Count + 1,
        walk_budget(Rest, Budget, Run1, Count1, Final)
    ;   Final = Count
    ).

ensure_has_user(Own, KS, FinalKS) :-
    drop_n_elems(KS, Own, Slice),
    ( member(own(_, D, _), Slice), get_dict(type, D, "message"), get_dict(role, D, "user") ->
        FinalKS = KS
    ; KS > 0 ->
        KS1 is KS - 1,
        ensure_has_user(Own, KS1, FinalKS)
    ;   FinalKS = 0
    ).

drop_until_user(Own, KS, FinalKS) :-
    ( nth0(KS, Own, own(_, D, _)) ->
        ( get_dict(type, D, "message"), get_dict(role, D, "user") ->
            FinalKS = KS
        ;   KS1 is KS + 1,
            drop_until_user(Own, KS1, FinalKS)
        )
    ;   FinalKS = KS
    ).

drop_n_elems(0, L, L) :- !.
drop_n_elems(_, [], []) :- !.
drop_n_elems(N, [_|T], R) :- N1 is N - 1, drop_n_elems(N1, T, R).

% Repair rules 2, 3, 4 on kept slice
repair_slice(Slice, Messages) :-
    collect_tool_results(Slice, [], ResMap),
    build_repaired_msgs(Slice, ResMap, [], [], Messages).

collect_tool_results([], Map, Map).
collect_tool_results([own(_, D, _)|Rest], Map0, MapOut) :-
    get_dict(type, D, Typ),
    ( Typ == "tool_result", get_dict(call_id, D, CID), CID \= "" ->
        ( memberchk(CID-_, Map0) ->
            Map1 = Map0
        ;   ( get_dict(content, D, C) -> true ; C = "" ),
            ( get_dict(is_error, D, IE) -> true ; IE = false ),
            Blk = j{type:"tool_result", tool_use_id:CID, content:C, is_error:IE},
            Map1 = [CID-Blk|Map0]
        )
    ; Typ == "message", get_dict(role, D, "user"), get_dict(content, D, Content), is_list(Content) ->
        foldl(add_tr_block, Content, Map0, Map1)
    ;   Map1 = Map0
    ),
    collect_tool_results(Rest, Map1, MapOut).

add_tr_block(B, Map0, Map1) :-
    ( is_dict(B), get_dict(type, B, "tool_result"), get_dict(tool_use_id, B, CID), \+ memberchk(CID-_, Map0) ->
        Map1 = [CID-B|Map0]
    ;   Map1 = Map0
    ).

build_repaired_msgs([], _, _, _, []).
build_repaired_msgs([own(_, D, _)|Rest], ResMap, SeenUse, Emitted, Out) :-
    get_dict(type, D, Typ),
    ( Typ \== "message" ->
        build_repaired_msgs(Rest, ResMap, SeenUse, Emitted, Out)
    ; get_dict(role, D, "user") ->
        ( get_dict(content, D, C0) ->
            ( is_list(C0) ->
                exclude(is_tool_result_block, C0, Blks)
            ;   Blks = [j{type:"text", text:C0}]
            )
        ;   Blks = []
        ),
        ( Blks \= [] ->
            Out = [msg("user", Blks)|OutRest]
        ;   Out = OutRest
        ),
        build_repaired_msgs(Rest, ResMap, SeenUse, Emitted, OutRest)
    ; get_dict(role, D, "assistant") ->
        ( get_dict(content, D, C0), is_list(C0) -> true ; C0 = [] ),
        filter_asst_blocks(C0, SeenUse, SeenUse1, Blks, CallIds),
        ( Blks == [] ->
            build_repaired_msgs(Rest, ResMap, SeenUse1, Emitted, Out)
        ;   pair_call_results(CallIds, ResMap, Emitted, Emitted1, ResBlks),
            ( ResBlks \= [] ->
                Out = [msg("assistant", Blks), msg("user", ResBlks)|OutRest]
            ;   Out = [msg("assistant", Blks)|OutRest]
            ),
            build_repaired_msgs(Rest, ResMap, SeenUse1, Emitted1, OutRest)
        )
    ;   build_repaired_msgs(Rest, ResMap, SeenUse, Emitted, Out)
    ).

is_tool_result_block(B) :- is_dict(B), get_dict(type, B, "tool_result").

filter_asst_blocks([], Seen, Seen, [], []).
filter_asst_blocks([B|Bs], Seen0, SeenOut, BlksOut, CidsOut) :-
    ( is_dict(B), get_dict(type, B, "text"), get_dict(text, B, T), T \= "" ->
        BlksOut = [B|BlksRest],
        filter_asst_blocks(Bs, Seen0, SeenOut, BlksRest, CidsOut)
    ; is_dict(B), get_dict(type, B, "tool_use"), get_dict(id, B, CID) ->
        ( memberchk(CID, Seen0) ->
            filter_asst_blocks(Bs, Seen0, SeenOut, BlksOut, CidsOut)
        ;   BlksOut = [B|BlksRest],
            CidsOut = [CID|CidsRest],
            filter_asst_blocks(Bs, [CID|Seen0], SeenOut, BlksRest, CidsRest)
        )
    ;   filter_asst_blocks(Bs, Seen0, SeenOut, BlksOut, CidsOut)
    ).

pair_call_results([], _, Em, Em, []).
pair_call_results([CID|Cs], ResMap, Em0, EmOut, BlksOut) :-
    ( memberchk(CID, Em0) ->
        pair_call_results(Cs, ResMap, Em0, EmOut, BlksOut)
    ;   ( memberchk(CID-Blk, ResMap) ->
            TR = Blk
        ;   TR = j{type:"tool_result", tool_use_id:CID, content:"[tool call interrupted: no result recorded]", is_error:true}
        ),
        BlksOut = [TR|BlksRest],
        pair_call_results(Cs, ResMap, [CID|Em0], EmOut, BlksRest)
    ).
