package tinyagent

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

@(private="file")
sigint_handler :: proc "c" (sig: posix.Signal) {
	g_interrupted = true
	if g_active_child_pg > 0 {
		posix.kill(-g_active_child_pg, .SIGTERM)
	}
}

@(private="file")
sigterm_handler :: proc "c" (sig: posix.Signal) {
	context = runtime.default_context()
	term_restore_exact()
	posix._exit(c.int(128) + c.int(sig))
}

@(private="file")
install_signals :: proc() {
	// Check if SIGINT was inherited as ignored when stdin is a TTY
	old_act: posix.sigaction_t
	if posix.sigaction(.SIGINT, nil, &old_act) == .OK {
		if rawptr(old_act.sa_handler) == posix.SIG_IGN && g_stdin_tty {
			write_stderr("warning: SIGINT is ignored in this process; Ctrl-C will not interrupt turns\n")
		}
	}

	// Install SIGINT handler WITHOUT SA_RESTART so blocking poll()/read() returns EINTR
	sa_int: posix.sigaction_t
	sa_int.sa_handler = sigint_handler
	posix.sigemptyset(&sa_int.sa_mask)
	sa_int.sa_flags = {}
	posix.sigaction(.SIGINT, &sa_int, nil)

	// Restore terminal on SIGTERM / SIGHUP
	sa_term: posix.sigaction_t
	sa_term.sa_handler = sigterm_handler
	posix.sigemptyset(&sa_term.sa_mask)
	sa_term.sa_flags = {}
	posix.sigaction(.SIGTERM, &sa_term, nil)
	posix.sigaction(.SIGHUP, &sa_term, nil)
}

@(private="file")
detect_git_branch :: proc(allocator := context.allocator) -> (branch: string, ok: bool) {
	argv := [?]cstring{"git", "rev-parse", "--abbrev-ref", "HEAD", nil}
	sr := run_subproc_merged(argv[:], 5, context.temp_allocator)
	if sr.spawn_error || sr.timed_out || sr.exit_code != 0 {
		return "", false
	}
	s := strings.trim_space(string(sr.output))
	if len(s) == 0 {
		return "", false
	}
	return strings.clone(s, allocator), true
}

@(private="file")
load_config :: proc() -> (cfg: Config, err_msg: string, ok: bool) {
	global_prov := Provider_Kind.OpenAI
	if gp, has := env_non_empty("TINYAGENT_PROVIDER", context.temp_allocator); has {
		p, pok := parse_provider_kind(gp)
		if !pok {
			return {}, fmt.aprintf("unknown provider in TINYAGENT_PROVIDER: %s", gp), false
		}
		global_prov = p
	}
	global_model, _ := env_non_empty("TINYAGENT_MODEL", context.temp_allocator)

	for kind in Agent_Kind {
		upper := agent_env_upper(kind)
		prov := global_prov
		prov_var := fmt.tprintf("TINYAGENT_%s_PROVIDER", upper)
		if ap, has := env_non_empty(prov_var, context.temp_allocator); has {
			p, pok := parse_provider_kind(ap)
			if !pok {
				return {}, fmt.aprintf("unknown provider in %s: %s", prov_var, ap), false
			}
			prov = p
		}

		model_var := fmt.tprintf("TINYAGENT_%s_MODEL", upper)
		model := ""
		if am, has := env_non_empty(model_var, context.temp_allocator); has {
			model = strings.clone(am)
		} else if len(global_model) > 0 {
			model = strings.clone(global_model)
		} else {
			model = default_model(prov, kind)
		}

		cfg.agents[kind] = Agent_Config{provider = prov, model = model}
	}

	cfg.openai_api_key, _    = env_non_empty("OPENAI_API_KEY")
	cfg.anthropic_api_key, _ = env_non_empty("ANTHROPIC_API_KEY")

	if bu, has := env_non_empty("OPENAI_BASE_URL", context.temp_allocator); has {
		cfg.openai_base_url = strings.clone(strings.trim_suffix(bu, "/"))
	} else {
		cfg.openai_base_url = "https://api.openai.com/v1"
	}
	if bu, has := env_non_empty("ANTHROPIC_BASE_URL", context.temp_allocator); has {
		cfg.anthropic_base_url = strings.clone(strings.trim_suffix(bu, "/"))
	} else {
		cfg.anthropic_base_url = "https://api.anthropic.com"
	}

	// OPENAI_REASONING_EFFORT: unset -> "none"; empty string "" -> omit field
	if re, has := os.lookup_env("OPENAI_REASONING_EFFORT", context.temp_allocator); has {
		cfg.reasoning_effort = strings.clone(re)
	} else {
		cfg.reasoning_effort = "none"
	}

	cfg.context_window = parse_env_int("TINYAGENT_CONTEXT_WINDOW", 1_000_000)
	cfg.idle_timeout_s = parse_env_int("TINYAGENT_IDLE_TIMEOUT", 120)

	return cfg, "", true
}

@(private="file")
validate_required_keys :: proc(cfg: ^Config) -> (err_msg: string, ok: bool) {
	need_openai := false
	need_anthropic := false
	for kind in Agent_Kind {
		switch cfg.agents[kind].provider {
		case .OpenAI:    need_openai = true
		case .Anthropic: need_anthropic = true
		}
	}
	if need_openai && len(cfg.openai_api_key) == 0 {
		return "missing API key: OPENAI_API_KEY is not set", false
	}
	if need_anthropic && len(cfg.anthropic_api_key) == 0 {
		return "missing API key: ANTHROPIC_API_KEY is not set", false
	}
	return "", true
}

@(private="file")
print_help :: proc() {
	write_stdout(
		"tinyagent-odin — minimal AI coding agent (Odin track)\n\n" +
		"Usage:\n" +
		"  tinyagent-odin [options]\n\n" +
		"Options:\n" +
		"  --agent <coder|planner|explorer>  Select session agent (default: coder)\n" +
		"  --resume <id|last>                Resume an existing session\n" +
		"  --prompt <text>                   Run one headless turn and exit\n" +
		"  --debug-prompt <text>             Send one non-streaming request and print raw JSON to stderr\n" +
		"  -h, --help                        Show this help message\n",
	)
}

CLI_Options :: struct {
	agent:             Agent_Kind,
	agent_explicit:    bool,
	resume_spec:       string,
	has_resume:        bool,
	prompt_text:       string,
	has_prompt:        bool,
	debug_prompt_text: string,
	has_debug_prompt:  bool,
	show_help:         bool,
}

@(private="file")
parse_cli :: proc() -> (opts: CLI_Options, err_msg: string, ok: bool) {
	opts.agent = .Coder
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch a {
		case "-h", "--help":
			opts.show_help = true
		case "--agent":
			if i + 1 >= len(args) {
				return {}, "missing value for --agent", false
			}
			i += 1
			ak, valid := parse_agent_kind(args[i])
			if !valid {
				return {}, fmt.aprintf("unknown agent: %s (expected coder, planner, or explorer)", args[i]), false
			}
			opts.agent = ak
			opts.agent_explicit = true
		case "--resume":
			if i + 1 >= len(args) {
				return {}, "missing value for --resume", false
			}
			i += 1
			opts.resume_spec = args[i]
			opts.has_resume = true
		case "--prompt":
			if i + 1 >= len(args) {
				return {}, "missing value for --prompt", false
			}
			i += 1
			opts.prompt_text = args[i]
			opts.has_prompt = true
		case "--debug-prompt":
			if i + 1 >= len(args) {
				return {}, "missing value for --debug-prompt", false
			}
			i += 1
			opts.debug_prompt_text = args[i]
			opts.has_debug_prompt = true
		case:
			return {}, fmt.aprintf("unknown flag: %s", a), false
		}
	}
	return opts, "", true
}

main :: proc() {
	init_terminal_caps()
	defer term_restore_exact()

	opts, cli_err, cli_ok := parse_cli()
	if !cli_ok {
		write_stderr(fmt.tprintf("error: %s\n", cli_err))
		os.exit(2)
	}
	if opts.show_help {
		print_help()
		os.exit(0)
	}

	cfg, cfg_err, cfg_ok := load_config()
	if !cfg_ok {
		write_stderr(fmt.tprintf("error: %s\n", cfg_err))
		os.exit(2)
	}

	install_signals()

	cwd, cwd_err := os.get_working_directory(context.allocator)
	if cwd_err != nil {
		cwd = "/"
	}

	// ── --debug-prompt mode ──────────────────────────────────────────────────
	if opts.has_debug_prompt {
		if kerr, kok := validate_required_keys(&cfg); !kok {
			write_stderr(fmt.tprintf("error: %s\n", kerr))
			os.exit(2)
		}
		branch, has_branch := detect_git_branch(context.temp_allocator)
		acfg := cfg.agents[.Coder]
		tools := tools_for_agent(.Coder, context.temp_allocator)
		sys_prompt := render_system_prompt(.Coder, acfg.model, cwd, branch, has_branch, "none", "", context.temp_allocator)
		raw_json, derr, dok := provider_debug_prompt(&cfg, .Coder, sys_prompt, opts.debug_prompt_text, tools)
		if !dok {
			write_stderr(fmt.tprintf("error: %s\n", derr))
			os.exit(1)
		}
		write_stderr(raw_json)
		if len(raw_json) == 0 || raw_json[len(raw_json) - 1] != '\n' {
			write_stderr("\n")
		}
		os.exit(0)
	}

	// ── Load or initialize session ───────────────────────────────────────────
	sess: Session
	active_agent := opts.agent

	if opts.has_resume {
		loaded, lerr, lok := session_load(opts.resume_spec)
		if !lok {
			write_stderr(fmt.tprintf("error: %s\n", lerr))
			os.exit(2)
		}
		if opts.agent_explicit && opts.agent != loaded.root_agent {
			write_stderr(fmt.tprintf(
				"error: --agent %s conflicts with resumed session agent %s\n",
				agent_name(opts.agent), agent_name(loaded.root_agent),
			))
			os.exit(2)
		}
		sess = loaded
		active_agent = sess.root_agent
		if len(sess.cwd) > 0 {
			if os.is_dir(sess.cwd) {
				os.change_directory(sess.cwd)
				cwd = sess.cwd
			} else {
				write_stderr(fmt.tprintf("warning: session directory no longer exists: %s\n", sess.cwd))
				sess.cwd = cwd
			}
		} else {
			sess.cwd = cwd
		}
	} else {
		branch, has_branch := detect_git_branch()
		sess = session_new(cwd, branch, has_branch, active_agent, cfg.agents[active_agent].model)
	}

	// ── --prompt headless mode ───────────────────────────────────────────────
	if opts.has_prompt {
		if kerr, kok := validate_required_keys(&cfg); !kok {
			write_stderr(fmt.tprintf("error: %s\n", kerr))
			os.exit(2)
		}

		ublks := make([dynamic]Content_Block)
		append(&ublks, Content_Text{text = strings.clone(opts.prompt_text)})
		session_append_entry(&sess, Log_Entry{
			kind    = .Message,
			role    = "user",
			agent   = agent_name(active_agent),
			content = ublks,
		})

		g_interrupted = false
		res := run_agent_loop(&cfg, &sess, active_agent, false)
		write_stderr(fmt.tprintf("session: %s\n", sess.path))

		if res.status == .End_Turn {
			os.exit(0)
		}
		os.exit(1)
	}

	// ── Interactive REPL mode ────────────────────────────────────────────────
	model_name := cfg.agents[active_agent].model
	used_tokens := session_last_used_tokens(&sess, active_agent)
	status_line := format_status_line(cwd, active_agent, model_name, used_tokens, cfg.context_window)
	print_status_line(status_line)

	if opts.has_resume {
		session_replay_transcript(&sess)
	}

	editor := Line_Editor{history = make([dynamic]string)}
	keys_checked := false

	for {
		free_all(context.temp_allocator)
		g_interrupted = false

		line, eres := editor_read_line(&editor, status_line)
		if eres == .EOF {
			term_restore_exact()
			os.exit(0)
		}

		trimmed := strings.trim_space(line)
		if len(trimmed) == 0 {
			continue
		}

		editor_add_history(&editor, trimmed)

		// Interactive commands (never reach the model, never print status line)
		if strings.has_prefix(trimmed, "/") {
			switch trimmed {
			case "/help":
				write_stdout("/help\n/exit\n/quit\n")
			case "/exit", "/quit":
				term_restore_exact()
				os.exit(0)
			case:
				write_stdout(fmt.tprintf("unknown command: %s  (try /help)\n", trimmed))
			}
			continue
		}

		// Validate required API keys lazily on first submit before writing session file
		if !keys_checked {
			if kerr, kok := validate_required_keys(&cfg); !kok {
				term_restore_exact()
				write_stderr(fmt.tprintf("error: %s\n", kerr))
				os.exit(2)
			}
			keys_checked = true
		}

		// Restore cooked mode (with ECHOCTL cleared) before running turn so SIGINT works cleanly
		term_enter_cooked_turn()

		ublks := make([dynamic]Content_Block)
		append(&ublks, Content_Text{text = strings.clone(trimmed)})
		session_append_entry(&sess, Log_Entry{
			kind    = .Message,
			role    = "user",
			agent   = agent_name(active_agent),
			content = ublks,
		})

		g_interrupted = false
		res := run_agent_loop(&cfg, &sess, active_agent, false)
		if res.status != .Cancelled {
			used_tokens = session_last_used_tokens(&sess, active_agent)
		}
		status_line = format_status_line(cwd, active_agent, model_name, used_tokens, cfg.context_window)
		print_status_line(status_line)
	}
}
