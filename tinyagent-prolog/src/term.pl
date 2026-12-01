:- module(ta_term, [
    init_terminal_caps/0,
    is_stdin_tty/0,
    is_stdout_tty/0,
    is_interactive_tty/0,
    use_color/0,
    term_enter_raw/0,
    term_enter_cooked_turn/0,
    term_restore_exact/0,
    format_status_line/6,
    print_status_line/1,
    print_agent_prefix/1,
    print_tool_call_line/2,
    print_tool_result_line/2,
    print_delegate_start_line/2,
    print_delegate_end_line/1,
    print_delegate_cancelled_line/0,
    print_delegate_error_line/1,
    print_error_line/1,
    print_cancelled_line/0,
    editor_add_history/1,
    editor_read_line/2
]).

:- use_module(library(lists)).
:- use_module(library(process)).
:- use_module(library(readutil)).
:- use_module(util).

:- dynamic
    term_cap_stdin_tty/0,
    term_cap_stdout_tty/0,
    term_cap_color/0,
    saved_stty/1,
    term_in_raw/0,
    paste_enabled/0,
    editor_history/1.

init_terminal_caps :-
    retractall(term_cap_stdin_tty),
    retractall(term_cap_stdout_tty),
    retractall(term_cap_color),
    retractall(saved_stty(_)),
    retractall(term_in_raw),
    retractall(paste_enabled),
    retractall(editor_history(_)),
    assertz(editor_history([])),
    set_stream(user_output, encoding(utf8)),
    set_stream(user_error, encoding(utf8)),
    ( stream_property(user_input, tty(true)) ->
        assertz(term_cap_stdin_tty),
        capture_stty(Saved),
        ( Saved \= "" -> assertz(saved_stty(Saved)) ; true )
    ;   true
    ),
    ( stream_property(user_output, tty(true)) ->
        assertz(term_cap_stdout_tty)
    ;   true
    ),
    ( term_cap_stdout_tty, \+ env_non_empty('NO_COLOR', _) ->
        assertz(term_cap_color)
    ;   true
    ),
    set_stream(user_input, encoding(octet)),
    set_stream(user_input, buffer(false)).

is_stdin_tty :- term_cap_stdin_tty.
is_stdout_tty :- term_cap_stdout_tty.
is_interactive_tty :- term_cap_stdin_tty, term_cap_stdout_tty.
use_color :- term_cap_color.

capture_stty(Saved) :-
    catch(
        ( process_create(path(stty), ['-g'], [stdin(std), stdout(pipe(Out)), stderr(null), process(P)]),
          read_string(Out, _, Raw),
          close(Out),
          process_wait(P, exit(0)),
          trim_ws(Raw, Saved)
        ),
        _, Saved = ""
    ).

run_stty(Args) :-
    catch(
        ( process_create(path(stty), Args, [stdin(std), stdout(null), stderr(null), process(P)]),
          process_wait(P, _)
        ),
        _, true
    ).

term_enter_raw :-
    ( saved_stty(_), \+ term_in_raw ->
        run_stty(['-icanon', '-echo', '-isig', '-iexten', '-ixon', '-icrnl', '-brkint', 'opost', 'min', '1', 'time', '0']),
        assertz(term_in_raw),
        write_stdout("\x1b[?2004h"),
        assertz(paste_enabled)
    ;   true
    ).

term_enter_cooked_turn :-
    ( saved_stty(Saved) ->
        ( retract(paste_enabled) -> write_stdout("\x1b[?2004l") ; true ),
        atom_string(SavedAtom, Saved),
        run_stty([SavedAtom, '-echoctl']),
        retractall(term_in_raw)
    ;   true
    ).

term_restore_exact :-
    ( saved_stty(Saved) ->
        ( retract(paste_enabled) -> write_stdout("\x1b[?2004l") ; true ),
        atom_string(SavedAtom, Saved),
        run_stty([SavedAtom]),
        retractall(term_in_raw)
    ;   true
    ).

term_get_cols(Cols) :-
    ( catch(tty_size(_, C), _, fail), integer(C), C > 0 ->
        Cols = C
    ;   Cols = 80
    ).

% ── Styled transcript rendering ──────────────────────────────────────────────

format_status_line(Cwd, Agent, Model, UsedTokens, ContextWindow, Status) :-
    shorten_home(Cwd, Short),
    format_count(UsedTokens, UsedStr),
    format_count(ContextWindow, BudgStr),
    format(string(Status), '~s · ~w · ~s · ~s/~s', [Short, Agent, Model, UsedStr, BudgStr]).

print_status_line(Status) :-
    ( use_color ->
        format(string(Out), '\x1b[90m~s\x1b[0m\n', [Status])
    ;   format(string(Out), '~s\n', [Status])
    ),
    write_stdout(Out).

agent_sgr(coder,    "1;36").
agent_sgr(planner,  "1;33").
agent_sgr(explorer, "1;35").

print_agent_prefix(Agent) :-
    ( use_color ->
        agent_sgr(Agent, Code),
        format(string(Out), '\x1b[~sm[~w]\x1b[0m ', [Code, Agent])
    ;   format(string(Out), '[~w] ', [Agent])
    ),
    write_stdout(Out).

print_tool_call_line(ToolName, ArgSummary) :-
    ( use_color ->
        format(string(Out), '  \x1b[33m⊙ ~w(~s)\x1b[0m\n', [ToolName, ArgSummary])
    ;   format(string(Out), '  ⊙ ~w(~s)\n', [ToolName, ArgSummary])
    ),
    write_stdout(Out).

print_tool_result_line(Summary, IsErrStyle) :-
    ( use_color ->
        ( IsErrStyle == true -> Code = "31" ; Code = "90" ),
        format(string(Out), '    \x1b[~sm→ ~s\x1b[0m\n', [Code, Summary])
    ;   format(string(Out), '    → ~s\n', [Summary])
    ),
    write_stdout(Out).

print_delegate_start_line(Target, Brief) :-
    truncate_chars(Brief, 60, false, ShortBrief),
    ( use_color ->
        format(string(Out), '  \x1b[35m∘ delegate(~w, "~s")\x1b[0m\n', [Target, ShortBrief])
    ;   format(string(Out), '  ∘ delegate(~w, "~s")\n', [Target, ShortBrief])
    ),
    write_stdout(Out).

print_delegate_end_line(Len) :-
    ( use_color ->
        format(string(Out), '  \x1b[35m∘ delegate → ~d chars\x1b[0m\n', [Len])
    ;   format(string(Out), '  ∘ delegate → ~d chars\n', [Len])
    ),
    write_stdout(Out).

print_delegate_cancelled_line :-
    ( use_color ->
        write_stdout("  \x1b[35m∘ delegate → cancelled\x1b[0m\n")
    ;   write_stdout("  ∘ delegate → cancelled\n")
    ).

print_delegate_error_line(Msg) :-
    ( use_color ->
        format(string(Out), '  \x1b[35m∘ delegate → error: ~s\x1b[0m\n', [Msg])
    ;   format(string(Out), '  ∘ delegate → error: ~s\n', [Msg])
    ),
    write_stdout(Out).

print_error_line(Msg) :-
    ( use_color ->
        format(string(Out), '\x1b[31merror: ~s\x1b[0m\n', [Msg])
    ;   format(string(Out), 'error: ~s\n', [Msg])
    ),
    write_stdout(Out).

print_cancelled_line :-
    ( use_color ->
        write_stdout("\x1b[33m[cancelled]\x1b[0m\n")
    ;   write_stdout("[cancelled]\n")
    ).

% ── Zipper-based UTF-8 one-line prompt editor ────────────────────────────────

editor_add_history("") :- !.
editor_add_history(Line) :-
    retract(editor_history(H)),
    ( last(H, Last), Last == Line ->
        H1 = H
    ;   append(H, [Line], H1)
    ),
    assertz(editor_history(H1)).

editor_read_line(StatusLine, Result) :-
    ( is_interactive_tty ->
        term_enter_raw,
        editor_history(Hist),
        length(Hist, HLen),
        redraw_zip(zip([], [])),
        edit_loop(zip([], []), Hist, HLen, "", StatusLine, Result)
    ;   read_plain_line(Result)
    ).

read_plain_line(Result) :-
    read_plain_bytes([], Bytes, Status),
    ( Status == eof, Bytes == [] ->
        Result = eof
    ;   strip_trailing_cr(Bytes, CleanBytes),
        utf8_bytes_to_string(CleanBytes, Str),
        Result = line(Str)
    ).

read_plain_bytes(Acc, Bytes, Status) :-
    catch(get_byte(user_input, B), _, B = -1),
    ( B =:= -1 ->
        reverse(Acc, Bytes), Status = eof
    ; B =:= 10 ->
        reverse(Acc, Bytes), Status = nl
    ;   read_plain_bytes([B|Acc], Bytes, Status)
    ).

strip_trailing_cr(Bytes, Clean) :-
    ( append(Init, [13], Bytes) -> Clean = Init ; Clean = Bytes ).

utf8_bytes_to_string(Bytes, Str) :-
    decode_utf8_bytes(Bytes, Codes),
    string_codes(Str, Codes).

decode_utf8_bytes([], []).
decode_utf8_bytes([B0|Bs], [CP|Rest]) :-
    B0 < 0x80, !,
    CP = B0,
    decode_utf8_bytes(Bs, Rest).
decode_utf8_bytes([B0,B1|Bs], [CP|Rest]) :-
    B0 >= 0xC0, B0 < 0xE0, !,
    CP is ((B0 /\ 0x1F) << 6) \/ (B1 /\ 0x3F),
    decode_utf8_bytes(Bs, Rest).
decode_utf8_bytes([B0,B1,B2|Bs], [CP|Rest]) :-
    B0 >= 0xE0, B0 < 0xF0, !,
    CP is ((B0 /\ 0x0F) << 12) \/ ((B1 /\ 0x3F) << 6) \/ (B2 /\ 0x3F),
    decode_utf8_bytes(Bs, Rest).
decode_utf8_bytes([B0,B1,B2,B3|Bs], [CP|Rest]) :-
    B0 >= 0xF0, B0 < 0xF8, !,
    CP is ((B0 /\ 0x07) << 18) \/ ((B1 /\ 0x3F) << 12) \/ ((B2 /\ 0x3F) << 6) \/ (B3 /\ 0x3F),
    decode_utf8_bytes(Bs, Rest).
decode_utf8_bytes([_|Bs], [0xFFFD|Rest]) :-
    decode_utf8_bytes(Bs, Rest).

% Zipper helpers
zip_to_codes(zip(LRev, R), Codes, Pos) :-
    reverse(LRev, L),
    length(L, Pos),
    append(L, R, Codes).

codes_width([], 0).
codes_width([C|Cs], W) :-
    rune_width(C, W0),
    codes_width(Cs, W1),
    W is W0 + W1.

slice_codes(Codes, Start, End, Slice) :-
    drop_n(Start, Codes, Tail),
    Len is max(0, End - Start),
    take_n_local(Len, Tail, Slice).

drop_n(0, L, L) :- !.
drop_n(_, [], []) :- !.
drop_n(N, [_|T], R) :- N1 is N - 1, drop_n(N1, T, R).

take_n_local(0, _, []) :- !.
take_n_local(_, [], []) :- !.
take_n_local(N, [H|T], [H|R]) :- N1 is N - 1, take_n_local(N1, T, R).

prompt_prefix(P) :-
    ( use_color -> P = "\x1b[1m>\x1b[0m " ; P = "> " ).

redraw_zip(Zip) :-
    zip_to_codes(Zip, Codes, Pos),
    term_get_cols(Cols),
    P = 2,
    scroll_start(0, Pos, Codes, P, Cols, Start),
    length(Codes, Len),
    scroll_end(Len, Start, Codes, P, Cols, End),
    slice_codes(Codes, Start, Pos, LeftVis),
    codes_width(LeftVis, WLeft),
    CursorCol is P + WLeft,
    slice_codes(Codes, Start, End, VisCodes),
    string_codes(VisStr, VisCodes),
    prompt_prefix(Pref),
    ( CursorCol > 0 ->
        format(string(Out), '\r~s~s\x1b[0K\r\x1b[~dC', [Pref, VisStr, CursorCol])
    ;   format(string(Out), '\r~s~s\x1b[0K\r', [Pref, VisStr])
    ),
    write_stdout(Out).

scroll_start(Start, Pos, Codes, P, Cols, FinalStart) :-
    Start < Pos,
    slice_codes(Codes, Start, Pos, Slice),
    codes_width(Slice, W),
    P + W >= Cols, !,
    S1 is Start + 1,
    scroll_start(S1, Pos, Codes, P, Cols, FinalStart).
scroll_start(Start, _, _, _, _, Start).

scroll_end(End, Start, Codes, P, Cols, FinalEnd) :-
    End > Start,
    slice_codes(Codes, Start, End, Slice),
    codes_width(Slice, W),
    P + W > Cols, !,
    E1 is End - 1,
    scroll_end(E1, Start, Codes, P, Cols, FinalEnd).
scroll_end(End, _, _, _, _, End).

redraw_full_submit(Zip, Suffix) :-
    zip_to_codes(Zip, Codes, _),
    string_codes(FullStr, Codes),
    prompt_prefix(Pref),
    format(string(Out), '\r~s~s\x1b[0K~s\r\n', [Pref, FullStr, Suffix]),
    write_stdout(Out).

read_byte_timeout(TimeoutSec, Byte) :-
    wait_for_input([user_input], Ready, TimeoutSec),
    ( Ready == [] ->
        Byte = timeout
    ;   catch(get_byte(user_input, B), _, B = -1),
        ( B =:= -1 -> Byte = eof ; Byte = byte(B) )
    ).

read_byte_block(Byte) :-
    catch(get_byte(user_input, B), _, B = -1),
    ( B =:= -1 -> Byte = eof ; Byte = byte(B) ).

edit_loop(Zip, Hist, HIdx, Draft, StatusLine, Result) :-
    read_byte_block(Res),
    ( Res == eof ->
        Result = eof
    ;   Res = byte(B),
        handle_key(B, Zip, Hist, HIdx, Draft, StatusLine, Result)
    ).

% Enter
handle_key(B, Zip, _, _, _, _, line(Str)) :-
    ( B =:= 13 ; B =:= 10 ), !,
    redraw_full_submit(Zip, ""),
    zip_to_codes(Zip, Codes, _),
    string_codes(Str, Codes).

% Ctrl-C
handle_key(3, Zip, Hist, _, _, StatusLine, Result) :- !,
    redraw_full_submit(Zip, "^C"),
    length(Hist, HLen),
    redraw_zip(zip([], [])),
    edit_loop(zip([], []), Hist, HLen, "", StatusLine, Result).

% Ctrl-D
handle_key(4, zip([], []), _, _, _, _, eof) :- !,
    write_stdout("\r\n").
handle_key(4, zip(L, [_|R]), Hist, HIdx, Draft, StatusLine, Result) :- !,
    redraw_zip(zip(L, R)),
    edit_loop(zip(L, R), Hist, HIdx, Draft, StatusLine, Result).
handle_key(4, Zip, Hist, HIdx, Draft, StatusLine, Result) :- !,
    edit_loop(Zip, Hist, HIdx, Draft, StatusLine, Result).

% Backspace / Ctrl-H
handle_key(B, zip([_|L], R), Hist, HIdx, Draft, StatusLine, Result) :-
    ( B =:= 127 ; B =:= 8 ), !,
    redraw_zip(zip(L, R)),
    edit_loop(zip(L, R), Hist, HIdx, Draft, StatusLine, Result).
handle_key(B, Zip, Hist, HIdx, Draft, StatusLine, Result) :-
    ( B =:= 127 ; B =:= 8 ), !,
    edit_loop(Zip, Hist, HIdx, Draft, StatusLine, Result).

% Ctrl-A (Home)
handle_key(1, Zip, Hist, HIdx, Draft, StatusLine, Result) :- !,
    zip_home(Zip, Z1), redraw_zip(Z1),
    edit_loop(Z1, Hist, HIdx, Draft, StatusLine, Result).

% Ctrl-E (End)
handle_key(5, Zip, Hist, HIdx, Draft, StatusLine, Result) :- !,
    zip_end(Zip, Z1), redraw_zip(Z1),
    edit_loop(Z1, Hist, HIdx, Draft, StatusLine, Result).

% Ctrl-B (Left)
handle_key(2, Zip, Hist, HIdx, Draft, StatusLine, Result) :- !,
    zip_left(Zip, Z1), redraw_zip(Z1),
    edit_loop(Z1, Hist, HIdx, Draft, StatusLine, Result).

% Ctrl-F (Right)
handle_key(6, Zip, Hist, HIdx, Draft, StatusLine, Result) :- !,
    zip_right(Zip, Z1), redraw_zip(Z1),
    edit_loop(Z1, Hist, HIdx, Draft, StatusLine, Result).

% Ctrl-U (kill to start)
handle_key(21, zip(_, R), Hist, HIdx, Draft, StatusLine, Result) :- !,
    redraw_zip(zip([], R)),
    edit_loop(zip([], R), Hist, HIdx, Draft, StatusLine, Result).

% Ctrl-K (kill to end)
handle_key(11, zip(L, _), Hist, HIdx, Draft, StatusLine, Result) :- !,
    redraw_zip(zip(L, [])),
    edit_loop(zip(L, []), Hist, HIdx, Draft, StatusLine, Result).

% Ctrl-W (kill previous word: spaces then non-spaces)
handle_key(23, zip(L, R), Hist, HIdx, Draft, StatusLine, Result) :- !,
    drop_spaces(L, L1),
    drop_non_spaces(L1, L2),
    redraw_zip(zip(L2, R)),
    edit_loop(zip(L2, R), Hist, HIdx, Draft, StatusLine, Result).

% Ctrl-P (history up)
handle_key(16, Zip, Hist, HIdx, Draft, StatusLine, Result) :- !,
    hist_up(Zip, Hist, HIdx, Draft, Z1, HIdx1, Draft1),
    redraw_zip(Z1),
    edit_loop(Z1, Hist, HIdx1, Draft1, StatusLine, Result).

% Ctrl-N (history down)
handle_key(14, Zip, Hist, HIdx, Draft, StatusLine, Result) :- !,
    hist_down(Zip, Hist, HIdx, Draft, Z1, HIdx1, Draft1),
    redraw_zip(Z1),
    edit_loop(Z1, Hist, HIdx1, Draft1, StatusLine, Result).

% Ctrl-L (clear screen + status line + redraw)
handle_key(12, Zip, Hist, HIdx, Draft, StatusLine, Result) :- !,
    write_stdout("\x1b[H\x1b[2J"),
    ( use_color ->
        format(string(Out), '\x1b[90m~s\x1b[0m\r\n', [StatusLine])
    ;   format(string(Out), '~s\r\n', [StatusLine])
    ),
    write_stdout(Out),
    redraw_zip(Zip),
    edit_loop(Zip, Hist, HIdx, Draft, StatusLine, Result).

% Tab ignored
handle_key(9, Zip, Hist, HIdx, Draft, StatusLine, Result) :- !,
    edit_loop(Zip, Hist, HIdx, Draft, StatusLine, Result).

% ESC sequences (50ms timeout for lone ESC)
handle_key(27, Zip, Hist, HIdx, Draft, StatusLine, Result) :- !,
    read_byte_timeout(0.05, Next),
    ( Next == byte(91) -> % '[' CSI
        read_csi_bytes([], Seq),
        apply_csi(Seq, Zip, Hist, HIdx, Draft, Z1, HIdx1, Draft1),
        redraw_zip(Z1),
        edit_loop(Z1, Hist, HIdx1, Draft1, StatusLine, Result)
    ; Next == byte(79) -> % 'O' SS3
        read_byte_timeout(0.05, Fin),
        ( Fin = byte(FC) ->
            apply_ss3(FC, Zip, Hist, HIdx, Draft, Z1, HIdx1, Draft1),
            redraw_zip(Z1),
            edit_loop(Z1, Hist, HIdx1, Draft1, StatusLine, Result)
        ;   edit_loop(Zip, Hist, HIdx, Draft, StatusLine, Result)
        )
    ; Next == byte(98) -> % Alt-b
        zip_prev_word(Zip, Z1), redraw_zip(Z1),
        edit_loop(Z1, Hist, HIdx, Draft, StatusLine, Result)
    ; Next == byte(102) -> % Alt-f
        zip_next_word(Zip, Z1), redraw_zip(Z1),
        edit_loop(Z1, Hist, HIdx, Draft, StatusLine, Result)
    ;   edit_loop(Zip, Hist, HIdx, Draft, StatusLine, Result)
    ).

% Printable UTF-8 character
handle_key(B, zip(L, R), Hist, HIdx, Draft, StatusLine, Result) :-
    B >= 32, !,
    ( read_utf8_from_first(B, CP), CP >= 32, CP =\= 127 ->
        Z1 = zip([CP|L], R),
        redraw_zip(Z1),
        edit_loop(Z1, Hist, HIdx, Draft, StatusLine, Result)
    ;   edit_loop(zip(L, R), Hist, HIdx, Draft, StatusLine, Result)
    ).

% Ignore any other control byte
handle_key(_, Zip, Hist, HIdx, Draft, StatusLine, Result) :-
    edit_loop(Zip, Hist, HIdx, Draft, StatusLine, Result).

% Zipper movement predicates
zip_home(zip(L, R), zip([], Full)) :- reverse(L, Lf), append(Lf, R, Full).
zip_end(zip(L, R), zip(FullRev, [])) :- reverse(R, Rr), append(Rr, L, FullRev).
zip_left(zip([C|L], R), zip(L, [C|R])) :- !.
zip_left(Z, Z).
zip_right(zip(L, [C|R]), zip([C|L], R)) :- !.
zip_right(Z, Z).

zip_prev_word(zip(L, R), zip(L2, R2)) :-
    move_left_spaces(L, R, L1, R1),
    move_left_non_spaces(L1, R1, L2, R2).

move_left_spaces([32|L], R, Lo, Ro) :- !, move_left_spaces(L, [32|R], Lo, Ro).
move_left_spaces(L, R, L, R).

move_left_non_spaces([C|L], R, Lo, Ro) :- C =\= 32, !, move_left_non_spaces(L, [C|R], Lo, Ro).
move_left_non_spaces(L, R, L, R).

zip_next_word(zip(L, R), zip(L2, R2)) :-
    move_right_spaces(L, R, L1, R1),
    move_right_non_spaces(L1, R1, L2, R2).

move_right_spaces(L, [32|R], Lo, Ro) :- !, move_right_spaces([32|L], R, Lo, Ro).
move_right_spaces(L, R, L, R).

move_right_non_spaces(L, [C|R], Lo, Ro) :- C =\= 32, !, move_right_non_spaces([C|L], R, Lo, Ro).
move_right_non_spaces(L, R, L, R).

drop_spaces([32|T], R) :- !, drop_spaces(T, R).
drop_spaces(L, L).

drop_non_spaces([C|T], R) :- C =\= 32, !, drop_non_spaces(T, R).
drop_non_spaces(L, L).

% History navigation
hist_up(Zip, Hist, HIdx, Draft, Z1, HIdx1, Draft1) :-
    HIdx > 0, !,
    length(Hist, HLen),
    ( HIdx =:= HLen ->
        zip_to_codes(Zip, Codes, _), string_codes(Draft1, Codes)
    ;   Draft1 = Draft
    ),
    HIdx1 is HIdx - 1,
    nth0(HIdx1, Hist, Entry),
    string_codes(Entry, ECodes),
    reverse(ECodes, ERev),
    Z1 = zip(ERev, []).
hist_up(Zip, _, HIdx, Draft, Zip, HIdx, Draft).

hist_down(_, Hist, HIdx, Draft, Z1, HIdx1, Draft) :-
    length(Hist, HLen),
    HIdx < HLen, !,
    HIdx1 is HIdx + 1,
    ( HIdx1 =:= HLen -> Entry = Draft ; nth0(HIdx1, Hist, Entry) ),
    string_codes(Entry, ECodes),
    reverse(ECodes, ERev),
    Z1 = zip(ERev, []).
hist_down(Zip, _, HIdx, Draft, Zip, HIdx, Draft).

% CSI & SS3 DCG decoding
read_csi_bytes(Acc, Seq) :-
    read_byte_timeout(0.05, Res),
    ( Res = byte(B) ->
        Acc1 = [B|Acc],
        ( B >= 0x40, B =< 0x7E ->
            reverse(Acc1, Seq)
        ;   read_csi_bytes(Acc1, Seq)
        )
    ;   reverse(Acc, Seq)
    ).

csi_action(left)       --> "D".
csi_action(right)      --> "C".
csi_action(up)         --> "A".
csi_action(down)       --> "B".
csi_action(home)       --> "H" ; "1~" ; "7~".
csi_action(end)        --> "F" ; "4~" ; "8~".
csi_action(del)        --> "3~".
csi_action(prev_word)  --> "1;5D".
csi_action(next_word)  --> "1;5C".
csi_action(paste)      --> "200~".

apply_csi(Seq, Zip, Hist, HIdx, Draft, Z1, HIdx1, Draft1) :-
    ( phrase(csi_action(Act), Seq) ->
        apply_action(Act, Zip, Hist, HIdx, Draft, Z1, HIdx1, Draft1)
    ;   Z1 = Zip, HIdx1 = HIdx, Draft1 = Draft
    ).

apply_ss3(68, Z, _, I, D, Z1, I, D) :- !, zip_left(Z, Z1).
apply_ss3(67, Z, _, I, D, Z1, I, D) :- !, zip_right(Z, Z1).
apply_ss3(65, Z, H, I, D, Z1, I1, D1) :- !, hist_up(Z, H, I, D, Z1, I1, D1).
apply_ss3(66, Z, H, I, D, Z1, I1, D1) :- !, hist_down(Z, H, I, D, Z1, I1, D1).
apply_ss3(72, Z, _, I, D, Z1, I, D) :- !, zip_home(Z, Z1).
apply_ss3(70, Z, _, I, D, Z1, I, D) :- !, zip_end(Z, Z1).
apply_ss3(_,  Z, _, I, D, Z,  I, D).

apply_action(left,      Z, _, I, D, Z1, I, D) :- zip_left(Z, Z1).
apply_action(right,     Z, _, I, D, Z1, I, D) :- zip_right(Z, Z1).
apply_action(up,        Z, H, I, D, Z1, I1, D1) :- hist_up(Z, H, I, D, Z1, I1, D1).
apply_action(down,      Z, H, I, D, Z1, I1, D1) :- hist_down(Z, H, I, D, Z1, I1, D1).
apply_action(home,      Z, _, I, D, Z1, I, D) :- zip_home(Z, Z1).
apply_action(end,       Z, _, I, D, Z1, I, D) :- zip_end(Z, Z1).
apply_action(del,       zip(L, [_|R]), _, I, D, zip(L, R), I, D) :- !.
apply_action(del,       Z, _, I, D, Z, I, D).
apply_action(prev_word, Z, _, I, D, Z1, I, D) :- zip_prev_word(Z, Z1).
apply_action(next_word, Z, _, I, D, Z1, I, D) :- zip_next_word(Z, Z1).
apply_action(paste,     Z, _, I, D, Z1, I, D) :- read_bracketed_paste(Z, Z1).

read_utf8_from_first(B0, B0) :- B0 < 0x80, !.
read_utf8_from_first(B0, CP) :-
    ( B0 >= 0xC0, B0 < 0xE0 -> Need = 1
    ; B0 >= 0xE0, B0 < 0xF0 -> Need = 2
    ; B0 >= 0xF0, B0 < 0xF8 -> Need = 3
    ; fail
    ),
    read_n_bytes(Need, Rest),
    decode_utf8_bytes([B0|Rest], [CP]),
    CP =\= 0xFFFD.

read_n_bytes(0, []) :- !.
read_n_bytes(N, [B|Rest]) :-
    read_byte_block(byte(B)),
    N1 is N - 1,
    read_n_bytes(N1, Rest).

read_bracketed_paste(zip(L, R), zip(LOut, R)) :-
    read_paste_bytes([], RawBytes),
    decode_utf8_bytes(RawBytes, Codes),
    insert_paste_codes(Codes, L, LOut).

% Read raw bytes until ESC [ 2 0 1 ~  ([27, 91, 50, 48, 49, 126])
read_paste_bytes(Acc, Out) :-
    read_byte_block(Res),
    ( Res == eof ->
        reverse(Acc, Out)
    ;   Res = byte(B),
        Acc1 = [B|Acc],
        ( Acc1 = [126, 49, 48, 50, 91, 27 | Body] ->
            reverse(Body, Out)
        ;   read_paste_bytes(Acc1, Out)
        )
    ).

insert_paste_codes([], L, L).
insert_paste_codes([C|Cs], L, LOut) :-
    ( (C =:= 13 ; C =:= 10 ; C =:= 9) ->
        insert_paste_codes(Cs, [32|L], LOut)
    ; (C >= 32, C =\= 127) ->
        insert_paste_codes(Cs, [C|L], LOut)
    ;   insert_paste_codes(Cs, L, LOut)
    ).
