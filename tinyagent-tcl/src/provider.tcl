# OpenAI Chat Completions & Anthropic Messages streaming SSE provider via curl -K -

proc curl_quote {s} {
    return "\"[string map {\\ \\\\ \" \\\"} $s]\""
}

proc build_curl_config {cfg prov body_path} {
    set is_anth [expr {$prov eq "anthropic"}]
    if {$is_anth} {
        set url "[strip_trailing_slash [dict get $cfg anthropic_base]]/v1/messages"
        set auth "x-api-key: [dict get $cfg anthropic_key]"
    } else {
        set url "[strip_trailing_slash [dict get $cfg openai_base]]/chat/completions"
        set auth "Authorization: Bearer [dict get $cfg openai_key]"
    }
    set s "url = [curl_quote $url]\n"
    append s "header = \"Content-Type: application/json\"\n"
    append s "header = \"Expect:\"\n"
    append s "header = [curl_quote $auth]\n"
    if {$is_anth} { append s "header = \"anthropic-version: 2023-06-01\"\n" }
    append s "data-binary = [curl_quote "@$body_path"]\n"
    return $s
}

proc build_openai_payload {cfg agent sys_prompt msgs stream max_tok} {
    set acfg [dict get [dict get $cfg agents] $agent]
    set out_msgs [list [j_obj [dict create role [j_str "system"] content [j_str $sys_prompt]]]]
    foreach m $msgs {
        lassign $m role blocks
        if {$role eq "assistant"} {
            set txt ""
            set tcs {}
            foreach b $blocks {
                set bt [j_get_str $b type]
                if {$bt eq "text"} {
                    append txt [j_get_str $b text]
                } elseif {$bt eq "tool_use"} {
                    set inp [j_get $b input]
                    set argstr [expr {[j_type $inp] eq "obj" ? [json_encode $inp] : "{}"}]
                    lappend tcs [j_obj [dict create \
                        id [j_str [j_get_str $b id]] \
                        type [j_str "function"] \
                        function [j_obj [dict create \
                            name [j_str [j_get_str $b name]] \
                            arguments [j_str $argstr]]]]]
                }
            }
            set am [dict create role [j_str "assistant"] content [expr {$txt ne "" ? [j_str $txt] : [j_null]}]]
            if {[llength $tcs] > 0} { dict set am tool_calls [j_arr $tcs] }
            lappend out_msgs [j_obj $am]
        } else {
            set utxt ""
            foreach b $blocks {
                set bt [j_get_str $b type]
                if {$bt eq "tool_result"} {
                    lappend out_msgs [j_obj [dict create \
                        role [j_str "tool"] \
                        tool_call_id [j_str [j_get_str $b tool_use_id]] \
                        content [j_str [j_get_str $b content]]]]
                } elseif {$bt eq "text"} {
                    append utxt [j_get_str $b text]
                }
            }
            if {$utxt ne ""} {
                lappend out_msgs [j_obj [dict create role [j_str "user"] content [j_str $utxt]]]
            }
        }
    }
    set pay [dict create \
        model [j_str [dict get $acfg model]] \
        stream [j_bool $stream] \
        max_completion_tokens [j_num $max_tok] \
        tools [openai_tools_jarr $agent] \
        messages [j_arr $out_msgs]]
    if {$stream} {
        dict set pay stream_options [j_obj [dict create include_usage [j_bool 1]]]
    }
    set re [dict get $cfg reasoning_effort]
    if {$re ne ""} { dict set pay reasoning_effort [j_str $re] }
    return [json_encode [j_obj $pay]]
}

proc build_anthropic_payload {cfg agent sys_prompt msgs stream max_tok} {
    set acfg [dict get [dict get $cfg agents] $agent]
    # Rule 5: merge consecutive same-role messages
    set merged {}
    foreach m $msgs {
        lassign $m role blocks
        if {[llength $blocks] == 0} { continue }
        if {[llength $merged] > 0 && [lindex [lindex $merged end] 0] eq $role} {
            set prev [lindex [lindex $merged end] 1]
            lset merged end [list $role [concat $prev $blocks]]
        } else {
            lappend merged [list $role $blocks]
        }
    }
    set jmsgs {}
    foreach m $merged {
        lassign $m role blocks
        lappend jmsgs [j_obj [dict create role [j_str $role] content [j_arr $blocks]]]
    }
    set pay [dict create \
        model [j_str [dict get $acfg model]] \
        stream [j_bool $stream] \
        max_tokens [j_num $max_tok] \
        system [j_str $sys_prompt] \
        tools [anthropic_tools_jarr $agent] \
        messages [j_arr $jmsgs]]
    return [json_encode [j_obj $pay]]
}

proc find_header_end {bytes} {
    set p1 [string first "\r\n\r\n" $bytes]
    set p2 [string first "\n\n" $bytes]
    if {$p1 >= 0 && $p2 >= 0} {
        if {$p1 < $p2} { return [list 1 $p1 [expr {$p1 + 4}]] }
        return [list 1 $p2 [expr {$p2 + 2}]]
    }
    if {$p1 >= 0} { return [list 1 $p1 [expr {$p1 + 4}]] }
    if {$p2 >= 0} { return [list 1 $p2 [expr {$p2 + 2}]] }
    return [list 0 0 0]
}

proc parse_http_status {hdr} {
    set nl [string first "\n" $hdr]
    if {$nl >= 0} { set hdr [string range $hdr 0 [expr {$nl - 1}]] }
    if {[regexp {HTTP/[0-9.]+[ \t]+([0-9]+)} $hdr _ code]} { return [expr {int($code)}] }
    return 0
}

proc extract_http_error {status body} {
    set tr [string trim $body]
    if {$tr eq ""} { return "HTTP $status" }
    lassign [json_decode $tr] ok d
    if {$ok && [j_type $d] eq "obj"} {
        set ed [j_get $d error]
        if {[j_type $ed] eq "obj" && [j_get_str $ed message] ne ""} {
            return [j_get_str $ed message]
        }
        if {[j_get_str $d message] ne ""} { return [j_get_str $d message] }
    }
    return "HTTP $status: [first_line_trunc $tr 200]"
}

proc provider_stream {cfg agent sys_prompt msgs} {
    set acfg [dict get [dict get $cfg agents] $agent]
    set prov [dict get $acfg provider]
    set payload [expr {$prov eq "anthropic" \
        ? [build_anthropic_payload $cfg $agent $sys_prompt $msgs 1 32000] \
        : [build_openai_payload $cfg $agent $sys_prompt $msgs 1 32000]}]
    set tmp [::ta::mktemp_0600]
    if {$tmp eq ""} { return [dict create status error error "failed to create temp file"] }
    ::ta::write_file_mode $tmp [encoding convertto utf-8 $payload] 0600
    set curl_cfg [build_curl_config $cfg $prov $tmp]
    set sp [::ta::spawn_curl]
    if {[llength $sp] != 4} {
        catch {file delete -force $tmp}
        return [dict create status error error "failed to spawn curl"]
    }
    lassign $sp pid infd outfd errfd
    ::ta::write_fd $infd [encoding convertto utf-8 $curl_cfg]
    ::ta::close_fd $infd
    ::ta::set_active_child $pid

    set raw ""
    set err_body ""
    set in_hdr 1
    set http_st 0
    set cur_ev ""
    set data_lines {}
    set text_out ""
    set prefix_printed 0
    set ended_nl 0
    set done_seen 0
    set stream_err ""
    set stop_reason "end_turn"
    set has_usage 0
    set in_tok 0; set out_tok 0; set cache_tok 0
    set calls_by_idx [dict create]
    set call_order {}
    set timed_out 0
    set cancelled 0
    set last_data [::ta::now_ms]
    set idle_ms [expr {wide([dict get $cfg idle_timeout_s]) * 1000}]

    while {$stream_err eq "" && !$done_seen} {
        if {[::ta::sigint_flag]} {
            set cancelled 1
            ::ta::kill_pgrp $pid 500
            break
        }
        lassign [::ta::poll_read $outfd 100] pst chunk
        if {$pst eq "eintr"} { continue }
        if {$pst eq "timeout"} {
            if {[::ta::now_ms] - $last_data >= $idle_ms} {
                set timed_out 1
                ::ta::kill_pgrp $pid 500
                break
            }
            continue
        }
        if {$pst eq "eof"} { break }
        set last_data [::ta::now_ms]
        append raw $chunk
        while {$in_hdr} {
            lassign [find_header_end $raw] found hlen boff
            if {!$found} { break }
            set http_st [parse_http_status [string range $raw 0 [expr {$hlen - 1}]]]
            set raw [string range $raw $boff end]
            if {!($http_st >= 100 && $http_st < 200)} { set in_hdr 0 }
        }
        if {!$in_hdr} {
            if {$http_st < 200 || $http_st >= 300} {
                append err_body $raw
                set raw ""
            } else {
                while {1} {
                    set nl [string first "\n" $raw]
                    if {$nl < 0} { break }
                    set linebytes [string range $raw 0 [expr {$nl - 1}]]
                    set raw [string range $raw [expr {$nl + 1}] end]
                    set line [encoding convertfrom utf-8 $linebytes]
                    if {[string index $line end] eq "\r"} { set line [string range $line 0 end-1] }
                    if {$line eq ""} {
                        if {[llength $data_lines] > 0} {
                            set dstr [string trim [join $data_lines "\n"]]
                            set data_lines {}
                            if {$dstr ne ""} {
                                if {$prov eq "anthropic"} {
                                    lassign [json_decode $dstr] jok jd
                                    if {$jok && [j_type $jd] eq "obj"} {
                                        set typ [j_get_str $jd type $cur_ev]
                                        switch -- $typ {
                                            error {
                                                set ed [j_get $jd error]
                                                set stream_err [j_get_str $ed message "provider error"]
                                            }
                                            message_stop { set done_seen 1 }
                                            message_start {
                                                set msg [j_get $jd message]
                                                set u [j_get $msg usage]
                                                if {[j_type $u] eq "obj"} {
                                                    set in_tok [j_get_int $u input_tokens 0]
                                                    set cache_tok [j_get_int $u cache_read_input_tokens 0]
                                                    set has_usage 1
                                                }
                                            }
                                            message_delta {
                                                set dl [j_get $jd delta]
                                                if {[j_get_str $dl stop_reason] ne ""} { set stop_reason [j_get_str $dl stop_reason] }
                                                set u [j_get $jd usage]
                                                if {[j_type $u] eq "obj"} {
                                                    set out_tok [j_get_int $u output_tokens 0]
                                                    set has_usage 1
                                                }
                                            }
                                            content_block_start {
                                                set idx [j_get_int $jd index 0]
                                                set cb [j_get $jd content_block]
                                                if {[j_get_str $cb type] eq "tool_use"} {
                                                    if {![dict exists $calls_by_idx $idx]} { lappend call_order $idx }
                                                    dict set calls_by_idx $idx [dict create id [j_get_str $cb id] name [j_get_str $cb name] args ""]
                                                }
                                            }
                                            content_block_delta {
                                                set idx [j_get_int $jd index 0]
                                                set dl [j_get $jd delta]
                                                set dt [j_get_str $dl type]
                                                if {$dt eq "text_delta"} {
                                                    set t [j_get_str $dl text]
                                                    if {$t ne ""} {
                                                        if {!$prefix_printed} { print_agent_prefix $agent; set prefix_printed 1 }
                                                        out_str $t
                                                        append text_out $t
                                                        set ended_nl [expr {[string index $t end] eq "\n"}]
                                                    }
                                                } elseif {$dt eq "input_json_delta" && [dict exists $calls_by_idx $idx]} {
                                                    set c [dict get $calls_by_idx $idx]
                                                    dict set c args "[dict get $c args][j_get_str $dl partial_json]"
                                                    dict set calls_by_idx $idx $c
                                                }
                                            }
                                        }
                                    }
                                } else {
                                    if {$dstr eq "\[DONE\]"} {
                                        set done_seen 1
                                    } else {
                                        lassign [json_decode $dstr] jok jd
                                        if {$jok && [j_type $jd] eq "obj"} {
                                            set ed [j_get $jd error]
                                            if {[j_type $ed] eq "obj"} {
                                                set stream_err [j_get_str $ed message "provider error"]
                                            }
                                            set u [j_get $jd usage]
                                            if {[j_type $u] eq "obj"} {
                                                set in_tok [j_get_int $u prompt_tokens 0]
                                                set out_tok [j_get_int $u completion_tokens 0]
                                                set ptd [j_get $u prompt_tokens_details]
                                                set cache_tok [expr {[j_type $ptd] eq "obj" ? [j_get_int $ptd cached_tokens 0] : 0}]
                                                set has_usage 1
                                            }
                                            set chs [j_get $jd choices]
                                            if {[j_type $chs] eq "arr" && [llength [j_val $chs]] > 0} {
                                                set ch [lindex [j_val $chs] 0]
                                                set fr [j_get_str $ch finish_reason]
                                                if {$fr ne ""} {
                                                    switch -- $fr {
                                                        stop { set stop_reason "end_turn" }
                                                        tool_calls { set stop_reason "tool_use" }
                                                        length { set stop_reason "max_tokens" }
                                                        default { set stop_reason $fr }
                                                    }
                                                }
                                                set dl [j_get $ch delta]
                                                if {[j_type $dl] eq "obj"} {
                                                    set t [j_get_str $dl content]
                                                    if {$t ne ""} {
                                                        if {!$prefix_printed} { print_agent_prefix $agent; set prefix_printed 1 }
                                                        out_str $t
                                                        append text_out $t
                                                        set ended_nl [expr {[string index $t end] eq "\n"}]
                                                    }
                                                    set tcs [j_get $dl tool_calls]
                                                    if {[j_type $tcs] eq "arr"} {
                                                        foreach tc [j_val $tcs] {
                                                            set idx [j_get_int $tc index 0]
                                                            if {![dict exists $calls_by_idx $idx]} {
                                                                lappend call_order $idx
                                                                dict set calls_by_idx $idx [dict create id "" name "" args ""]
                                                            }
                                                            set c [dict get $calls_by_idx $idx]
                                                            if {[j_get_str $tc id] ne ""} { dict set c id [j_get_str $tc id] }
                                                            set fn [j_get $tc function]
                                                            if {[j_type $fn] eq "obj"} {
                                                                if {[j_get_str $fn name] ne ""} { dict set c name [j_get_str $fn name] }
                                                                if {[j_get_str $fn arguments] ne ""} {
                                                                    dict set c args "[dict get $c args][j_get_str $fn arguments]"
                                                                }
                                                            }
                                                            dict set calls_by_idx $idx $c
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        set cur_ev ""
                    } elseif {[string index $line 0] eq ":"} {
                        # comment
                    } elseif {[string first "event:" $line] == 0} {
                        set cur_ev [string trim [string range $line 6 end]]
                    } elseif {[string first "data:" $line] == 0} {
                        set dv [string range $line 5 end]
                        if {[string index $dv 0] eq " "} { set dv [string range $dv 1 end] }
                        lappend data_lines $dv
                    }
                    if {$stream_err ne "" || $done_seen} { break }
                }
            }
        }
    }

    ::ta::set_active_child 0
    if {$prefix_printed && !$ended_nl} { out_str "\n" }

    set cerr ""
    while {1} {
        lassign [::ta::poll_read $errfd 50] est ech
        if {$est eq "data"} { append cerr $ech } else { break }
    }
    ::ta::close_fd $outfd
    ::ta::close_fd $errfd
    catch {file delete -force $tmp}

    if {$cancelled} {
        return [dict create status cancelled text $text_out stop_reason cancelled]
    }
    if {$timed_out} {
        return [dict create status error error "no data from $prov for [dict get $cfg idle_timeout_s]s"]
    }
    if {$stream_err ne ""} {
        ::ta::kill_pgrp $pid 200
        return [dict create status error error $stream_err]
    }
    if {$in_hdr} {
        set ec [::ta::waitpid $pid]
        set tr [string trim [encoding convertfrom utf-8 $cerr]]
        return [dict create status error error [expr {$tr ne "" ? $tr : "transport error (curl exit $ec)"}]]
    }
    if {$http_st < 200 || $http_st >= 300} {
        ::ta::waitpid $pid
        return [dict create status error error [extract_http_error $http_st [encoding convertfrom utf-8 $err_body]]]
    }
    set ec [::ta::waitpid $pid]
    if {$ec != 0 && !$done_seen} {
        set tr [string trim [encoding convertfrom utf-8 $cerr]]
        return [dict create status error error [expr {$tr ne "" ? $tr : "transport error (curl exit $ec)"}]]
    }
    set calls {}
    foreach idx $call_order {
        set c [dict get $calls_by_idx $idx]
        set cid [dict get $c id]
        if {$cid eq ""} { set cid [generate_uuid] }
        set astr [string trim [dict get $c args]]
        lassign [json_decode $astr] aok aj
        if {!$aok || [j_type $aj] ne "obj"} { set aj [j_obj [dict create]] }
        lappend calls [dict create id $cid name [dict get $c name] input $aj]
    }
    if {[llength $calls] > 0} { set stop_reason "tool_use" }
    set res [dict create status ok text $text_out tool_calls $calls stop_reason $stop_reason has_usage $has_usage]
    if {$has_usage} {
        dict set res usage [dict create in $in_tok out $out_tok cache_read $cache_tok]
    }
    return $res
}

proc provider_debug_prompt {cfg agent sys_prompt user_text} {
    set acfg [dict get [dict get $cfg agents] $agent]
    set prov [dict get $acfg provider]
    set msgs [list [list "user" [list [j_obj [dict create type [j_str "text"] text [j_str $user_text]]]]]]
    set payload [expr {$prov eq "anthropic" \
        ? [build_anthropic_payload $cfg $agent $sys_prompt $msgs 0 1024] \
        : [build_openai_payload $cfg $agent $sys_prompt $msgs 0 1024]}]
    set tmp [::ta::mktemp_0600]
    if {$tmp eq ""} { return [list 0 "failed to create temp file"] }
    ::ta::write_file_mode $tmp [encoding convertto utf-8 $payload] 0600
    set curl_cfg [build_curl_config $cfg $prov $tmp]
    set sp [::ta::spawn_curl]
    if {[llength $sp] != 4} { catch {file delete -force $tmp}; return [list 0 "failed to spawn curl"] }
    lassign $sp pid infd outfd errfd
    ::ta::write_fd $infd [encoding convertto utf-8 $curl_cfg]
    ::ta::close_fd $infd
    set raw ""; set cerr ""
    while {1} { lassign [::ta::poll_read $outfd 60000] st ch; if {$st eq "data"} { append raw $ch } else { break } }
    while {1} { lassign [::ta::poll_read $errfd 50] st ch; if {$st eq "data"} { append cerr $ch } else { break } }
    ::ta::close_fd $outfd; ::ta::close_fd $errfd
    set ec [::ta::waitpid $pid]
    catch {file delete -force $tmp}
    if {$ec != 0} {
        set tr [string trim [encoding convertfrom utf-8 $cerr]]
        return [list 0 [expr {$tr ne "" ? $tr : "curl failed (exit $ec)"}]]
    }
    set http_st 0
    while {1} {
        lassign [find_header_end $raw] found hlen boff
        if {!$found} { break }
        set http_st [parse_http_status [string range $raw 0 [expr {$hlen - 1}]]]
        set raw [string range $raw $boff end]
        if {!($http_st >= 100 && $http_st < 200)} { break }
    }
    set body [encoding convertfrom utf-8 $raw]
    if {$http_st >= 200 && $http_st < 300} { return [list 1 $body] }
    return [list 0 [extract_http_error $http_st $body]]
}
