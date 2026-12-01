# 50-round-trip streaming agent loop + serial delegate

proc prepare_system_prompt {cfg agent hist_manifest} {
    set acfg [dict get [dict get $cfg agents] $agent]
    return [render_system_prompt $agent [dict create \
        model [dict get $acfg model] \
        cwd $::sess_cwd \
        date [::ta::today_iso] \
        git_branch [expr {$::sess_has_branch ? $::sess_branch : "none"}] \
        tools [format_tools_markdown $agent] \
        tasks [render_task_md] \
        history $hist_manifest]]
}

proc handle_delegate_call {cfg agent cid input_j} {
    session_append [dict create type [j_str "tool_use"] agent [j_str $agent] call_id [j_str $cid] name [j_str "delegate"] input $input_j]
    set target [j_get_str $input_j agent]
    set brief [j_get_str $input_j brief]
    if {$target ni {coder planner explorer}} {
        session_append [dict create type [j_str "tool_result"] agent [j_str $agent] call_id [j_str $cid] content [j_str "unknown delegate agent"] is_error [j_bool 1] truncated [j_bool 0] original_bytes [j_num 22]]
        print_delegate_end "error: unknown delegate agent" 1
        return 0
    }
    if {$target eq $agent} {
        session_append [dict create type [j_str "tool_result"] agent [j_str $agent] call_id [j_str $cid] content [j_str "cannot delegate to self"] is_error [j_bool 1] truncated [j_bool 0] original_bytes [j_num 23]]
        print_delegate_end "error: cannot delegate to self" 1
        return 0
    }
    if {$brief eq ""} {
        session_append [dict create type [j_str "tool_result"] agent [j_str $agent] call_id [j_str $cid] content [j_str "missing required parameter: brief"] is_error [j_bool 1] truncated [j_bool 0] original_bytes [j_num 32]]
        print_delegate_end "error: missing required parameter: brief" 1
        return 0
    }

    print_delegate_start $target $brief
    session_append [dict create type [j_str "delegate_start"] agent [j_str $agent] target [j_str $target] parent_call_id [j_str $cid] brief [j_str $brief]]
    session_append [dict create type [j_str "message"] role [j_str "user"] agent [j_str $target] content [j_arr [list [j_obj [dict create type [j_str "text"] text [j_str $brief]]]]]]

    set sub [run_agent_loop $cfg $target 1]
    set sst [dict get $sub status]
    if {$sst eq "cancelled"} {
        session_append [dict create type [j_str "delegate_end"] agent [j_str $agent] target [j_str $target] parent_call_id [j_str $cid] status [j_str "cancelled"]]
        print_delegate_end "cancelled" 0
        session_append [dict create type [j_str "tool_result"] agent [j_str $agent] call_id [j_str $cid] content [j_str "\[cancelled by user\]"] is_error [j_bool 1] truncated [j_bool 0] original_bytes [j_num 19]]
        return 1
    }
    if {$sst eq "ok"} {
        set txt [dict get $sub text]
        session_append [dict create type [j_str "delegate_end"] agent [j_str $agent] target [j_str $target] parent_call_id [j_str $cid] status [j_str "ok"]]
        print_delegate_end "[string length $txt] chars" 0
        session_append [dict create type [j_str "tool_result"] agent [j_str $agent] call_id [j_str $cid] content [j_str $txt] is_error [j_bool 0] truncated [j_bool 0] original_bytes [j_num [utf8_byte_len $txt]]]
        return 0
    }
    set err [expr {[dict exists $sub error] ? [dict get $sub error] : "delegate failed"}]
    session_append [dict create type [j_str "delegate_end"] agent [j_str $agent] target [j_str $target] parent_call_id [j_str $cid] status [j_str "error"]]
    print_delegate_end "error: [first_line_trunc $err 80]" 1
    session_append [dict create type [j_str "tool_result"] agent [j_str $agent] call_id [j_str $cid] content [j_str $err] is_error [j_bool 1] truncated [j_bool 0] original_bytes [j_num [utf8_byte_len $err]]]
    return 0
}

proc run_agent_loop {cfg agent is_sub} {
    set last_text ""
    for {set round 1} {$round <= 50} {incr round} {
        lassign [session_build_request $agent [dict get $cfg ctx_window]] msgs hist_manifest
        set sys_prompt [prepare_system_prompt $cfg $agent $hist_manifest]
        set res [provider_stream $cfg $agent $sys_prompt $msgs]
        set st [dict get $res status]
        if {$st eq "cancelled"} {
            set pt [dict get $res text]
            if {$pt ne ""} {
                session_append [dict create type [j_str "message"] role [j_str "assistant"] agent [j_str $agent] \
                    content [j_arr [list [j_obj [dict create type [j_str "text"] text [j_str $pt]]]]] \
                    stop_reason [j_str "cancelled"]]
            }
            if {!$is_sub} { print_cancelled_line }
            return [dict create status cancelled text $pt]
        }
        if {$st eq "error"} {
            set em [dict get $res error]
            if {!$is_sub} { print_error_line $em }
            return [dict create status error error $em]
        }
        set txt [dict get $res text]
        if {$txt ne ""} { set last_text $txt }
        set calls [dict get $res tool_calls]
        set blocks {}
        if {$txt ne ""} { lappend blocks [j_obj [dict create type [j_str "text"] text [j_str $txt]]] }
        foreach tc $calls {
            lappend blocks [j_obj [dict create type [j_str "tool_use"] id [j_str [dict get $tc id]] name [j_str [dict get $tc name]] input [dict get $tc input]]]
        }
        set msg [dict create type [j_str "message"] role [j_str "assistant"] agent [j_str $agent] \
            content [j_arr $blocks] stop_reason [j_str [dict get $res stop_reason]]]
        if {[dict get $res has_usage]} {
            set u [dict get $res usage]
            dict set msg usage [j_obj [dict create \
                in [j_num [dict get $u in]] \
                out [j_num [dict get $u out]] \
                cache_read [j_num [dict get $u cache_read]]]]
        }
        session_append $msg
        if {[llength $calls] == 0} {
            return [dict create status ok text $last_text]
        }
        set any_cancel 0
        foreach tc $calls {
            if {$any_cancel} { break }
            set cid [dict get $tc id]
            set nm [dict get $tc name]
            set inp [dict get $tc input]
            if {$nm eq "delegate"} {
                set any_cancel [handle_delegate_call $cfg $agent $cid $inp]
            } else {
                session_append [dict create type [j_str "tool_use"] agent [j_str $agent] call_id [j_str $cid] name [j_str $nm] input $inp]
                print_tool_call $nm [format_tool_arg_summary $nm $inp]
                set tr [dispatch_tool $agent $nm $inp]
                lassign [format_tool_result_summary $nm [dict get $tr content] [dict get $tr is_error] [dict get $tr hint]] sum errs
                print_tool_result $sum $errs
                session_append [dict create type [j_str "tool_result"] agent [j_str $agent] call_id [j_str $cid] \
                    content [j_str [dict get $tr content]] is_error [j_bool [dict get $tr is_error]] \
                    truncated [j_bool [dict get $tr truncated]] original_bytes [j_num [dict get $tr original_bytes]]]
                if {[dict get $tr cancelled]} {
                    if {!$is_sub} { print_cancelled_line }
                    set any_cancel 1
                }
            }
        }
        if {$any_cancel} {
            return [dict create status cancelled text $last_text]
        }
    }
    if {!$is_sub} { print_error_line "stopped after 50 model round-trips" }
    return [dict create status loop_cap error "stopped after 50 model round-trips"]
}
