# Core utilities for tinyagent-tcl

proc out_str {s} {
    ::ta::write_fd 1 [encoding convertto utf-8 $s]
}

proc err_str {s} {
    ::ta::write_fd 2 [encoding convertto utf-8 $s]
}

proc env_non_empty {k} {
    global env
    if {[info exists env($k)] && $env($k) ne ""} {
        return $env($k)
    }
    return ""
}

proc env_has {k} {
    global env
    return [info exists env($k)]
}

proc env_int {k defval} {
    set v [string trim [env_non_empty $k]]
    if {$v ne "" && [string is wideinteger -strict $v]} {
        return [expr {wide($v)}]
    }
    return $defval
}

proc strip_trailing_slash {s} {
    while {[string length $s] > 1 && [string index $s end] eq "/"} {
        set s [string range $s 0 end-1]
    }
    return $s
}

proc get_home_dir {} {
    return [strip_trailing_slash [env_non_empty HOME]]
}

proc ensure_parent_dir {path} {
    set dir [file dirname $path]
    if {$dir ne "" && $dir ne "." && $dir ne "/"} {
        ::ta::mkdir_p_0700 $dir
    }
}

set ::CROCKFORD "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

proc generate_ulid {} {
    set ms [::ta::now_ms]
    set rbytes [::ta::random_bytes 10]
    binary scan $rbytes cu* blist
    set ts_chars {}
    for {set i 0} {$i < 10} {incr i} {
        set idx [expr {$ms % 32}]
        lappend ts_chars [string index $::CROCKFORD $idx]
        set ms [expr {$ms / 32}]
    }
    set out ""
    for {set i 9} {$i >= 0} {incr i -1} {
        append out [lindex $ts_chars $i]
    }
    for {set i 0} {$i < 16} {incr i} {
        set bitpos [expr {$i * 5}]
        set bidx [expr {$bitpos / 8}]
        set boff [expr {$bitpos % 8}]
        set b0 [lindex $blist $bidx]
        set b1 [expr {$bidx < 9 ? [lindex $blist [expr {$bidx + 1}]] : 0}]
        set val [expr {((($b0 << 8) | $b1) >> (11 - $boff)) & 31}]
        append out [string index $::CROCKFORD $val]
    }
    return $out
}

proc generate_uuid {} {
    set rbytes [::ta::random_bytes 16]
    binary scan $rbytes cu* blist
    lset blist 6 [expr {([lindex $blist 6] & 0x0f) | 0x40}]
    lset blist 8 [expr {([lindex $blist 8] & 0x3f) | 0x80}]
    set out ""
    for {set i 0} {$i < 16} {incr i} {
        if {$i in {4 6 8 10}} { append out "-" }
        append out [format "%02x" [lindex $blist $i]]
    }
    return $out
}

proc format_count {n} {
    set n [expr {wide($n)}]
    if {$n < 1000} { return [expr {$n}] }
    if {$n < 1000000} {
        set tenths [expr {($n + 50) / 100}]
        set whole [expr {$tenths / 10}]
        set frac [expr {$tenths % 10}]
        if {$whole >= 1000} { return "1M" }
        if {$frac == 0} { return "${whole}k" }
        return "${whole}.${frac}k"
    }
    set tenths [expr {($n + 50000) / 100000}]
    set whole [expr {$tenths / 10}]
    set frac [expr {$tenths % 10}]
    if {$frac == 0} { return "${whole}M" }
    return "${whole}.${frac}M"
}

proc shorten_home {p} {
    set h [get_home_dir]
    if {$h eq ""} { return $p }
    if {$p eq $h} { return "~" }
    set hl [string length $h]
    if {[string range $p 0 [expr {$hl - 1}]] eq $h && [string index $p $hl] eq "/"} {
        return "~[string range $p $hl end]"
    }
    return $p
}

proc rune_width {cp} {
    if {($cp >= 0x0300 && $cp <= 0x036f) ||
        ($cp >= 0x200b && $cp <= 0x200f) ||
        ($cp >= 0xfe00 && $cp <= 0xfe0f)} { return 0 }
    if {($cp >= 0x1100 && $cp <= 0x115f) ||
        ($cp >= 0x2e80 && $cp <= 0x303e) ||
        ($cp >= 0x3041 && $cp <= 0x33ff) ||
        ($cp >= 0x3400 && $cp <= 0x4dbf) ||
        ($cp >= 0x4e00 && $cp <= 0x9fff) ||
        ($cp >= 0xa000 && $cp <= 0xa4cf) ||
        ($cp >= 0xac00 && $cp <= 0xd7a3) ||
        ($cp >= 0xf900 && $cp <= 0xfaff) ||
        ($cp >= 0xfe30 && $cp <= 0xfe4f) ||
        ($cp >= 0xff00 && $cp <= 0xff60) ||
        ($cp >= 0xffe0 && $cp <= 0xffe6) ||
        ($cp >= 0x1f300 && $cp <= 0x1f64f) ||
        ($cp >= 0x1f900 && $cp <= 0x1f9ff) ||
        ($cp >= 0x20000 && $cp <= 0x3fffd)} { return 2 }
    return 1
}

proc cp_to_utf8_bytes {cp} {
    if {$cp < 0x80} { return [binary format c $cp] }
    if {$cp < 0x800} {
        return [binary format cc [expr {0xc0 | ($cp >> 6)}] [expr {0x80 | ($cp & 0x3f)}]]
    }
    if {$cp < 0x10000} {
        return [binary format ccc [expr {0xe0 | ($cp >> 12)}] \
            [expr {0x80 | (($cp >> 6) & 0x3f)}] [expr {0x80 | ($cp & 0x3f)}]]
    }
    return [binary format cccc [expr {0xf0 | ($cp >> 18)}] \
        [expr {0x80 | (($cp >> 12) & 0x3f)}] \
        [expr {0x80 | (($cp >> 6) & 0x3f)}] \
        [expr {0x80 | ($cp & 0x3f)}]]
}

proc utf8_bytes_to_cps {bytes} {
    binary scan $bytes cu* bl
    set n [llength $bl]
    set cps {}
    set i 0
    while {$i < $n} {
        set b0 [lindex $bl $i]
        if {$b0 < 0x80} {
            lappend cps $b0; incr i
        } elseif {($b0 & 0xe0) == 0xc0 && $i + 1 < $n} {
            lappend cps [expr {(($b0 & 0x1f) << 6) | ([lindex $bl [expr {$i+1}]] & 0x3f)}]
            incr i 2
        } elseif {($b0 & 0xf0) == 0xe0 && $i + 2 < $n} {
            lappend cps [expr {(($b0 & 0x0f) << 12) | (([lindex $bl [expr {$i+1}]] & 0x3f) << 6) | ([lindex $bl [expr {$i+2}]] & 0x3f)}]
            incr i 3
        } elseif {($b0 & 0xf8) == 0xf0 && $i + 3 < $n} {
            lappend cps [expr {(($b0 & 0x07) << 18) | (([lindex $bl [expr {$i+1}]] & 0x3f) << 12) | (([lindex $bl [expr {$i+2}]] & 0x3f) << 6) | ([lindex $bl [expr {$i+3}]] & 0x3f)}]
            incr i 4
        } else {
            lappend cps 0xfffd; incr i
        }
    }
    return $cps
}

proc cps_to_utf8_bytes {cps} {
    set b ""
    foreach cp $cps { append b [cp_to_utf8_bytes $cp] }
    return $b
}

proc utf8_byte_len {s} {
    return [string length [encoding convertto utf-8 $s]]
}

proc count_lines_spec {s} {
    if {$s eq ""} { return 0 }
    set cnt [llength [regexp -all -inline {\n} $s]]
    if {[string index $s end] ne "\n"} { incr cnt }
    return $cnt
}

proc truncate_chars {s maxc {ell 1}} {
    if {[string length $s] <= $maxc} { return $s }
    set sub [string range $s 0 [expr {$maxc - 1}]]
    if {$ell} { return "${sub}\u2026" }
    return $sub
}

proc first_line_trunc {s maxc} {
    set nl [string first "\n" $s]
    if {$nl >= 0} { set s [string range $s 0 [expr {$nl - 1}]] }
    return [truncate_chars [string trim $s] $maxc 1]
}

proc trim_spaces {s} {
    return [string trim $s " \t"]
}
