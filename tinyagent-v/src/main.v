module main

import os

struct CliOpts {
mut:
	agent          string = 'coder'
	agent_explicit bool
	has_resume     bool
	resume_spec    string
	has_prompt     bool
	prompt_text    string
	has_debug      bool
	debug_text     string
	help           bool
}

@[noreturn]
fn exit_with(code int) {
	C.ta_term_restore()
	exit(code)
}

fn print_help() {
	out_str('tinyagent-v — minimal AI coding agent (V track)\n\n')
	out_str('Usage:\n  tinyagent-v [options]\n\n')
	out_str('Options:\n')
	out_str('  --agent <coder|planner|explorer>  Select session agent (default: coder)\n')
	out_str('  --resume <id|last>                Resume an existing session\n')
	out_str('  --prompt <text>                   Run one headless turn and exit\n')
	out_str('  --debug-prompt <text>             Send one non-streaming request and print raw JSON to stderr\n')
	out_str('  -h, --help                        Show this help message\n')
}

fn parse_cli(args []string) CliOpts {
	mut opts := CliOpts{}
	mut i := 1
	for i < args.len {
		a := args[i]
		match a {
			'-h', '--help' {
				opts.help = true
				i++
			}
			'--agent' {
				if i + 1 >= args.len {
					err_str('error: missing value for --agent\n')
					exit_with(2)
				}
				v := args[i + 1]
				if v !in ['coder', 'planner', 'explorer'] {
					err_str('error: unknown agent: ${v}\n')
					exit_with(2)
				}
				opts.agent = v
				opts.agent_explicit = true
				i += 2
			}
			'--resume' {
				if i + 1 >= args.len {
					err_str('error: missing value for --resume\n')
					exit_with(2)
				}
				opts.has_resume = true
				opts.resume_spec = args[i + 1]
				i += 2
			}
			'--prompt' {
				if i + 1 >= args.len {
					err_str('error: missing value for --prompt\n')
					exit_with(2)
				}
				opts.has_prompt = true
				opts.prompt_text = args[i + 1]
				i += 2
			}
			'--debug-prompt' {
				if i + 1 >= args.len {
					err_str('error: missing value for --debug-prompt\n')
					exit_with(2)
				}
				opts.has_debug = true
				opts.debug_text = args[i + 1]
				i += 2
			}
			else {
				err_str('error: unknown flag: ${a}\n')
				exit_with(2)
			}
		}
	}
	return opts
}

fn default_model(prov string, agent string) string {
	if prov == 'anthropic' {
		return if agent == 'explorer' { 'claude-haiku-5-5' } else { 'claude-opus-5-5' }
	}
	return 'gpt-6-luna'
}

fn load_config() AppConfig {
	mut gp := env_non_empty('TINYAGENT_PROVIDER')
	if gp.len == 0 {
		gp = 'openai'
	}
	if gp !in ['openai', 'anthropic'] {
		err_str('error: unknown provider in TINYAGENT_PROVIDER: ${gp}\n')
		exit_with(2)
	}
	gm := env_non_empty('TINYAGENT_MODEL')
	mut agents := map[string]AgentCfg{}
	for ag in ['coder', 'planner', 'explorer'] {
		up := ag.to_upper()
		pk := 'TINYAGENT_${up}_PROVIDER'
		mut p := env_non_empty(pk)
		if p.len == 0 {
			p = gp
		}
		if p !in ['openai', 'anthropic'] {
			err_str('error: unknown provider in ${pk}: ${p}\n')
			exit_with(2)
		}
		mk := 'TINYAGENT_${up}_MODEL'
		mut m := env_non_empty(mk)
		if m.len == 0 {
			m = if gm.len > 0 { gm } else { default_model(p, ag) }
		}
		agents[ag] = AgentCfg{
			provider: p
			model: m
		}
	}
	mut ob := env_non_empty('OPENAI_BASE_URL')
	if ob.len == 0 {
		ob = 'https://api.openai.com/v1'
	}
	mut ab := env_non_empty('ANTHROPIC_BASE_URL')
	if ab.len == 0 {
		ab = 'https://api.anthropic.com'
	}
	env_map := os.environ()
	re := if 'OPENAI_REASONING_EFFORT' in env_map {
		env_map['OPENAI_REASONING_EFFORT']
	} else {
		'none'
	}
	return AppConfig{
		agents: agents
		openai_key: env_non_empty('OPENAI_API_KEY')
		anthropic_key: env_non_empty('ANTHROPIC_API_KEY')
		openai_base: strip_trailing_slash(ob)
		anthropic_base: strip_trailing_slash(ab)
		reasoning_effort: re
		ctx_window: env_int('TINYAGENT_CONTEXT_WINDOW', 1_000_000)
		idle_timeout_s: int(env_int('TINYAGENT_IDLE_TIMEOUT_S', 60))
	}
}

fn validate_keys(cfg &AppConfig) {
	mut need_o := false
	mut need_a := false
	for _, ac in cfg.agents {
		if ac.provider == 'anthropic' {
			need_a = true
		} else {
			need_o = true
		}
	}
	if need_o && cfg.openai_key.len == 0 {
		err_str('error: OPENAI_API_KEY is not set\n')
		exit_with(2)
	}
	if need_a && cfg.anthropic_key.len == 0 {
		err_str('error: ANTHROPIC_API_KEY is not set\n')
		exit_with(2)
	}
}

fn main() {
	mut term := TermState{}
	term.init()
	C.ta_install_signals()
	opts := parse_cli(os.args)
	if opts.help {
		print_help()
		exit_with(0)
	}
	cfg := load_config()
	cwd := strip_trailing_slash(os.getwd())
	mut sess := SessionState{}
	mut tasks := TaskStore{}

	if opts.has_debug {
		validate_keys(&cfg)
		br, has_br := detect_git_branch()
		sess.cwd = cwd
		sess.branch = br
		sess.has_branch = has_br
		sys_prompt := prepare_system_prompt(&cfg, 'coder', &sess, &tasks, '')
		ok, res := provider_debug_prompt(&cfg, 'coder', sys_prompt, opts.debug_text)
		if !ok {
			err_str('error: ${res}\n')
			exit_with(1)
		}
		err_str(res)
		if !res.ends_with('\n') {
			err_str('\n')
		}
		exit_with(0)
	}

	mut active_agent := opts.agent
	if opts.has_resume {
		if !sess.load(opts.resume_spec) {
			err_str('error: session not found: ${opts.resume_spec}\n')
			exit_with(2)
		}
		if opts.agent_explicit && opts.agent != sess.agent {
			err_str('error: --agent ${opts.agent} conflicts with resumed session agent ${sess.agent}\n')
			exit_with(2)
		}
		active_agent = sess.agent
		if sess.cwd.len > 0 {
			if os.is_dir(sess.cwd) {
				os.chdir(sess.cwd) or {}
			} else {
				err_str('warning: session directory no longer exists: ${sess.cwd}\n')
			}
		}
	} else {
		br, has_br := detect_git_branch()
		sess.init_new(cwd, br, has_br, active_agent, cfg.agents[active_agent].model)
	}

	if opts.has_prompt {
		validate_keys(&cfg)
		log_user_msg(mut sess, active_agent, opts.prompt_text)
		C.ta_sigint_clear()
		res := run_agent_loop(&cfg, active_agent, false, mut sess, mut tasks, &term)
		err_str('session: ${sess.path}\n')
		exit_with(if res.status == 'ok' { 0 } else { 1 })
	}

	// Interactive REPL
	if opts.has_resume {
		replay_transcript(&sess, &term)
	}
	mut used := sess.last_used_tokens(active_agent)
	model := cfg.agents[active_agent].model
	mut status_line := format_status_line(sess.cwd, active_agent, model, used, cfg.ctx_window)
	term.print_status_line(status_line)
	mut keys_ok := false

	for {
		line := term.prompt_read_line(status_line) or { exit_with(0) }
		trimmed := trim_spaces(line)
		if trimmed.len == 0 {
			continue
		}
		if trimmed.starts_with('/') {
			match trimmed {
				'/help' { out_str('/help\n/exit\n/quit\n') }
				'/exit', '/quit' { exit_with(0) }
				else { out_str('unknown command: ${trimmed}  (try /help)\n') }
			}
			continue
		}
		term.hist_add(trimmed)
		if !keys_ok {
			validate_keys(&cfg)
			keys_ok = true
		}
		C.ta_term_cooked_turn()
		C.ta_sigint_clear()
		log_user_msg(mut sess, active_agent, trimmed)
		res := run_agent_loop(&cfg, active_agent, false, mut sess, mut tasks, &term)
		C.ta_term_restore()
		if res.status != 'cancelled' {
			used = sess.last_used_tokens(active_agent)
		}
		status_line = format_status_line(sess.cwd, active_agent, model, used, cfg.ctx_window)
		term.print_status_line(status_line)
	}
}
