package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

type TaskItem struct {
	ID     string `json:"id"`
	Status string `json:"status"` // pending | in_progress | done | skipped
	Text   string `json:"text"`
}

type TaskList struct {
	ID        string     `json:"id"`
	SessionID string     `json:"session_id"`
	CreatedAt string     `json:"created_at"`
	UpdatedAt string     `json:"updated_at"`
	Title     string     `json:"title"`
	Items     []TaskItem `json:"items"`
}

func sessionTaskDir(sessionID string) string {
	return filepath.Join(SessionsDir(), sessionID)
}

func activeTaskFilePath(sessionID string) (string, error) {
	dir := sessionTaskDir(sessionID)
	matches, err := filepath.Glob(filepath.Join(dir, "tasks-*.json"))
	if err != nil || len(matches) == 0 {
		return "", nil
	}
	sort.Strings(matches)
	return matches[len(matches)-1], nil
}

func LoadActiveTaskList(sessionID string) (*TaskList, string, error) {
	p, err := activeTaskFilePath(sessionID)
	if err != nil || p == "" {
		return nil, "", err
	}
	data, err := os.ReadFile(p)
	if err != nil {
		return nil, "", err
	}
	var tl TaskList
	if err := json.Unmarshal(data, &tl); err != nil {
		return nil, "", err
	}
	return &tl, p, nil
}

func CreateTaskList(sessionID, title string, items []string) (*TaskList, error) {
	dir := sessionTaskDir(sessionID)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}

	// Archive any existing active task file(s)
	existing, _ := filepath.Glob(filepath.Join(dir, "tasks-*.json"))
	if len(existing) > 0 {
		archiveDir := filepath.Join(dir, "archive")
		if err := os.MkdirAll(archiveDir, 0o700); err != nil {
			return nil, err
		}
		for _, old := range existing {
			dst := filepath.Join(archiveDir, filepath.Base(old))
			if err := os.Rename(old, dst); err != nil {
				return nil, err
			}
		}
	}

	now := NowTS()
	id := NewUUIDv4()
	tl := &TaskList{
		ID:        id,
		SessionID: sessionID,
		CreatedAt: now,
		UpdatedAt: now,
		Title:     title,
		Items:     make([]TaskItem, 0, len(items)),
	}
	for i, text := range items {
		tl.Items = append(tl.Items, TaskItem{
			ID:     fmt.Sprintf("t%d", i+1),
			Status: "pending",
			Text:   text,
		})
	}
	if err := saveTaskList(filepath.Join(dir, "tasks-"+id+".json"), tl); err != nil {
		return nil, err
	}
	return tl, nil
}

func UpdateTaskItem(sessionID, itemID, status, text string) (*TaskList, error) {
	tl, p, err := LoadActiveTaskList(sessionID)
	if err != nil {
		return nil, err
	}
	if tl == nil {
		return nil, fmt.Errorf("no active task list")
	}
	if status != "" {
		switch status {
		case "pending", "in_progress", "done", "skipped":
		default:
			return nil, fmt.Errorf("invalid task status %q (expected pending, in_progress, done, or skipped)", status)
		}
	}
	found := false
	for i := range tl.Items {
		if tl.Items[i].ID == itemID {
			if status != "" {
				tl.Items[i].Status = status
			}
			if text != "" {
				tl.Items[i].Text = text
			}
			found = true
			break
		}
	}
	if !found {
		return nil, fmt.Errorf("task item %q not found", itemID)
	}
	tl.UpdatedAt = NowTS()
	if err := saveTaskList(p, tl); err != nil {
		return nil, err
	}
	return tl, nil
}

func saveTaskList(path string, tl *TaskList) error {
	b, err := json.MarshalIndent(tl, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, append(b, '\n'), 0o600)
}

func RenderTaskListMarkdown(tl *TaskList) string {
	if tl == nil {
		return "no active task list"
	}
	var lines []string
	for _, it := range tl.Items {
		mark := " "
		switch it.Status {
		case "done":
			mark = "x"
		case "in_progress":
			mark = "~"
		case "skipped":
			mark = "-"
		}
		lines = append(lines, fmt.Sprintf("- [%s] %s %s", mark, it.ID, it.Text))
	}
	if len(lines) == 0 {
		return "no active task list"
	}
	return strings.Join(lines, "\n")
}
