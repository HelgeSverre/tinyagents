# Typed JSON parser & encoder in pure Tcl
# Values are tagged 2-element lists: {null {}} {bool 0|1} {num N} {str S} {arr list-of-jvals} {obj dict-key-to-jval}

proc j_null {}    { return [list null ""] }
proc j_bool {v}   { return [list bool [expr {$v ? 1 : 0}]] }
proc j_num  {v}   { return [list num $v] }
proc j_str  {v}   { return [list str $v] }
proc j_arr  {v}   { return [list arr $v] }
proc j_obj  {v}   { return [list obj $v] }

proc j_type {j} { return [lindex $j 0] }
proc j_val  {j} { return [lindex $j 1] }

proc j_has {obj key} {
    if {[j_type $obj] ne "obj"} { return 0 }
    return [dict exists [j_val $obj] $key]
}

proc j_get {obj key} {
    if {[j_type $obj] ne "obj"} { return [j_null] }
    set d [j_val $obj]
    if {[dict exists $d $key]} { return [dict get $d $key] }
    return [j_null]
}

proc j_get_str {obj key {def ""}} {
    set v [j_get $obj $key]
    if {[j_type $v] eq "str"} { return [j_val $v] }
    return $def
}

proc j_get_int {obj key {def 0}} {
    set v [j_get $obj $key]
    if {[j_type $v] eq "num"} { return [expr {wide([j_val $v])}] }
    return $def
}

proc j_get_bool {obj key {def 0}} {
    set v [j_get $obj $key]
    if {[j_type $v] eq "bool"} { return [j_val $v] }
    return $def
}

proc json_escape_str {s} {
    set out "\""
    set n [string length $s]
    for {set i 0} {$i < $n} {incr i} {
        set ch [string index $s $i]
        scan $ch %c code
        switch -- $code {
            34 { append out "\\\"" }
            92 { append out "\\\\" }
            8  { append out "\\b" }
            12 { append out "\\f" }
            10 { append out "\\n" }
            13 { append out "\\r" }
            9  { append out "\\t" }
            default {
                if {$code < 32} {
                    append out [format "\\u%04x" $code]
                } else {
                    append out $ch
                }
            }
        }
    }
    append out "\""
    return $out
}

proc json_encode {j} {
    set t [lindex $j 0]
    set v [lindex $j 1]
    switch -- $t {
        null { return "null" }
        bool { return [expr {$v ? "true" : "false"}] }
        num  { return $v }
        str  { return [json_escape_str $v] }
        arr  {
            set parts {}
            foreach elem $v { lappend parts [json_encode $elem] }
            return "\[[join $parts ,]\]"
        }
        obj  {
            set parts {}
            dict for {k val} $v {
                lappend parts "[json_escape_str $k]:[json_encode $val]"
            }
            return "\{[join $parts ,]\}"
        }
        default { return "null" }
    }
}

# Recursive-descent parser using state vars in ::jp
proc jp_skip_ws {} {
    upvar #0 ::jp_s s ::jp_i i ::jp_n n
    while {$i < $n} {
        set c [string index $s $i]
        if {$c eq " " || $c eq "\t" || $c eq "\r" || $c eq "\n"} { incr i } else { break }
    }
}

proc jp_parse_str {} {
    upvar #0 ::jp_s s ::jp_i i ::jp_n n
    if {$i >= $n || [string index $s $i] ne "\""} { error "expected string" }
    incr i
    set out ""
    while {$i < $n} {
        set c [string index $s $i]
        incr i
        if {$c eq "\""} { return $out }
        if {$c eq "\\"} {
            if {$i >= $n} { error "unterminated escape" }
            set e [string index $s $i]
            incr i
            switch -- $e {
                "\"" { append out "\"" }
                "\\" { append out "\\" }
                "/"  { append out "/" }
                "b"  { append out "\b" }
                "f"  { append out "\f" }
                "n"  { append out "\n" }
                "r"  { append out "\r" }
                "t"  { append out "\t" }
                "u"  {
                    if {$i + 4 > $n} { error "short \\u" }
                    set hx [string range $s $i [expr {$i + 3}]]
                    incr i 4
                    set cp [expr {"0x$hx"}]
                    if {$cp >= 0xd800 && $cp <= 0xdbff && $i + 6 <= $n && [string range $s $i [expr {$i + 1}]] eq "\\u"} {
                        set hx2 [string range $s [expr {$i + 2}] [expr {$i + 5}]]
                        set lo [expr {"0x$hx2"}]
                        if {$lo >= 0xdc00 && $lo <= 0xdfff} {
                            set cp [expr {0x10000 + (($cp - 0xd800) << 10) + ($lo - 0xdc00)}]
                            incr i 6
                        }
                    }
                    append out [encoding convertfrom utf-8 [cp_to_utf8_bytes $cp]]
                }
                default { append out $e }
            }
        } else {
            append out $c
        }
    }
    error "unterminated string"
}

proc jp_parse_val {} {
    upvar #0 ::jp_s s ::jp_i i ::jp_n n
    jp_skip_ws
    if {$i >= $n} { error "unexpected eof" }
    set c [string index $s $i]
    switch -- $c {
        "\"" { return [j_str [jp_parse_str]] }
        "\{" {
            incr i
            set d [dict create]
            jp_skip_ws
            if {$i < $n && [string index $s $i] eq "\}"} { incr i; return [j_obj $d] }
            while {1} {
                jp_skip_ws
                set k [jp_parse_str]
                jp_skip_ws
                if {$i >= $n || [string index $s $i] ne ":"} { error "expected :" }
                incr i
                dict set d $k [jp_parse_val]
                jp_skip_ws
                if {$i < $n && [string index $s $i] eq ","} { incr i; continue }
                if {$i < $n && [string index $s $i] eq "\}"} { incr i; return [j_obj $d] }
                error "expected , or \}"
            }
        }
        "\[" {
            incr i
            set lst {}
            jp_skip_ws
            if {$i < $n && [string index $s $i] eq "\]"} { incr i; return [j_arr $lst] }
            while {1} {
                lappend lst [jp_parse_val]
                jp_skip_ws
                if {$i < $n && [string index $s $i] eq ","} { incr i; continue }
                if {$i < $n && [string index $s $i] eq "\]"} { incr i; return [j_arr $lst] }
                error "expected , or \]"
            }
        }
        "t" {
            if {[string range $s $i [expr {$i + 3}]] eq "true"} { incr i 4; return [j_bool 1] }
            error "bad literal"
        }
        "f" {
            if {[string range $s $i [expr {$i + 4}]] eq "false"} { incr i 5; return [j_bool 0] }
            error "bad literal"
        }
        "n" {
            if {[string range $s $i [expr {$i + 3}]] eq "null"} { incr i 4; return [j_null] }
            error "bad literal"
        }
        default {
            if {[regexp -start $i {\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?} $s m]} {
                incr i [string length $m]
                return [j_num $m]
            }
            error "unexpected char: $c"
        }
    }
}

# Returns {1 jval} on success, {0 ""} on parse error
proc json_decode {str} {
    set ::jp_s $str
    set ::jp_i 0
    set ::jp_n [string length $str]
    if {[catch {set v [jp_parse_val]}]} {
        return [list 0 ""]
    }
    return [list 1 $v]
}
