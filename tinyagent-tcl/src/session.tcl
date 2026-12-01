# Append-only JSONL session store, --resume, safe buffer, Rules 0-4 repair

set ::sess_id ""
set ::sess_path ""
set ::sess_cwd ""
set ::sess_branch ""
set ::sess_has_branch 0
set ::sess_agent "coder"
set ::sess_model "gpt-6-luna"
set ::sess_created 0
set ::sess_entries {}

proc sessions_dir {} {
    return "[get_home_dir]/.tinyagent/sessions"
}

proc session_init_new {cwd branch has_branch agent model} {
    set ::sess_id [generate_ulid]
    set ::sess_path "[sessions_dir]/${::sess_id}.jsonl"
    set ::sess_cwd $cwd
    set ::sess_branch $branch
    set ::sess_has_branch $has_branch
    set ::sess_agent $agent
    set ::sess_model $model
    set ::sess_created 0
    set ::sess_entries {}
}

proc write_session_start {} {
    set d [dict create \
        type [j_str "session_start"] \
        id [j_str [generate_ulid]] \
        ts [j_str [::ta::now_rfc3339]] \
        cwd [j_str $::sess_cwd] \
        git_branch [expr {$::sess_has_branch ? [j_str $::sess_branch] : [j_null]}] \
        agent [j_str $::sess_agent] \
        model [j_str $::sess_model]]
    set j [j_obj $d]
    set line "[json_encode $j]\n"
    ensure_parent_dir $::sess_path
    ::ta::append_file_0600 $::sess_path [encoding convertto utf-8 $line]
    lappend ::sess_entries $j
    set ::sess_created 1
}

proc session_append {d} {
    if {!$::sess_created} { write_session_start }
    dict set d id [j_str [generate_ulid]]
    dict set d ts [j_str [::ta::now_rfc3339]]
    set j [j_obj $d]
    set line "[json_encode $j]\n"
    ::ta::append_file_0600 $::sess_path [encoding convertto utf-8 $line]
    lappend ::sess_entries $j
    return $j
}

proc session_load {spec} {
    set dir [sessions_dir]
    set files [::ta::list_jsonl_desc $dir]
    set found ""
    foreach f $files {
        set stem [string range $f 0 end-6]
        if {$spec eq "last" || $stem eq $spec || [string first $spec $stem] == 0} {
            set found "$dir/$f"
            set ::sess_id $stem
            break
        }
    }
    if {$found eq ""} { return 0 }
    lassign [::ta::read_file_bytes $found] ok rawbytes
    if {!$ok} { return 0 }
    set raw [encoding convertfrom utf-8 $rawbytes]
    set ::sess_path $found
    set ::sess_cwd ""
    set ::sess_branch ""
    set ::sess_has_branch 0
    set ::sess_agent "coder"
    set ::sess_model "gpt-6-luna"
    set ::sess_entries {}
    foreach line [split $raw "\n"] {
        set tr [string trim $line]
        if {$tr eq ""} { continue }
        lassign [json_decode $tr] jok jv
        if {$jok && [j_type $jv] eq "obj"} {
            lappend ::sess_entries $jv
            if {[j_get_str $jv type] eq "session_start"} {
                set ::sess_cwd [j_get_str $jv cwd]
                set br [j_get $jv git_branch]
                if {[j_type $br] eq "str" && [j_val $br] ne ""} {
                    set ::sess_branch [j_val $br]
                    set ::sess_has_branch 1
                }
                set ag [j_get_str $jv agent]
                if {$ag ne ""} { set ::sess_agent $ag }
                set md [j_get_str $jv model]
                if {$md ne ""} { set ::sess_model $md }
            }
        }
    }
    set ::sess_created 1
    return 1
}

proc session_last_used_tokens {agent} {
    for {set i [expr {[llength $::sess_entries] - 1}]} {$i >= 0} {incr i -1} {
        set e [lindex $::sess_entries $i]
        if {[j_get_str $e type] eq "message" &&
            [j_get_str $e role] eq "assistant" &&
            [j_get_str $e agent] eq $agent} {
            set u [j_get $e usage]
            if {[j_type $u] eq "obj"} {
                return [expr {[j_get_int $u in 0] + [j_get_int $u out 0] + [j_get_int $u cache_read 0]}]
            }
        }
    }
    return 0
}

proc blocks_has_type {blocks typ} {
    foreach b $blocks {
        if {[j_get_str $b type] eq $typ} { return 1 }
    }
    return 0
}

proc session_build_request {agent ctx_window} {
    set raw_msgs {}
    set idx 0
    foreach e $::sess_entries {
        if {[j_get_str $e agent] eq $agent} {
            set typ [j_get_str $e type]
            if {$typ eq "message"} {
                set cnode [j_get $e content]
                if {[j_type $cnode] eq "arr"} {
                    set kept {}
                    foreach b [j_val $cnode] {
                        if {[j_get_str $b type] ne "text" || [j_get_str $b text] ne ""} {
                            lappend kept $b
                        }
                    }
                    if {[llength $kept] > 0} {
                        lappend raw_msgs [list [j_get_str $e role] $kept $idx]
                    }
                }
            } elseif {$typ eq "tool_result"} {
                set blk [j_obj [dict create \
                    type [j_str "tool_result"] \
                    tool_use_id [j_str [j_get_str $e call_id]] \
                    content [j_str [j_get_str $e content]] \
                    is_error [j_bool [j_get_bool $e is_error 0]]]]
                lappend raw_msgs [list "user" [list $blk] $idx]
            }
        }
        incr idx
    }

    # Safe buffer (30% of ctx_window)
    set budget [expr {wide($ctx_window) * 30 / 100}]
    set used 0
    set n [llength $raw_msgs]
    set keep_from $n
    for {set i [expr {$n - 1}]} {$i >= 0} {incr i -1} {
        lassign [lindex $raw_msgs $i] _ blocks _
        set est [expr {[string length [json_encode [j_arr $blocks]]] / 4 + 16}]
        if {$i == $n - 1 || $used + $est <= $budget} {
            incr used $est
            set keep_from $i
        } else {
            break
        }
    }

    # Rule 1: start with user
    while {$keep_from < $n && [lindex [lindex $raw_msgs $keep_from] 0] ne "user"} {
        incr keep_from
    }

    set hist_manifest ""
    if {$keep_from > 0} {
        set last_omit [lindex [lindex $raw_msgs [expr {$keep_from - 1}]] 2]
        set hist_manifest "Earlier turns in this session were omitted from the active window. Use `read_history` to inspect them (indices 0..$last_omit)."
    }

    # Merge consecutive user tool_result messages
    set merged {}
    for {set j $keep_from} {$j < $n} {incr j} {
        lassign [lindex $raw_msgs $j] role blocks _
        if {[llength $merged] > 0 && $role eq "user" &&
            [lindex [lindex $merged end] 0] eq "user" &&
            [blocks_has_type $blocks tool_result] &&
            [blocks_has_type [lindex [lindex $merged end] 1] tool_result]} {
            set prev_blocks [lindex [lindex $merged end] 1]
            lset merged end [list "user" [concat $prev_blocks $blocks]]
        } else {
            lappend merged [list $role $blocks]
        }
    }

    # Rule 2: drop orphan tool_result blocks
    set after_r2 {}
    foreach m $merged {
        lassign $m role blocks
        if {$role eq "user" && [blocks_has_type $blocks tool_result]} {
            set valid [dict create]
            if {[llength $after_r2] > 0 && [lindex [lindex $after_r2 end] 0] eq "assistant"} {
                foreach pb [lindex [lindex $after_r2 end] 1] {
                    if {[j_get_str $pb type] eq "tool_use"} { dict set valid [j_get_str $pb id] 1 }
                }
            }
            set kept {}
            foreach b $blocks {
                if {[j_get_str $b type] ne "tool_result" || [dict exists $valid [j_get_str $b tool_use_id]]} {
                    lappend kept $b
                }
            }
            if {[llength $kept] > 0} { lappend after_r2 [list $role $kept] }
        } else {
            lappend after_r2 [list $role $blocks]
        }
    }

    # Rule 3: drop unanswered tool_use blocks
    set after_r3 {}
    set m2 [llength $after_r2]
    for {set j 0} {$j < $m2} {incr j} {
        lassign [lindex $after_r2 $j] role blocks
        if {$role eq "assistant" && [blocks_has_type $blocks tool_use]} {
            set answered [dict create]
            if {$j + 1 < $m2 && [lindex [lindex $after_r2 [expr {$j + 1}]] 0] eq "user"} {
                foreach nb [lindex [lindex $after_r2 [expr {$j + 1}]] 1] {
                    if {[j_get_str $nb type] eq "tool_result"} { dict set answered [j_get_str $nb tool_use_id] 1 }
                }
            }
            set kept {}
            foreach b $blocks {
                if {[j_get_str $b type] ne "tool_use" || [dict exists $answered [j_get_str $b id]]} {
                    lappend kept $b
                }
            }
            if {[llength $kept] > 0} { lappend after_r3 [list $role $kept] }
        } else {
            lappend after_r3 [list $role $blocks]
        }
    }

    # Final Rule 1 check
    set st 0
    set m3 [llength $after_r3]
    while {$st < $m3 && [lindex [lindex $after_r3 $st] 0] ne "user"} { incr st }
    return [list [lrange $after_r3 $st end] $hist_manifest]
}
