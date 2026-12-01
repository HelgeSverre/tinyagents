# Compile-time embedded prompts + {{key}} template renderer using Tcl string map

proc render_system_prompt {agent vars_dict} {
    set tmpl ""
    if {[info exists ::ta::embedded_prompts($agent)]} {
        set tmpl $::ta::embedded_prompts($agent)
    }
    set mapping {}
    dict for {k v} $vars_dict {
        lappend mapping "{{$k}}" $v "{{ $k }}" $v
    }
    return [string map $mapping $tmpl]
}
