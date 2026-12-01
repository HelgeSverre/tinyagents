# Terminal capabilities, transcript rendering, and one-line UTF-8 prompt editor

set ::stdin_tty 0
set ::stdout_tty 0
set ::interactive_tty 0
set ::use_color 0

proc term_init {} {
    set ::stdin_tty [::ta::isatty 0]
    set ::stdout_tty [::ta::isatty 1]
    set ::interactive_tty [expr {$::stdin_tty && $::stdout_tty}]
    set ::use_color [expr {$::stdout_tty && ![env_has NO_COLOR] && [env_non_empty TERM] ne "dumb"}]
    if {$::stdin_tty} { ::ta::term_save }
}

proc format_status_line {cwd agent model used ctx_win} {
    return "[shorten_home $cwd] \u00b7 $agent \u00b7 $model \u00b7 [format_count $used]/[format_count $ctx_win]"
}

proc print_status_line {s} {
    if {$::use_color} { out_str "\x1b\[90m${s}\x1b\[0m\n" } else { out_str "${s}\n" }
}

proc print_agent_prefix {agent} {
    if {$::use_color} {
        switch -- $agent {
            explorer { set col "\x1b\[1;35m" }
            planner  { set col "\x1b\[1;34m" }
            default  { set col "\x1b\[1;36m" }
        }
        out_str "${col}\[${agent}\]\x1b\[0m "
    } else {
        out_str "\[${agent}\] "
    }
}

proc print_tool_call {name arg} {
    if {$::use_color} {
        out_str "  \x1b\[33m\u2299 ${name}(${arg})\x1b\[0m\n"
    } else {
        out_str "  \u2299 ${name}(${arg})\n"
    }
}

proc print_tool_result {sum err_style} {
    if {$::use_color} {
        set col [expr {$err_style ? "\x1b\[31m" : "\x1b\[90m"}]
        out_str "${col}    \u2192 ${sum}\x1b\[0m\n"
    } else {
        out_str "    \u2192 ${sum}\n"
    }
}

proc print_delegate_start {target brief} {
    set qbrief [json_escape_str $brief]
    if {$::use_color} {
        out_str "  \x1b\[35m\u2218 delegate(${target}, ${qbrief})\x1b\[0m\n"
    } else {
        out_str "  \u2218 delegate(${target}, ${qbrief})\n"
    }
}

proc print_delegate_end {sum err_style} {
    if {$::use_color} {
        set col [expr {$err_style ? "\x1b\[31m" : "\x1b\[35m"}]
        out_str "  ${col}\u2218 delegate \u2192 ${sum}\x1b\[0m\n"
    } else {
        out_str "  \u2218 delegate \u2192 ${sum}\n"
    }
}

proc print_error_line {msg} {
    if {$::use_color} { out_str "\x1b\[31merror: ${msg}\x1b\[0m\n" } else { out_str "error: ${msg}\n" }
}

proc print_cancelled_line {} {
    if {$::use_color} { out_str "\x1b\[33m\[cancelled\]\x1b\[0m\n" } else { out_str "\[cancelled\]\n" }
}

# ── Prompt History & UTF-8 One-Line Editor ───────────────────────────────────
set ::prompt_history {}

proc hist_add {s} {
    if {$s ne "" && ([llength $::prompt_history] == 0 || [lindex $::prompt_history end] ne $s)} {
        lappend ::prompt_history $s
    }
}

proc width_range {cps from to} {
    set w 0
    for {set i $from} {$i < $to} {incr i} {
        incr w [rune_width [lindex $cps $i]]
    }
    return $w
}

proc read_utf8_cp {b0} {
    if {($b0 & 0xe0) == 0xc0} { set need 2 } \
    elseif {($b0 & 0xf0) == 0xe0} { set need 3 } \
    elseif {($b0 & 0xf8) == 0xf0} { set need 4 } \
    else { set need 1 }
    set bytes [binary format c $b0]
    for {set k 1} {$k < $need} {incr k} {
        set b [::ta::read_byte_timeout 50]
        if {$b < 0} { break }
        append bytes [binary format c $b]
    }
    set cps [utf8_bytes_to_cps $bytes]
    if {[llength $cps] > 0} { return [lindex $cps 0] }
    return 0xfffd
}

proc ed_redraw {cps pos} {
    set cols [::ta::term_cols]
    set pcol 2
    set st 0
    while {$st < $pos && $pcol + [width_range $cps $st $pos] >= $cols} { incr st }
    set en [llength $cps]
    while {$en > $st && $pcol + [width_range $cps $st $en] > $cols} { incr en -1 }
    set curcol [expr {$pcol + [width_range $cps $st $pos]}]
    set visible [cps_to_utf8_bytes [lrange $cps $st [expr {$en - 1}]]]
    set prompt [expr {$::use_color ? "\x1b\[1m>\x1b\[0m " : "> "}]
    set out [encoding convertto utf-8 "\r\x1b\[K${prompt}"]
    append out $visible
    append out [encoding convertto utf-8 "\r"]
    if {$curcol > 0} { append out [encoding convertto utf-8 "\x1b\[${curcol}C"] }
    ::ta::write_fd 1 $out
}

proc ed_prev_word {cps pos} {
    set p $pos
    while {$p > 0 && [lindex $cps [expr {$p - 1}]] in {32 9}} { incr p -1 }
    while {$p > 0 && [lindex $cps [expr {$p - 1}]] ni {32 9}} { incr p -1 }
    return $p
}

proc ed_next_word {cps pos} {
    set p $pos
    set n [llength $cps]
    while {$p < $n && [lindex $cps $p] ni {32 9}} { incr p }
    while {$p < $n && [lindex $cps $p] in {32 9}} { incr p }
    return $p
}

proc prompt_read_tty {status_line} {
    set cps {}
    set pos 0
    set hidx [llength $::prompt_history]
    set draft ""

    ::ta::term_raw
    out_str "\x1b\[?2004h"
    ed_redraw $cps $pos

    while {1} {
        set b [::ta::read_byte_timeout -1]
        if {$b == -1} {
            out_str "\x1b\[?2004l"
            ::ta::term_restore
            return [list 0 ""]
        }
        if {$b == -3} {
            ::ta::sigint_clear
            continue
        }
        if {$b == 13 || $b == 10} {
            out_str "\x1b\[?2004l"
            set rawbytes [cps_to_utf8_bytes $cps]
            set txt [encoding convertfrom utf-8 $rawbytes]
            set prompt [expr {$::use_color ? "\x1b\[1m>\x1b\[0m " : "> "}]
            set out [encoding convertto utf-8 "\r\x1b\[K${prompt}"]
            append out $rawbytes
            append out [encoding convertto utf-8 "\r\n"]
            ::ta::write_fd 1 $out
            ::ta::term_restore
            return [list 1 $txt]
        }
        if {$b == 3} {
            set pos [llength $cps]
            ed_redraw $cps $pos
            out_str "^C\r\n"
            set cps {}; set pos 0; set draft ""; set hidx [llength $::prompt_history]
            ed_redraw $cps $pos
            continue
        }
        if {$b == 4} {
            if {[llength $cps] == 0} {
                out_str "\x1b\[?2004l\r\n"
                ::ta::term_restore
                return [list 0 ""]
            }
            if {$pos < [llength $cps]} { set cps [lreplace $cps $pos $pos] }
            ed_redraw $cps $pos
            continue
        }
        if {$b == 12} {
            out_str "\x1b\[2J\x1b\[H"
            ::ta::term_restore
            print_status_line $status_line
            ::ta::term_raw
            ed_redraw $cps $pos
            continue
        }
        if {$b == 127 || $b == 8} {
            if {$pos > 0} { incr pos -1; set cps [lreplace $cps $pos $pos] }
            ed_redraw $cps $pos
            continue
        }
        if {$b == 1} { set pos 0; ed_redraw $cps $pos; continue }
        if {$b == 5} { set pos [llength $cps]; ed_redraw $cps $pos; continue }
        if {$b == 2} { if {$pos > 0} { incr pos -1 }; ed_redraw $cps $pos; continue }
        if {$b == 6} { if {$pos < [llength $cps]} { incr pos }; ed_redraw $cps $pos; continue }
        if {$b == 11} { set cps [lrange $cps 0 [expr {$pos - 1}]]; ed_redraw $cps $pos; continue }
        if {$b == 21} { set cps [lrange $cps $pos end]; set pos 0; ed_redraw $cps $pos; continue }
        if {$b == 23} {
            set t [ed_prev_word $cps $pos]
            if {$t < $pos} { set cps [lreplace $cps $t [expr {$pos - 1}]]; set pos $t }
            ed_redraw $cps $pos
            continue
        }
        if {$b == 16} {
            if {$hidx > 0} {
                if {$hidx == [llength $::prompt_history]} { set draft [encoding convertfrom utf-8 [cps_to_utf8_bytes $cps]] }
                incr hidx -1
                set cps [utf8_bytes_to_cps [encoding convertto utf-8 [lindex $::prompt_history $hidx]]]
                set pos [llength $cps]
            }
            ed_redraw $cps $pos
            continue
        }
        if {$b == 14} {
            if {$hidx < [llength $::prompt_history]} {
                incr hidx
                set s [expr {$hidx == [llength $::prompt_history] ? $draft : [lindex $::prompt_history $hidx]}]
                set cps [utf8_bytes_to_cps [encoding convertto utf-8 $s]]
                set pos [llength $cps]
            }
            ed_redraw $cps $pos
            continue
        }
        if {$b == 27} {
            set b1 [::ta::read_byte_timeout 50]
            if {$b1 < 0} { continue }
            if {$b1 == 91} {
                # CSI
                set seq ""
                while {1} {
                    set bc [::ta::read_byte_timeout 50]
                    if {$bc < 0} { break }
                    append seq [format %c $bc]
                    if {$bc >= 0x40 && $bc <= 0x7e} { break }
                }
                switch -- $seq {
                    D { if {$pos > 0} { incr pos -1 } }
                    C { if {$pos < [llength $cps]} { incr pos } }
                    A {
                        if {$hidx > 0} {
                            if {$hidx == [llength $::prompt_history]} { set draft [encoding convertfrom utf-8 [cps_to_utf8_bytes $cps]] }
                            incr hidx -1
                            set cps [utf8_bytes_to_cps [encoding convertto utf-8 [lindex $::prompt_history $hidx]]]
                            set pos [llength $cps]
                        }
                    }
                    B {
                        if {$hidx < [llength $::prompt_history]} {
                            incr hidx
                            set s [expr {$hidx == [llength $::prompt_history] ? $draft : [lindex $::prompt_history $hidx]}]
                            set cps [utf8_bytes_to_cps [encoding convertto utf-8 $s]]
                            set pos [llength $cps]
                        }
                    }
                    H - "1~" - "7~" { set pos 0 }
                    F - "4~" - "8~" { set pos [llength $cps] }
                    "3~" { if {$pos < [llength $cps]} { set cps [lreplace $cps $pos $pos] } }
                    "1;5D" { set pos [ed_prev_word $cps $pos] }
                    "1;5C" { set pos [ed_next_word $cps $pos] }
                    "200~" {
                        set prev_cr 0
                        while {1} {
                            set pb [::ta::read_byte_timeout 5000]
                            if {$pb < 0} { break }
                            if {$pb == 27} {
                                set prev_cr 0
                                set pb1 [::ta::read_byte_timeout 50]
                                if {$pb1 == 91} {
                                    set pseq ""
                                    while {1} {
                                        set pbc [::ta::read_byte_timeout 50]
                                        if {$pbc < 0} { break }
                                        append pseq [format %c $pbc]
                                        if {$pbc >= 0x40 && $pbc <= 0x7e} { break }
                                    }
                                    if {$pseq eq "201~"} { break }
                                }
                            } elseif {$pb == 13} {
                                set cps [linsert $cps $pos 32]; incr pos; set prev_cr 1
                            } elseif {$pb == 10} {
                                if {!$prev_cr} { set cps [linsert $cps $pos 32]; incr pos }
                                set prev_cr 0
                            } elseif {$pb == 9} {
                                set cps [linsert $cps $pos 32]; incr pos; set prev_cr 0
                            } elseif {$pb < 128} {
                                set prev_cr 0
                                if {$pb >= 32 && $pb != 127} { set cps [linsert $cps $pos $pb]; incr pos }
                            } else {
                                set prev_cr 0
                                set cp [read_utf8_cp $pb]
                                set cps [linsert $cps $pos $cp]; incr pos
                            }
                        }
                    }
                }
            } elseif {$b1 == 79} {
                # SS3
                set b2 [::ta::read_byte_timeout 50]
                switch -- $b2 {
                    68 { if {$pos > 0} { incr pos -1 } }
                    67 { if {$pos < [llength $cps]} { incr pos } }
                    65 {
                        if {$hidx > 0} {
                            if {$hidx == [llength $::prompt_history]} { set draft [encoding convertfrom utf-8 [cps_to_utf8_bytes $cps]] }
                            incr hidx -1
                            set cps [utf8_bytes_to_cps [encoding convertto utf-8 [lindex $::prompt_history $hidx]]]
                            set pos [llength $cps]
                        }
                    }
                    66 {
                        if {$hidx < [llength $::prompt_history]} {
                            incr hidx
                            set s [expr {$hidx == [llength $::prompt_history] ? $draft : [lindex $::prompt_history $hidx]}]
                            set cps [utf8_bytes_to_cps [encoding convertto utf-8 $s]]
                            set pos [llength $cps]
                        }
                    }
                    72 { set pos 0 }
                    70 { set pos [llength $cps] }
                }
            } elseif {$b1 == 98 || $b1 == 66} {
                set pos [ed_prev_word $cps $pos]
            } elseif {$b1 == 102 || $b1 == 70} {
                set pos [ed_next_word $cps $pos]
            } elseif {$b1 == 127 || $b1 == 8} {
                set t [ed_prev_word $cps $pos]
                if {$t < $pos} { set cps [lreplace $cps $t [expr {$pos - 1}]]; set pos $t }
            }
            ed_redraw $cps $pos
            continue
        }
        if {$b >= 32 && $b < 127} {
            set cps [linsert $cps $pos $b]; incr pos
            ed_redraw $cps $pos
        } elseif {$b >= 128} {
            set cp [read_utf8_cp $b]
            set cps [linsert $cps $pos $cp]; incr pos
            ed_redraw $cps $pos
        }
    }
}

proc prompt_read_plain {} {
    set bytes ""
    while {1} {
        set b [::ta::read_byte_timeout -1]
        if {$b < 0} {
            if {[string length $bytes] > 0} {
                return [list 1 [encoding convertfrom utf-8 $bytes]]
            }
            return [list 0 ""]
        }
        if {$b == 10} {
            return [list 1 [encoding convertfrom utf-8 $bytes]]
        }
        if {$b != 13} {
            append bytes [binary format c $b]
        }
    }
}

proc prompt_read_line {status_line} {
    if {$::interactive_tty} { return [prompt_read_tty $status_line] }
    return [prompt_read_plain]
}
