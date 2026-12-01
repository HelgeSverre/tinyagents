package main

import (
	"embed"
	"strings"
	"time"
)

//go:embed prompts/*.md
var promptFS embed.FS

func RenderPrompt(kind AgentKind, model, cwd string, gitBranch *string, tools []Tool, taskMD, historyManifest string) string {
	raw, err := promptFS.ReadFile("prompts/" + string(kind) + ".md")
	if err != nil {
		return ""
	}
	branch := "no git branch"
	if gitBranch != nil && *gitBranch != "" {
		branch = *gitBranch
	}

	var toolLines []string
	for _, t := range tools {
		toolLines = append(toolLines, "- `"+t.Name+"`: "+t.Description)
	}
	toolsText := strings.Join(toolLines, "\n")

	taskText := taskMD
	if taskText == "" || taskText == "no active task list" {
		taskText = "none"
	}

	repl := strings.NewReplacer(
		"{{pwd}}", cwd,
		"{{git_branch}}", branch,
		"{{date}}", time.Now().UTC().Format("2006-01-02"),
		"{{model}}", model,
		"{{tools}}", toolsText,
		"{{task}}", taskText,
		"{{observations}}", "",
	)
	out := repl.Replace(string(raw))
	if historyManifest != "" {
		out += "\n\n" + historyManifest
	}
	return out
}
