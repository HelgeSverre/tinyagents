# tinyagent-tcl entrypoint: CLI parser, env config, lazy key validation, REPL

proc print_help {} {
    out_str "tinyagent-tcl \u2014 minimal AI coding agent (Tcl track)\n\n"
    out_str "Usage:\n  tinyagent-tcl \[options\]\n\n"
    out_str "Options:\n"
    out_str "  --agent <coder|planner|explorer>  Select session agent (default: coder)\n"
    out_str "  --resume <id|last>                Resume an existing session\n"
    out_str "  --prompt <text>                   Run one headless turn and exit\n"
    out_str "  --debug-prompt <text>             Send one non-streaming request and print raw JSON to stderr\n"
    out_str "  -h, --help                        Show this help message\n"
}

proc parse_cli {args_list} {
    set opts [dict create agent coder agent_explicit 0 has_resume 0 resume "" has_prompt 0 prompt "" has_debug 0 debug "" help 0]
    set i 0; set n [llength $args_list]
    while {$i < $n} {
        set a [lindex $args_list $i]
        switch -- $a {
            -h - --help { dict set opts help 1; incr i }
            --agent {
                if {$i + 1 >= $n} { err_str "error: missing value for --agent\n"; ::ta::exit 2 }
                set v [lindex $args_list [expr {$i + 1}]]
                if {$v ni {coder planner explorer}} { err_str "error: unknown agent: $v\n"; ::ta::exit 2 }
                dict set opts agent $v
                dict set opts agent_explicit 1
                incr i 2
            }
            --resume {
                if {$i + 1 >= $n} { err_str "error: missing value for --resume\n"; ::ta::exit 2 }
                dict set opts has_resume 1
                dict set opts resume [lindex $args_list [expr {$i + 1}]]
                incr i 2
            }
            --prompt {
                if {$i + 1 >= $n} { err_str "error: missing value for --prompt\n"; ::ta::exit 2 }
                dict set opts has_prompt 1
                dict set opts prompt [lindex $args_list [expr {$i + 1}]]
                incr i 2
            }
            --debug-prompt {
                if {$i + 1 >= $n} { err_str "error: missing value for --debug-prompt\n"; ::ta::exit 2 }
                dict set opts has_debug 1
                dict set opts debug [lindex $args_list [expr {$i + 1}]]
                incr i 2
            }
            default { err_str "error: unknown flag: $a\n"; ::ta::exit 2 }
        }
    }
    return $opts
}

proc default_model {prov agent} {
    if {$prov eq "anthropic"} {
        return [expr {$agent eq "explorer" ? "claude-haiku-5-5" : "claude-opus-5-5"}]
    }
    return "gpt-6-luna"
}

proc load_config {} {
    set gp [env_non_empty TINYAGENT_PROVIDER]
    if {$gp eq ""} { set gp "openai" }
    if {$gp ni {openai anthropic}} {
        err_str "error: unknown provider in TINYAGENT_PROVIDER: $gp\n"
        ::ta::exit 2
    }
    set gm [env_non_empty TINYAGENT_MODEL]
    set agents [dict create]
    foreach ag {coder planner explorer} {
        set up [string toupper $ag]
        set pk "TINYAGENT_${up}_PROVIDER"
        set p [env_non_empty $pk]
        if {$p eq ""} { set p $gp }
        if {$p ni {openai anthropic}} {
            err_str "error: unknown provider in ${pk}: $p\n"
            ::ta::exit 2
        }
        set mk "TINYAGENT_${up}_MODEL"
        set m [env_non_empty $mk]
        if {$m eq ""} { set m [expr {$gm ne "" ? $gm : [default_model $p $ag]}] }
        dict set agents $ag [dict create provider $p model $m]
    }
    set ob [env_non_empty OPENAI_BASE_URL]
    if {$ob eq ""} { set ob "https://api.openai.com/v1" }
    set ab [env_non_empty ANTHROPIC_BASE_URL]
    if {$ab eq ""} { set ab "https://api.anthropic.com" }
    global env
    set re [expr {[info exists env(OPENAI_REASONING_EFFORT)] ? $env(OPENAI_REASONING_EFFORT) : "none"}]
    return [dict create \
        agents $agents \
        openai_key [env_non_empty OPENAI_API_KEY] \
        anthropic_key [env_non_empty ANTHROPIC_API_KEY] \
        openai_base [strip_trailing_slash $ob] \
        anthropic_base [strip_trailing_slash $ab] \
        reasoning_effort $re \
        ctx_window [env_int TINYAGENT_CONTEXT_WINDOW 1000000] \
        idle_timeout_s [env_int TINYAGENT_IDLE_TIMEOUT_S 60]]
}

proc validate_keys {cfg} {
    set need_o 0; set need_a 0
    dict for {_ ac} [dict get $cfg agents] {
        if {[dict get $ac provider] eq "anthropic"} { set need_a 1 } else { set need_o 1 }
    }
    if {$need_o && [dict get $cfg openai_key] eq ""} { err_str "error: OPENAI_API_KEY is not set\n"; ::ta::exit 2 }
    if {$need_a && [dict get $cfg anthropic_key] eq ""} { err_str "error: ANTHROPIC_API_KEY is not set\n"; ::ta::exit 2 }
}

proc run_main {} {
    global argv
    term_init
    ::ta::install_signals
    set opts [parse_cli $argv]
    if {[dict get $opts help]} { print_help; ::ta::exit 0 }
    set cfg [load_config]
    set cwd [strip_trailing_slash [pwd]]

    if {[dict get $opts has_debug]} {
        validate_keys $cfg
        set ::sess_cwd $cwd
        lassign [detect_git_branch] ::sess_has_branch ::sess_branch
        set sys_prompt [prepare_system_prompt $cfg coder ""]
        lassign [provider_debug_prompt $cfg coder $sys_prompt [dict get $opts debug]] ok res
        if {!$ok} { err_str "error: $res\n"; ::ta::exit 1 }
        err_str $res
        if {[string index $res end] ne "\n"} { err_str "\n" }
        ::ta::exit 0
    }

    set active_agent [dict get $opts agent]
    if {[dict get $opts has_resume]} {
        if {![session_load [dict get $opts resume]]} {
            err_str "error: session not found: [dict get $opts resume]\n"; ::ta::exit 2
        }
        if {[dict get $opts agent_explicit] && [dict get $opts agent] ne $::sess_agent} {
            err_str "error: --agent [dict get $opts agent] conflicts with resumed session agent $::sess_agent\n"; ::ta::exit 2
        }
        set active_agent $::sess_agent
        if {$::sess_cwd ne ""} {
            if {[file isdirectory $::sess_cwd]} {
                cd $::sess_cwd
            } else {
                err_str "warning: session directory no longer exists: $::sess_cwd\n"
            }
        }
    } else {
        lassign [detect_git_branch] has_br br
        set mod [dict get [dict get [dict get $cfg agents] $active_agent] model]
        session_init_new $cwd $br $has_br $active_agent $mod
    }

    if {[dict get $opts has_prompt]} {
        validate_keys $cfg
        session_append [dict create type [j_str "message"] role [j_str "user"] agent [j_str $active_agent] \
            content [j_arr [list [j_obj [dict create type [j_str "text"] text [j_str [dict get $opts prompt]]]]]]]
        ::ta::sigint_clear
        set res [run_agent_loop $cfg $active_agent 0]
        err_str "session: $::sess_path\n"
        ::ta::exit [expr {[dict get $res status] eq "ok" ? 0 : 1}]
    }

    # Interactive REPL
    if {[dict get $opts has_resume]} { session_replay_transcript }
    set used [session_last_used_tokens $active_agent]
    set model [dict get [dict get [dict get $cfg agents] $active_agent] model]
    set status_line [format_status_line $::sess_cwd $active_agent $model $used [dict get $cfg ctx_window]]
    print_status_line $status_line
    set keys_ok 0

    while {1} {
        lassign [prompt_read_line $status_line] ok line
        if {!$ok} { ::ta::exit 0 }
        set trimmed [trim_spaces $line]
        if {$trimmed eq ""} { continue }
        if {[string index $trimmed 0] eq "/"} {
            switch -- $trimmed {
                /help { out_str "/help\n/exit\n/quit\n" }
                /exit - /quit { ::ta::exit 0 }
                default { out_str "unknown command: $trimmed  (try /help)\n" }
            }
            continue
        }
        hist_add $trimmed
        if {!$keys_ok} { validate_keys $cfg; set keys_ok 1 }
        ::ta::term_cooked_turn
        ::ta::sigint_clear
        session_append [dict create type [j_str "message"] role [j_str "user"] agent [j_str $active_agent] \
            content [j_arr [list [j_obj [dict create type [j_str "text"] text [j_str $trimmed]]]]]]
        set res [run_agent_loop $cfg $active_agent 0]
        ::ta::term_restore
        if {[dict get $res status] ne "cancelled"} {
            set used [session_last_used_tokens $active_agent]
        }
        set status_line [format_status_line $::sess_cwd $active_agent $model $used [dict get $cfg ctx_window]]
        print_status_line $status_line
    }
}

run_main
