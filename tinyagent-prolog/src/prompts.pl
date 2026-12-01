:- module(ta_prompts, [
    prompt_template/2,
    render_system_prompt/8
]).

:- use_module(library(lists)).
:- use_module(library(readutil)).
:- use_module(util).

% Compile-time prompt embedding via Prolog term_expansion!
% Reads prompts/*.md during compilation/qsave_program and bakes them into facts.
term_expansion((:- embed_prompt(Agent, RelPath)), prompt_template(Agent, Text)) :-
    prolog_load_context(directory, Dir),
    atomic_list_concat([Dir, '/', RelPath], FullPath),
    read_file_to_string(FullPath, Text, [encoding(utf8)]).

:- embed_prompt(explorer, '../prompts/explorer.md').
:- embed_prompt(planner,  '../prompts/planner.md').
:- embed_prompt(coder,    '../prompts/coder.md').

render_system_prompt(Agent, Model, Cwd, GitBranch, ToolsMd, TaskMd, Manifest, Out) :-
    prompt_template(Agent, Tmpl),
    today_iso(Date),
    ( (GitBranch == null ; GitBranch == "") -> BranchStr = "no git branch" ; BranchStr = GitBranch ),
    ( TaskMd == "" -> TaskStr = "none" ; TaskStr = TaskMd ),
    Vars = [
        "pwd"-Cwd,
        "git_branch"-BranchStr,
        "date"-Date,
        "model"-Model,
        "tools"-ToolsMd,
        "task"-TaskStr,
        "observations"-""
    ],
    string_codes(Tmpl, Codes),
    phrase(render_dcg(Vars, OutCodes), Codes),
    string_codes(Rendered, OutCodes),
    ( Manifest == "" ->
        Out = Rendered
    ;   format(string(Out), '~s\n\n~s', [Rendered, Manifest])
    ).

% DCG template expander for {{key}} placeholders
render_dcg(Vars, Out) -->
    "{{", placeholder_key(KeyCodes), "}}", !,
    { string_codes(Key, KeyCodes),
      ( memberchk(Key-Val, Vars) -> string_codes(Val, ValCodes) ; ValCodes = [] )
    },
    render_dcg(Vars, Rest),
    { append(ValCodes, Rest, Out) }.
render_dcg(Vars, [C|Rest]) -->
    [C], !,
    render_dcg(Vars, Rest).
render_dcg(_, []) --> [].

placeholder_key([C|Cs]) -->
    [C], { C \= 125, C \= 10 }, !,
    placeholder_key(Cs).
placeholder_key([]) --> [].
