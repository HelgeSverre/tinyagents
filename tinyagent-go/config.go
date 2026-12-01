package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

type AgentKind string

const (
	AgentExplorer AgentKind = "explorer"
	AgentPlanner  AgentKind = "planner"
	AgentCoder    AgentKind = "coder"
)

func ValidAgent(s string) bool {
	switch AgentKind(s) {
	case AgentExplorer, AgentPlanner, AgentCoder:
		return true
	}
	return false
}

type ProviderKind string

const (
	ProviderOpenAI    ProviderKind = "openai"
	ProviderAnthropic ProviderKind = "anthropic"
)

type AgentEndpoint struct {
	Provider ProviderKind
	Model    string
}

type Config struct {
	Agents          map[AgentKind]AgentEndpoint
	OpenAIKey       string
	AnthropicKey    string
	OpenAIBaseURL   string
	AnthropicURL    string
	ReasoningEffort *string // nil means omit field
	ContextWindow   int
	IdleTimeoutSec  int
	SafeBufferRatio float64
}

func envNonEmpty(key string) (string, bool) {
	v := os.Getenv(key)
	if v == "" {
		return "", false
	}
	return v, true
}

func defaultModel(p ProviderKind, a AgentKind) string {
	if p == ProviderAnthropic {
		if a == AgentExplorer {
			return "claude-haiku-5-5"
		}
		return "claude-opus-5-5"
	}
	return "gpt-6-luna"
}

func stripOneTrailingSlash(u string) string {
	return strings.TrimSuffix(u, "/")
}

func LoadConfig() (*Config, error) {
	cfg := &Config{
		Agents:          make(map[AgentKind]AgentEndpoint, 3),
		OpenAIKey:       os.Getenv("OPENAI_API_KEY"),
		AnthropicKey:    os.Getenv("ANTHROPIC_API_KEY"),
		OpenAIBaseURL:   "https://api.openai.com/v1",
		AnthropicURL:    "https://api.anthropic.com",
		ContextWindow:   1000000,
		IdleTimeoutSec:  120,
		SafeBufferRatio: 0.30,
	}

	if v, ok := envNonEmpty("OPENAI_BASE_URL"); ok {
		cfg.OpenAIBaseURL = stripOneTrailingSlash(v)
	}
	if v, ok := envNonEmpty("ANTHROPIC_BASE_URL"); ok {
		cfg.AnthropicURL = stripOneTrailingSlash(v)
	}

	// OPENAI_REASONING_EFFORT: unset -> "none", set to "" -> omit (nil), else value
	if v, ok := os.LookupEnv("OPENAI_REASONING_EFFORT"); !ok {
		def := "none"
		cfg.ReasoningEffort = &def
	} else if v != "" {
		val := v
		cfg.ReasoningEffort = &val
	}

	if v, ok := envNonEmpty("TINYAGENT_CONTEXT_WINDOW"); ok {
		n, err := strconv.Atoi(v)
		if err != nil || n <= 0 {
			return nil, fmt.Errorf("invalid TINYAGENT_CONTEXT_WINDOW: %q", v)
		}
		cfg.ContextWindow = n
	}
	if v, ok := envNonEmpty("TINYAGENT_IDLE_TIMEOUT"); ok {
		n, err := strconv.Atoi(v)
		if err != nil || n <= 0 {
			return nil, fmt.Errorf("invalid TINYAGENT_IDLE_TIMEOUT: %q", v)
		}
		cfg.IdleTimeoutSec = n
	}
	if v, ok := envNonEmpty("TINYAGENT_SAFE_BUFFER_RATIO"); ok {
		f, err := strconv.ParseFloat(v, 64)
		if err != nil || f <= 0 || f > 1 {
			return nil, fmt.Errorf("invalid TINYAGENT_SAFE_BUFFER_RATIO: %q", v)
		}
		cfg.SafeBufferRatio = f
	}

	// Validate global provider first if set
	globalProv := ProviderOpenAI
	if v, ok := envNonEmpty("TINYAGENT_PROVIDER"); ok {
		switch ProviderKind(v) {
		case ProviderOpenAI, ProviderAnthropic:
			globalProv = ProviderKind(v)
		default:
			return nil, fmt.Errorf("unknown provider %q in TINYAGENT_PROVIDER (expected openai or anthropic)", v)
		}
	}
	globalModel, hasGlobalModel := envNonEmpty("TINYAGENT_MODEL")

	for _, kind := range []AgentKind{AgentExplorer, AgentPlanner, AgentCoder} {
		upper := strings.ToUpper(string(kind))
		provVar := "TINYAGENT_" + upper + "_PROVIDER"
		prov := globalProv
		if v, ok := envNonEmpty(provVar); ok {
			switch ProviderKind(v) {
			case ProviderOpenAI, ProviderAnthropic:
				prov = ProviderKind(v)
			default:
				return nil, fmt.Errorf("unknown provider %q in %s (expected openai or anthropic)", v, provVar)
			}
		}

		modelVar := "TINYAGENT_" + upper + "_MODEL"
		model := defaultModel(prov, kind)
		if hasGlobalModel {
			model = globalModel
		}
		if v, ok := envNonEmpty(modelVar); ok {
			model = v
		}
		cfg.Agents[kind] = AgentEndpoint{Provider: prov, Model: model}
	}

	return cfg, nil
}

// ValidateKeys verifies API keys for every provider any agent resolves to.
func (c *Config) ValidateKeys() error {
	needOpenAI := false
	needAnthropic := false
	for _, ep := range c.Agents {
		switch ep.Provider {
		case ProviderOpenAI:
			needOpenAI = true
		case ProviderAnthropic:
			needAnthropic = true
		}
	}
	if needOpenAI && c.OpenAIKey == "" {
		return fmt.Errorf("missing OPENAI_API_KEY")
	}
	if needAnthropic && c.AnthropicKey == "" {
		return fmt.Errorf("missing ANTHROPIC_API_KEY")
	}
	return nil
}

// ValidateKeyForAgent verifies the API key for a single agent (used by --debug-prompt).
func (c *Config) ValidateKeyForAgent(kind AgentKind) error {
	ep := c.Agents[kind]
	if ep.Provider == ProviderOpenAI && c.OpenAIKey == "" {
		return fmt.Errorf("missing OPENAI_API_KEY")
	}
	if ep.Provider == ProviderAnthropic && c.AnthropicKey == "" {
		return fmt.Errorf("missing ANTHROPIC_API_KEY")
	}
	return nil
}

func HomeDir() string {
	if h := os.Getenv("HOME"); h != "" {
		return h
	}
	h, _ := os.UserHomeDir()
	return h
}

func TinyagentDir() string {
	return filepath.Join(HomeDir(), ".tinyagent")
}

func SessionsDir() string {
	return filepath.Join(TinyagentDir(), "sessions")
}
