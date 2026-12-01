# Declarative tool registry, subprocess runner, all tools, and transcript replay

set ::TOOL_ORDER {bash grep read write read_history task_create task_list task_update delegate}

array set ::TOOL_DESC {
    bash         "Run a bash command and return merged stdout/stderr and exit code."
    grep         "Search files for a regex pattern using ripgrep (or grep -R fallback)."
    read         "Read a UTF-8 text file, optionally slicing by 1-based offset and limit."
    write        "Create or overwrite a file with UTF-8 content, creating parent directories."
    read_history "Inspect earlier session history entries omitted from the active context window."
    task_create  "Create a new task list with a title and items."
    task_list    "List tasks in the active task list."
    task_update  "Update a task item's status or text."
    delegate     "Delegate a focused subtask to another agent (explorer or planner)."
}

array set ::TOOL_PARAMS_JSON {
    bash         {{"type":"object","properties":{"command":{"type":"string"},"timeout_s":{"type":"integer"}},"required":["command"]}}
    grep         {{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string"},"glob":{"type":"string"},"case_insensitive":{"type":"boolean"}},"required":["pattern"]}}
    read         {{"type":"object","properties":{"path":{"type":"string"},"offset":{"type":"integer"},"limit":{"type":"integer"}},"required":["path"]}}
    write        {{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}}
    read_history {{"type":"object","properties":{"offset":{"type":"integer"},"limit":{"type":"integer"},"role":{"type":"string"},"tool":{"type":"string"},"expand_index":{"type":"integer"}}}}
    task_create  {{"type":"object","properties":{"title":{"type":"string"},"items":{"type":"array","items":{"type":"string"}}},"required":["title","items"]}}
    task_list    {{"type":"object","properties":{"status":{"type":"string","enum":["pending","in_progress","done"]}}}}
    task_update  {{"type":"object","properties":{"id":{"type":"string"},"status":{"type":"string","enum":["pending","in_progress","done"]},"text":{"type":"string"}},"required":["id"]}}
    delegate     {{"type":"object","properties":{"agent":{"type":"string","enum":["explorer","planner","coder"]},"brief":{"type":"string"}},"required":["agent","brief"]}}
}

array set ::AGENT_TOOLS {
    coder    {bash grep read write read_history task_create task_list task_update delegate}
    planner  {grep read read_history task_create task_list task_update delegate}
    explorer {grep read read_history}
}

proc tool_allowed {agent name} {
    if {![info exists ::AGENT_TOOLS($agent)]} { return 0 }
    return [expr {$name in $::AGENT_TOOLS($agent)}]
}

proc format_tools_markdown {agent} {
    set out ""
    foreach t $::AGENT_TOOLS($agent) {
        append out "- `$t`: $::TOOL_DESC($t)\n"
    }
    return $out
}

proc openai_tools_jarr {agent} {
    set lst {}
    foreach t $::AGENT_TOOLS($agent) {
        lassign [json_decode $::TOOL_PARAMS_JSON($t)] _ pnode
        lappend lst [j_obj [dict create \
            type [j_str "function"] \
            function [j_obj [dict create \
                name [j_str $t] \
                description [j_str $::TOOL_DESC($t)] \
                parameters $pnode]]]]
    }
    return [j_arr $lst]
}

proc anthropic_tools_jarr {agent} {
    set lst {}
    foreach t $::AGENT_TOOLS($agent) {
        lassign [json_decode $::TOOL_PARAMS_JSON($t)] _ pnode
        lappend lst [j_obj [dict create \
            name [j_str $t] \
            description [j_str $::TOOL_DESC($t)] \
            input_schema $pnode]]
    }
    return [j_arr $lst]
}

# ── Subprocess Runner (process group + timeout + SIGINT) ─────────────────────
proc run_bash_cmd {cmd timeout_s} {
    set sp [::ta::spawn_bash $cmd]
    if {[llength $sp] != 2} {
        return [dict create out "failed to spawn bash" exit 127 timed_out 0 cancelled 0]
    }
    lassign $sp pid fd
    ::ta::set_active_child $pid
    set deadline [expr {[::ta::now_ms] + wide($timeout_s) * 1000}]
    set outbytes ""
    set timed_out 0
    set cancelled 0
    while {1} {
        if {[::ta::sigint_flag]} {
            set cancelled 1
            ::ta::kill_pgrp $pid 500
            break
        }
        if {$timeout_s > 0 && [::ta::now_ms] >= $deadline} {
            set timed_out 1
            ::ta::kill_pgrp $pid 2000
            break
        }
        lassign [::ta::poll_read $fd 50] st chunk
        if {$st eq "eof"} { break }
        if {$st eq "data"} { append outbytes $chunk }
    }
    ::ta::set_active_child 0
    ::ta::close_fd $fd
    set code [expr {($timed_out || $cancelled) ? 0 : [::ta::waitpid $pid]}]
    return [dict create out [encoding convertfrom utf-8 $outbytes] exit $code timed_out $timed_out cancelled $cancelled]
}

proc detect_git_branch {} {
    set r [run_bash_cmd "git rev-parse --abbrev-ref HEAD 2>/dev/null" 5]
    if {![dict get $r timed_out] && ![dict get $r cancelled] && [dict get $r exit] == 0} {
        set tr [string trim [dict get $r out]]
        if {$tr ne ""} { return [list 1 $tr] }
    }
    return [list 0 ""]
}

proc truncate_output {s} {
    set raw [encoding convertto utf-8 $s]
    set orig [string length $raw]
    set trunc 0
    set s1 $s
    if {$orig > 102400} {
        set s1 [encoding convertfrom utf-8 [string range $raw 0 102399]]
        set trunc 1
    }
    set lines [split $s1 "\n"]
    if {[llength $lines] > 2001} {
        set s1 "[join [lrange $lines 0 1999] \n]\n"
        set trunc 1
    }
    if {$trunc} {
        return [list "${s1}\n\[output truncated: ${orig} bytes total\]" 1 $orig]
    }
    return [list $s1 0 $orig]
}

proc sh_quote {s} {
    return "'[string map {' {'\''}} $s]'"
}

# ── Task Store (archive to <session-dir>/archive/tasks-<ulid>.json) ──────────
set ::active_tasks_exists 0
set ::active_tasks_title ""
set ::active_tasks_items {}

proc render_task_md {{filter_st ""}} {
    if {!$::active_tasks_exists} { return "" }
    set out "# ${::active_tasks_title}\n"
    foreach it $::active_tasks_items {
        set st [dict get $it status]
        if {$filter_st eq "" || $st eq $filter_st} {
            switch -- $st {
                in_progress { set box "\[~\]" }
                done        { set box "\[x\]" }
                default     { set box "\[ \]" }
            }
            append out "- $box [dict get $it id] [dict get $it text]\n"
        }
    }
    return $out
}

proc archive_current_tasks {} {
    if {!$::active_tasks_exists} { return }
    set sdir [string range $::sess_path 0 end-6]
    set apath "${sdir}/archive/tasks-[generate_ulid].json"
    ensure_parent_dir $apath
    set jitems {}
    foreach it $::active_tasks_items {
        lappend jitems [j_obj [dict create \
            id [j_str [dict get $it id]] \
            status [j_str [dict get $it status]] \
            text [j_str [dict get $it text]]]]
    }
    set j [j_obj [dict create title [j_str $::active_tasks_title] items [j_arr $jitems]]]
    ::ta::write_file_mode $apath [encoding convertto utf-8 [json_encode $j]] 0600
}

# ── Arg & Result Summary Formatters ──────────────────────────────────────────
proc format_tool_arg_summary {name input_j} {
    set raw ""
    switch -- $name {
        bash  { set raw [j_get_str $input_j command] }
        read - write { set raw [j_get_str $input_j path] }
        grep  {
            set pat [j_get_str $input_j pattern]
            set p [j_get_str $input_j path]
            set raw [expr {$p ne "" ? "$pat in $p" : $pat}]
        }
        read_history {
            if {[j_type [j_get $input_j expand_index]] eq "num"} {
                set raw "expand [j_get_int $input_j expand_index 0]"
            } else {
                set off [j_get_int $input_j offset 0]
                set lim [j_get_int $input_j limit 20]
                if {$lim <= 0} { set lim 20 }
                set raw "${off}+${lim}"
            }
        }
        task_create { set raw [j_get_str $input_j title] }
        task_update {
            set id [j_get_str $input_j id]
            set st [j_get_str $input_j status]
            set raw [expr {$st ne "" ? "$id $st" : "$id text"}]
        }
    }
    return [truncate_chars $raw 80 1]
}

proc format_tool_result_summary {name content is_err {hint ""}} {
    if {$content eq "\[cancelled by user\]"} { return [list "cancelled" 0] }
    if {$hint ne ""} { return [list $hint 0] }
    if {$is_err} { return [list "error: [first_line_trunc $content 80]" 1] }
    switch -- $name {
        bash {
            if {[string first "killed after " $content] == 0} {
                return [list [first_line_trunc $content 80] 0]
            }
            if {[string first "exit=" $content] == 0} {
                return [list "[string trim $content] \u00b7 0 lines" 0]
            }
            set idx [string last "\nexit=" $content]
            if {$idx >= 0} {
                set ex [string trim [string range $content [expr {$idx + 1}] end]]
                set body "[string range $content 0 [expr {$idx - 1}]]\n"
                return [list "$ex \u00b7 [count_lines_spec $body] lines" 0]
            }
            return [list "exit=0 \u00b7 [count_lines_spec $content] lines" 0]
        }
        read { return [list "[count_lines_spec $content] lines" 0] }
        write {
            lassign [json_decode $content] ok wd
            set nb [expr {$ok ? [j_get_int $wd bytes_written [utf8_byte_len $content]] : [utf8_byte_len $content]}]
            return [list "$nb bytes" 0]
        }
        grep {
            if {[string trim $content] eq ""} { return [list "no matches" 0] }
            return [list "[count_lines_spec $content] matches" 0]
        }
        read_history {
            if {[string index [string trim $content] 0] eq "\{"} { return [list "1 entries" 0] }
            return [list "[count_lines_spec $content] entries" 0]
        }
        default { return [list "ok" 0] }
    }
}

# ── Tool Dispatch ────────────────────────────────────────────────────────────
proc make_tres {content is_err {trunc 0} {orig 0} {hint ""} {cancelled 0}} {
    return [dict create content $content is_error $is_err truncated $trunc original_bytes $orig hint $hint cancelled $cancelled]
}

proc dispatch_tool {agent name input_j} {
    if {![tool_allowed $agent $name]} {
        return [make_tres "unknown or disallowed tool: $name" 1]
    }
    switch -- $name {
        bash {
            set cmd [j_get_str $input_j command]
            if {$cmd eq ""} { return [make_tres "missing required parameter: command" 1] }
            set tos [j_get_int $input_j timeout_s 120]
            if {$tos <= 0} { set tos 120 }
            set r [run_bash_cmd $cmd $tos]
            if {[dict get $r cancelled]} { return [make_tres "\[cancelled by user\]" 1 0 19 "cancelled" 1] }
            if {[dict get $r timed_out]} {
                set m "killed after ${tos}s timeout"
                return [make_tres $m 1 0 0 $m 0]
            }
            set raw [dict get $r out]
            set lines [count_lines_spec $raw]
            lassign [truncate_output $raw] body trunc orig
            set code [dict get $r exit]
            if {$body eq ""} { set content "exit=$code" } \
            elseif {[string index $body end] eq "\n"} { set content "${body}exit=$code" } \
            else { set content "${body}\nexit=$code" }
            return [make_tres $content 0 $trunc $orig "exit=$code \u00b7 $lines lines" 0]
        }
        grep {
            set pat [j_get_str $input_j pattern]
            if {$pat eq ""} { return [make_tres "missing required parameter: pattern" 1] }
            set p [j_get_str $input_j path]
            set g [j_get_str $input_j glob]
            set ci [j_get_bool $input_j case_insensitive 0]
            set cmd "if command -v rg >/dev/null 2>&1; then rg --line-number --no-heading --color=never"
            if {$ci} { append cmd " -i" }
            if {$g ne ""} { append cmd " -g [sh_quote $g]" }
            append cmd " -- [sh_quote $pat]"
            if {$p ne ""} { append cmd " [sh_quote $p]" }
            append cmd "; else grep -Rn --color=never"
            if {$ci} { append cmd " -i" }
            if {$g ne ""} { append cmd " --include=[sh_quote $g]" }
            append cmd " -e [sh_quote $pat] [expr {$p ne "" ? [sh_quote $p] : "."}]; fi"
            set r [run_bash_cmd $cmd 60]
            if {[dict get $r cancelled]} { return [make_tres "\[cancelled by user\]" 1 0 19 "cancelled" 1] }
            if {[dict get $r timed_out]} { return [make_tres "grep timed out" 1] }
            if {[dict get $r exit] >= 2} {
                set tr [string trim [dict get $r out]]
                return [make_tres [expr {$tr ne "" ? $tr : "grep failed"}] 1]
            }
            lassign [truncate_output [dict get $r out]] body trunc orig
            return [make_tres $body 0 $trunc $orig]
        }
        read {
            set p [j_get_str $input_j path]
            if {$p eq ""} { return [make_tres "missing required parameter: path" 1] }
            lassign [::ta::read_file_bytes $p] ok rawbytes
            if {!$ok} { return [make_tres "cannot read file: $p" 1] }
            # NUL check in first 8192 bytes
            set checklen [expr {min([string length $rawbytes], 8192)}]
            if {[string first "\x00" [string range $rawbytes 0 [expr {$checklen - 1}]]] >= 0} {
                return [make_tres "binary file" 1]
            }
            set text [encoding convertfrom utf-8 $rawbytes]
            set off1 [j_get_int $input_j offset 1]
            if {$off1 < 1} { set off1 1 }
            set lim [j_get_int $input_j limit 0]
            set out ""
            set curline 1; set emitted 0; set pos 0; set n [string length $text]
            while {$pos < $n} {
                set nl [string first "\n" $text $pos]
                set endpos [expr {$nl >= 0 ? $nl + 1 : $n}]
                if {$curline >= $off1} {
                    if {$lim > 0 && $emitted >= $lim} { break }
                    append out [string range $text $pos [expr {$endpos - 1}]]
                    incr emitted
                }
                set pos $endpos
                incr curline
            }
            lassign [truncate_output $out] body trunc orig
            return [make_tres $body 0 $trunc $orig]
        }
        write {
            set p [j_get_str $input_j path]
            if {$p eq ""} { return [make_tres "missing required parameter: path" 1] }
            set cnode [j_get $input_j content]
            if {[j_type $cnode] ne "str"} { return [make_tres "missing required parameter: content" 1] }
            set content [j_val $cnode]
            set bytes [encoding convertto utf-8 $content]
            ensure_parent_dir $p
            if {![::ta::write_file_mode $p $bytes 0644]} {
                return [make_tres "failed to write file: $p" 1]
            }
            set nb [string length $bytes]
            set resp [json_encode [j_obj [dict create path [j_str $p] bytes_written [j_num $nb]]]]
            return [make_tres $resp 0 0 $nb]
        }
        read_history {
            if {[j_type [j_get $input_j expand_index]] eq "num"} {
                set ei [j_get_int $input_j expand_index -1]
                if {$ei < 0 || $ei >= [llength $::sess_entries]} {
                    return [make_tres "index out of range" 1]
                }
                set s [json_encode [lindex $::sess_entries $ei]]
                return [make_tres $s 0 0 [utf8_byte_len $s]]
            }
            set off [j_get_int $input_j offset 0]
            if {$off < 0} { set off 0 }
            set lim [j_get_int $input_j limit 20]
            if {$lim <= 0} { set lim 20 }
            set frole [j_get_str $input_j role]
            set ftool [j_get_str $input_j tool]
            set lines {}
            set matched 0
            set i 0
            foreach e $::sess_entries {
                if {($frole eq "" || [j_get_str $e role] eq $frole) &&
                    ($ftool eq "" || [j_get_str $e name] eq $ftool)} {
                    if {$matched >= $off && [llength $lines] < $lim} {
                        set hdr "\[$i\] [j_get_str $e type]"
                        if {[j_get_str $e role] ne ""} { append hdr "/[j_get_str $e role]" }
                        if {[j_get_str $e name] ne ""} { append hdr "([j_get_str $e name])" }
                        lappend lines "${hdr}: [truncate_chars [json_encode $e] 120 1]"
                    }
                    incr matched
                }
                incr i
            }
            set res [join $lines "\n"]
            return [make_tres $res 0 0 [utf8_byte_len $res]]
        }
        task_create {
            set title [j_get_str $input_j title]
            set inode [j_get $input_j items]
            if {$title eq "" || [j_type $inode] ne "arr"} {
                return [make_tres "missing required parameters: title, items" 1]
            }
            archive_current_tasks
            set ::active_tasks_exists 1
            set ::active_tasks_title $title
            set ::active_tasks_items {}
            set k 1
            foreach it [j_val $inode] {
                lappend ::active_tasks_items [dict create id "t$k" status "pending" text [j_val $it]]
                incr k
            }
            set md [render_task_md]
            return [make_tres $md 0 0 [utf8_byte_len $md]]
        }
        task_list {
            if {!$::active_tasks_exists} { return [make_tres "no active task list" 0] }
            set md [render_task_md [j_get_str $input_j status]]
            return [make_tres $md 0 0 [utf8_byte_len $md]]
        }
        task_update {
            if {!$::active_tasks_exists} { return [make_tres "no active task list" 1] }
            set id [j_get_str $input_j id]
            if {$id eq ""} { return [make_tres "missing required parameter: id" 1] }
            set st [j_get_str $input_j status]
            set txt [j_get_str $input_j text]
            set idx -1
            for {set i 0} {$i < [llength $::active_tasks_items]} {incr i} {
                if {[dict get [lindex $::active_tasks_items $i] id] eq $id} { set idx $i; break }
            }
            if {$idx < 0} { return [make_tres "unknown task id: $id" 1] }
            set item [lindex $::active_tasks_items $idx]
            if {$st ne ""} { dict set item status $st }
            if {$txt ne ""} { dict set item text $txt }
            lset ::active_tasks_items $idx $item
            set md [render_task_md]
            return [make_tres $md 0 0 [utf8_byte_len $md]]
        }
        default { return [make_tres "unknown tool: $name" 1] }
    }
}

# ── Transcript Replay on --resume ────────────────────────────────────────────
proc session_replay_transcript {} {
    array set tnames {}
    foreach e $::sess_entries {
        set typ [j_get_str $e type]
        if {$typ eq "message"} {
            set role [j_get_str $e role]
            set ag [j_get_str $e agent]
            set cnode [j_get $e content]
            if {[j_type $cnode] ne "arr"} { continue }
            if {$role eq "user" && $ag eq $::sess_agent} {
                set txt ""
                foreach b [j_val $cnode] {
                    if {[j_get_str $b type] eq "text"} { append txt [j_get_str $b text] }
                }
                set p [expr {$::use_color ? "\x1b\[1m>\x1b\[0m " : "> "}]
                out_str "${p}${txt}\n"
            } elseif {$role eq "assistant"} {
                set txt ""
                foreach b [j_val $cnode] {
                    if {[j_get_str $b type] eq "text"} { append txt [j_get_str $b text] }
                }
                if {$txt ne ""} {
                    print_agent_prefix [expr {$ag ne "" ? $ag : $::sess_agent}]
                    out_str "${txt}\n"
                }
            }
        } elseif {$typ eq "tool_use"} {
            set nm [j_get_str $e name]
            set tnames([j_get_str $e call_id]) $nm
            if {$nm ne "delegate"} {
                print_tool_call $nm [format_tool_arg_summary $nm [j_get $e input]]
            }
        } elseif {$typ eq "tool_result"} {
            set cid [j_get_str $e call_id]
            set nm [expr {[info exists tnames($cid)] ? $tnames($cid) : ""}]
            if {$nm ne "delegate"} {
                lassign [format_tool_result_summary $nm [j_get_str $e content] [j_get_bool $e is_error 0]] sum errs
                print_tool_result $sum $errs
            }
        }
    }
}
