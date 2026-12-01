:- module(ta_util, [
    generate_ulid/1,
    generate_uuid/1,
    now_rfc3339_ms/1,
    today_iso/1,
    format_count/2,
    get_home_dir/1,
    shorten_home/2,
    rune_width/2,
    count_lines_spec/2,
    truncate_chars/4,
    first_line_truncated/3,
    trim_spaces_only/2,
    trim_ws/2,
    strip_trailing_slash/2,
    ensure_private_dir/1,
    set_file_mode/2,
    env_non_empty/2,
    parse_env_int/3,
    write_stdout/1,
    write_stderr/1,
    utf8_byte_length/2
]).

:- use_module(library(lists)).
:- use_module(library(crypto)).
:- use_module(library(filesex)).
:- use_module(library(process)).

crockford_chars("0123456789ABCDEFGHJKMNPQRSTVWXYZ").

generate_ulid(Ulid) :-
    get_time(T),
    Ms is floor(T * 1000),
    crypto_n_random_bytes(10, RBytes),
    bytes_to_int(RBytes, 0, Rand80),
    Val is (Ms << 80) \/ Rand80,
    crockford_chars(AlphaStr),
    string_codes(AlphaStr, Alpha),
    ulid_chars(25, Val, Alpha, Codes),
    string_codes(Ulid, Codes).

bytes_to_int([], Acc, Acc).
bytes_to_int([B|Bs], Acc, Res) :-
    Acc1 is (Acc << 8) \/ B,
    bytes_to_int(Bs, Acc1, Res).

ulid_chars(-1, _, _, []) :- !.
ulid_chars(I, Val, Alpha, [C|Rest]) :-
    Idx is (Val >> (I * 5)) /\ 31,
    nth0(Idx, Alpha, C),
    I1 is I - 1,
    ulid_chars(I1, Val, Alpha, Rest).

generate_uuid(Uuid) :-
    crypto_n_random_bytes(16, [B0,B1,B2,B3,B4,B5,B6,B7,B8,B9,B10,B11,B12,B13,B14,B15]),
    B6v is (B6 /\ 16'0f) \/ 16'40,
    B8v is (B8 /\ 16'3f) \/ 16'80,
    format(string(Uuid),
        '~|~`0t~16r~2+~|~`0t~16r~2+~|~`0t~16r~2+~|~`0t~16r~2+-~|~`0t~16r~2+~|~`0t~16r~2+-~|~`0t~16r~2+~|~`0t~16r~2+-~|~`0t~16r~2+~|~`0t~16r~2+-~|~`0t~16r~2+~|~`0t~16r~2+~|~`0t~16r~2+~|~`0t~16r~2+~|~`0t~16r~2+~|~`0t~16r~2+',
        [B0,B1,B2,B3,B4,B5,B6v,B7,B8v,B9,B10,B11,B12,B13,B14,B15]).

now_rfc3339_ms(Ts) :-
    get_time(T),
    Sec is floor(T),
    Ms is floor((T - Sec) * 1000) mod 1000,
    stamp_date_time(Sec, date(Y,M,D,H,Min,S,_,_,_), 'UTC'),
    Si is floor(S),
    format(string(Ts), '~|~`0t~d~4+-~|~`0t~d~2+-~|~`0t~d~2+T~|~`0t~d~2+:~|~`0t~d~2+:~|~`0t~d~2+.~|~`0t~d~3+Z',
        [Y, M, D, H, Min, Si, Ms]).

today_iso(Date) :-
    get_time(T),
    stamp_date_time(T, date(Y,M,D,_,_,_,_,_,_), 'UTC'),
    format(string(Date), '~|~`0t~d~4+-~|~`0t~d~2+-~|~`0t~d~2+', [Y, M, D]).

format_count(N, Str) :-
    ( N < 1000 ->
        format(string(Str), '~d', [N])
    ; N < 1000000 ->
        Tenths is (N + 50) // 100,
        ( Tenths >= 10000 ->
            MT is (N + 50000) // 100000,
            format_scaled(MT, 'M', Str)
        ;   format_scaled(Tenths, 'k', Str)
        )
    ;   Tenths is (N + 50000) // 100000,
        format_scaled(Tenths, 'M', Str)
    ).

format_scaled(Tenths, Suffix, Str) :-
    Whole is Tenths // 10,
    Frac is Tenths mod 10,
    ( Frac =:= 0 ->
        format(string(Str), '~d~w', [Whole, Suffix])
    ;   format(string(Str), '~d.~d~w', [Whole, Frac, Suffix])
    ).

get_home_dir(Home) :-
    ( env_non_empty('HOME', H) -> Home = H ; Home = "/" ).

shorten_home(Path, Short) :-
    get_home_dir(Home0),
    strip_trailing_slash(Home0, Home),
    ( Home \= "", Path == Home ->
        Short = "~"
    ; Home \= "",
      string_concat(Home, "/", Prefix),
      string_concat(Prefix, Rest, Path) ->
        string_concat("~/", Rest, Short)
    ;   Short = Path
    ).

rune_width(CP, 0) :-
    ( (CP >= 0x0300, CP =< 0x036F)
    ; (CP >= 0x200B, CP =< 0x200F)
    ; (CP >= 0xFE00, CP =< 0xFE0F)
    ), !.
rune_width(CP, 2) :-
    ( (CP >= 0x1100, CP =< 0x115F)
    ; (CP >= 0x2E80, CP =< 0x303E)
    ; (CP >= 0x3041, CP =< 0x33FF)
    ; (CP >= 0x3400, CP =< 0x4DBF)
    ; (CP >= 0x4E00, CP =< 0x9FFF)
    ; (CP >= 0xA000, CP =< 0xA4CF)
    ; (CP >= 0xAC00, CP =< 0xD7A3)
    ; (CP >= 0xF900, CP =< 0xFAFF)
    ; (CP >= 0xFE30, CP =< 0xFE4F)
    ; (CP >= 0xFF00, CP =< 0xFF60)
    ; (CP >= 0xFFE0, CP =< 0xFFE6)
    ; (CP >= 0x1F300, CP =< 0x1F64F)
    ; (CP >= 0x1F900, CP =< 0x1F9FF)
    ; (CP >= 0x20000, CP =< 0x3FFFD)
    ), !.
rune_width(_, 1).

count_lines_spec("", 0) :- !.
count_lines_spec(Str, Lines) :-
    string_codes(Str, Codes),
    count_nl(Codes, 0, NLs),
    last(Codes, Last),
    ( Last =:= 10 -> Lines = NLs ; Lines is NLs + 1 ).

count_nl([], Acc, Acc).
count_nl([10|T], Acc, Res) :- !, Acc1 is Acc + 1, count_nl(T, Acc1, Res).
count_nl([_|T], Acc, Res) :- count_nl(T, Acc, Res).

truncate_chars(Str, Max, Ellipsis, Out) :-
    string_codes(Str, Codes0),
    maplist(nl_to_space, Codes0, Codes),
    length(Codes, Len),
    ( Len =< Max ->
        string_codes(Out, Codes)
    ; Ellipsis == true, Max > 0 ->
        Keep is Max - 1,
        take_n(Keep, Codes, Prefix),
        string_codes(PrefStr, Prefix),
        string_concat(PrefStr, "…", Out)
    ;   take_n(Max, Codes, Prefix),
        string_codes(Out, Prefix)
    ).

nl_to_space(10, 32) :- !.
nl_to_space(13, 32) :- !.
nl_to_space(C, C).

take_n(0, _, []) :- !.
take_n(_, [], []) :- !.
take_n(N, [H|T], [H|R]) :- N1 is N - 1, take_n(N1, T, R).

first_line_truncated(Str, Max, Out) :-
    ( sub_string(Str, Before, 1, _, "\n") ->
        sub_string(Str, 0, Before, _, Line0)
    ;   Line0 = Str
    ),
    ( sub_string(Line0, B2, 1, _, "\r") ->
        sub_string(Line0, 0, B2, _, Line)
    ;   Line = Line0
    ),
    truncate_chars(Line, Max, true, Out).

trim_spaces_only(Str, Out) :-
    string_codes(Str, Codes),
    drop_leading_space(Codes, C1),
    reverse(C1, R1),
    drop_leading_space(R1, R2),
    reverse(R2, C2),
    string_codes(Out, C2).

drop_leading_space([32|T], R) :- !, drop_leading_space(T, R).
drop_leading_space(L, L).

trim_ws(Str, Out) :-
    string_codes(Str, Codes),
    drop_leading_ws(Codes, C1),
    reverse(C1, R1),
    drop_leading_ws(R1, R2),
    reverse(R2, C2),
    string_codes(Out, C2).

drop_leading_ws([C|T], R) :- memberchk(C, [32, 9, 10, 13]), !, drop_leading_ws(T, R).
drop_leading_ws(L, L).

strip_trailing_slash(Str, Out) :-
    ( string_concat(Base, "/", Str), Base \= "" -> Out = Base ; Out = Str ).

ensure_private_dir(Dir) :-
    ( exists_directory(Dir) -> true
    ;   make_directory_path(Dir),
        set_file_mode(Dir, '700')
    ).

set_file_mode(Path, Mode) :-
    catch(
        ( process_create(path(chmod), [Mode, Path], [stdout(null), stderr(null), process(P)]),
          process_wait(P, _)
        ),
        _, true
    ).

env_non_empty(Name, ValStr) :-
    getenv(Name, ValAtom),
    ValAtom \= '',
    atom_string(ValAtom, ValStr).

parse_env_int(Name, Def, Val) :-
    ( env_non_empty(Name, S),
      number_string(N, S),
      integer(N),
      N > 0 ->
        Val = N
    ;   Val = Def
    ).

write_stdout(Str) :-
    write(user_output, Str),
    flush_output(user_output).

write_stderr(Str) :-
    write(user_error, Str),
    flush_output(user_error).

utf8_byte_length(Str, ByteLen) :-
    string_codes(Str, Codes),
    utf8_codes_len(Codes, 0, ByteLen).

utf8_codes_len([], Acc, Acc).
utf8_codes_len([C|Cs], Acc, Res) :-
    ( C < 0x80    -> N = 1
    ; C < 0x800   -> N = 2
    ; C < 0x10000 -> N = 3
    ;                N = 4
    ),
    Acc1 is Acc + N,
    utf8_codes_len(Cs, Acc1, Res).
