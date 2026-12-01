package main

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"strings"
	"syscall"
)

const usageText = `Usage: tinyagent-go [options]

Options:
  --agent <explorer|planner|coder>  Agent for this session (default: coder)
  --resume <id|last>                Resume an existing session
  --prompt <text>                   Run a single headless turn and exit
  --debug-prompt <text>             Send one non-streaming request and print raw JSON to stderr
  -h, --help                        Show this help
`

type cliOpts struct {
	agent       AgentKind
	agentSet    bool
	resume      string
	prompt      string
	promptSet   bool
	debugPrompt string
	debugSet    bool
	help        bool
}

func parseCLI(args []string) (cliOpts, error) {
	opts := cliOpts{agent: AgentCoder}
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch a {
		case "-h", "--help":
			opts.help = true
		case "--agent":
			if i+1 >= len(args) {
				return opts, fmt.Errorf("--agent requires a value")
			}
			i++
			if !ValidAgent(args[i]) {
				return opts, fmt.Errorf("unknown agent %q (expected explorer, planner, or coder)", args[i])
			}
			opts.agent = AgentKind(args[i])
			opts.agentSet = true
		case "--resume":
			if i+1 >= len(args) {
				return opts, fmt.Errorf("--resume requires a session id or 'last'")
			}
			i++
			opts.resume = args[i]
		case "--prompt":
			if i+1 >= len(args) {
				return opts, fmt.Errorf("--prompt requires text")
			}
			i++
			opts.prompt = args[i]
			opts.promptSet = true
		case "--debug-prompt":
			if i+1 >= len(args) {
				return opts, fmt.Errorf("--debug-prompt requires text")
			}
			i++
			opts.debugPrompt = args[i]
			opts.debugSet = true
		default:
			if strings.HasPrefix(a, "--agent=") {
				val := strings.TrimPrefix(a, "--agent=")
				if !ValidAgent(val) {
					return opts, fmt.Errorf("unknown agent %q (expected explorer, planner, or coder)", val)
				}
				opts.agent = AgentKind(val)
				opts.agentSet = true
			} else if strings.HasPrefix(a, "--resume=") {
				opts.resume = strings.TrimPrefix(a, "--resume=")
			} else if strings.HasPrefix(a, "--prompt=") {
				opts.prompt = strings.TrimPrefix(a, "--prompt=")
				opts.promptSet = true
			} else if strings.HasPrefix(a, "--debug-prompt=") {
				opts.debugPrompt = strings.TrimPrefix(a, "--debug-prompt=")
				opts.debugSet = true
			} else {
				return opts, fmt.Errorf("unknown flag: %s", a)
			}
		}
	}
	return opts, nil
}

func detectGitBranch(dir string) *string {
	cmd := exec.Command("git", "rev-parse", "--abbrev-ref", "HEAD")
	cmd.Dir = dir
	cmd.Stdin = nil
	out, err := cmd.Output()
	if err != nil {
		return nil
	}
	b := strings.TrimSpace(string(out))
	if b == "" {
		return nil
	}
	return &b
}

func main() {
	os.Exit(run(os.Args[1:]))
}

func run(args []string) int {
	opts, err := parseCLI(args)
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %s\n", err)
		return 2
	}
	if opts.help {
		fmt.Print(usageText)
		return 0
	}

	cfg, err := LoadConfig()
	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %s\n", err)
		return 2
	}

	cwd, err := os.Getwd()
	if err != nil {
		cwd = "."
	}

	// --debug-prompt mode
	if opts.debugSet {
		if err := cfg.ValidateKeyForAgent(AgentCoder); err != nil {
			fmt.Fprintf(os.Stderr, "error: %s\n", err)
			return 2
		}
		ep := cfg.Agents[AgentCoder]
		branch := detectGitBranch(cwd)
		dummySess := &Session{ID: "debug", Cwd: cwd, GitBranch: branch, Agent: AgentCoder, Model: ep.Model}
		reg := BuildToolRegistry(dummySess)
		tools := ToolsForAgent(AgentCoder, reg)
		sysPrompt := RenderPrompt(AgentCoder, ep.Model, cwd, branch, tools, "none", "History: entries 0..0 are all in context.")
		data, err := DebugPrompt(context.Background(), cfg, ep, sysPrompt, opts.debugPrompt, tools)
		if len(data) > 0 {
			fmt.Fprintln(os.Stderr, string(data))
		}
		if err != nil {
			if len(data) == 0 {
				fmt.Fprintf(os.Stderr, "error: %s\n", err)
			}
			return 1
		}
		return 0
	}

	// Load or create session
	var sess *Session
	var activeAgent AgentKind
	resumed := false

	if opts.resume != "" {
		s, err := LoadSession(opts.resume)
		if err != nil {
			fmt.Fprintf(os.Stderr, "error: %s\n", err)
			return 2
		}
		if opts.agentSet && opts.agent != s.Agent {
			fmt.Fprintf(os.Stderr, "error: cannot use --agent %s with --resume (session agent is %s)\n", opts.agent, s.Agent)
			return 2
		}
		sess = s
		activeAgent = s.Agent
		resumed = true
		if s.Cwd != "" {
			if err := os.Chdir(s.Cwd); err == nil {
				cwd = s.Cwd
			} else {
				fmt.Fprintf(os.Stderr, "warning: could not chdir to %s: %s\n", s.Cwd, err)
			}
		}
	} else {
		activeAgent = opts.agent
		ep := cfg.Agents[activeAgent]
		branch := detectGitBranch(cwd)
		sess = NewSession(cwd, branch, activeAgent, ep.Model)
	}

	reg := BuildToolRegistry(sess)

	// --prompt headless mode
	if opts.promptSet {
		if err := cfg.ValidateKeys(); err != nil {
			fmt.Fprintf(os.Stderr, "error: %s\n", err)
			return 2
		}
		rend := NewRenderer(os.Stdout, IsTTY(uintptr(syscall.Stdout)))
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()

		sigCh := make(chan os.Signal, 1)
		signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
		go func() {
			<-sigCh
			cancel()
		}()

		stopReason, err := RunUserTurn(ctx, cfg, sess, reg, rend, activeAgent, opts.prompt)
		signal.Stop(sigCh)
		if sess.persisted {
			fmt.Fprintf(os.Stderr, "session: %s\n", sess.Path)
		}
		if err != nil || stopReason != "end_turn" {
			return 1
		}
		return 0
	}

	// Interactive REPL mode
	stdinTTY := IsTTY(uintptr(syscall.Stdin))
	stdoutTTY := IsTTY(uintptr(syscall.Stdout))
	interactiveTTY := stdinTTY && stdoutTTY

	rend := NewRenderer(os.Stdout, stdoutTTY)
	ep := cfg.Agents[activeAgent]

	var termState *TermState
	if interactiveTTY {
		ts, err := NewTermState()
		if err == nil {
			termState = ts
			defer termState.Restore()
		}
		// Restore terminal on SIGTERM/SIGHUP
		termSig := make(chan os.Signal, 1)
		signal.Notify(termSig, syscall.SIGTERM, syscall.SIGHUP)
		go func() {
			<-termSig
			if termState != nil {
				termState.Restore()
			}
			os.Exit(1)
		}()
	} else {
		// Piped stdin: SIGINT at idle read exits 0
		sigCh := make(chan os.Signal, 1)
		signal.Notify(sigCh, syscall.SIGINT)
		go func() {
			<-sigCh
			os.Exit(0)
		}()
	}

	// First line is always the status line
	used := sess.LastUsedTokens(activeAgent)
	rend.PrintStatus(cwd, activeAgent, ep.Model, used, cfg.ContextWindow)
	if resumed {
		rend.ReplaySession(sess)
	}

	var editor *LineEditor
	var plainReader *bufio.Reader
	if interactiveTTY {
		editor = NewLineEditor(rend)
		if termState != nil {
			_ = termState.EnterRaw()
		}
	} else {
		plainReader = bufio.NewReader(os.Stdin)
	}

	keysValidated := false

	for {
		var line string
		var readErr error

		if interactiveTTY {
			line, readErr = editor.ReadLine(func() string {
				return rend.StatusLine(cwd, activeAgent, ep.Model, used, cfg.ContextWindow)
			})
			if readErr != nil {
				if termState != nil {
					termState.Restore()
				}
				return 0
			}
		} else {
			raw, err := plainReader.ReadString('\n')
			if err != nil && len(raw) == 0 {
				if err == io.EOF {
					return 0
				}
				return 1
			}
			line = strings.Trim(strings.TrimRight(raw, "\r\n"), " ")
		}

		if line == "" {
			continue
		}

		if strings.HasPrefix(line, "/") {
			switch line {
			case "/help":
				fmt.Fprintln(os.Stdout, "/help")
				fmt.Fprintln(os.Stdout, "/exit")
				fmt.Fprintln(os.Stdout, "/quit")
			case "/exit", "/quit":
				if termState != nil {
					termState.Restore()
				}
				return 0
			default:
				fmt.Fprintf(os.Stdout, "unknown command: %s  (try /help)\n", line)
			}
			continue
		}

		if !keysValidated {
			if err := cfg.ValidateKeys(); err != nil {
				if termState != nil {
					termState.Restore()
				}
				fmt.Fprintf(os.Stderr, "error: %s\n", err)
				return 2
			}
			keysValidated = true
		}

		if interactiveTTY && termState != nil {
			_ = termState.EnterCookedNoEchoCtl()
		}

		turnCtx, turnCancel := context.WithCancel(context.Background())
		intCh := make(chan os.Signal, 1)
		signal.Notify(intCh, syscall.SIGINT)
		doneTurn := make(chan struct{})
		go func() {
			select {
			case <-intCh:
				turnCancel()
			case <-doneTurn:
			}
		}()

		_, _ = RunUserTurn(turnCtx, cfg, sess, reg, rend, activeAgent, line)

		close(doneTurn)
		signal.Stop(intCh)
		turnCancel()

		used = sess.LastUsedTokens(activeAgent)
		rend.PrintStatus(cwd, activeAgent, ep.Model, used, cfg.ContextWindow)

		if interactiveTTY && termState != nil {
			_ = termState.EnterRaw()
		}
	}
}
