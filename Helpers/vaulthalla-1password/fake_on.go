//go:build fake

package main

import (
	"context"
	"encoding/json"
	"os"
	"strconv"
	"time"

	"github.com/valkyrianlabs/vaulthalla-desktop/helpers/vaulthalla-1password/internal/backup"
	"github.com/valkyrianlabs/vaulthalla-desktop/helpers/vaulthalla-1password/internal/store"
)

// fakeSetup switches the test build into fake mode when VH_OP_FAKE=1: an in-memory 1Password (store.Memory) plus
// fault-injection ops for the Swift client's tests:
//
//	fake.crash {code}  exits immediately with that status, without answering
//	fake.sleep {ms}    answers after ms milliseconds (timeouts)
//	fake.stats {}      {"writes": n}: creates + puts so far
//	fake.noise {}      writes a junk line before answering (the client must skip lines it can't route)
//	fake.key_check {key_b64, vault_uuid, version}
//	                   {"key_check": "..."}: the check of a test key, so the Swift tests needn't implement BLAKE2b
//	fake.item {vault_id, item_id}
//	                   the stored item, values included, so the Swift tests can check what item.create wrote
//	fake.vault {title} adds a vault (vaults.list has something to list without vault.ensure)
//
// Accounts named "fake:<scenario>" fail account.check like the real app would (see store.ScenarioMessages).
func fakeSetup(s *backup.Server) bool {
	if os.Getenv("VH_OP_FAKE") != "1" {
		return false
	}
	mem := store.NewMemory()
	s.Connector = mem
	s.Extra = map[string]backup.Handler{
		"fake.crash": func(_ context.Context, raw []byte, _ *backup.Redactor) (any, error) {
			var p struct {
				Code int `json:"code"`
			}
			_ = json.Unmarshal(raw, &p)
			if p.Code == 0 {
				p.Code = 70
			}
			os.Exit(p.Code)
			return nil, nil
		},
		"fake.sleep": func(ctx context.Context, raw []byte, _ *backup.Redactor) (any, error) {
			var p struct {
				MS int `json:"ms"`
			}
			_ = json.Unmarshal(raw, &p)
			select {
			case <-time.After(time.Duration(p.MS) * time.Millisecond):
			case <-ctx.Done():
			}
			return map[string]int{"slept_ms": p.MS}, nil
		},
		"fake.stats": func(context.Context, []byte, *backup.Redactor) (any, error) {
			return map[string]int{"writes": mem.Writes}, nil
		},
		"fake.key_check": func(_ context.Context, raw []byte, _ *backup.Redactor) (any, error) {
			var p struct {
				Key       []byte `json:"key_b64"`
				VaultUUID string `json:"vault_uuid"`
				Version   int    `json:"version"`
			}
			if err := json.Unmarshal(raw, &p); err != nil {
				return nil, &backup.Error{Code: backup.CodeBadRequest, Message: "invalid params"}
			}
			check, ok := backup.KeyCheck(p.Key, p.VaultUUID, p.Version)
			if !ok {
				return nil, &backup.Error{Code: backup.CodeBadRequest, Message: "not a 32-byte key, vault number and version"}
			}
			return map[string]string{"key_check": check}, nil
		},
		"fake.item": func(ctx context.Context, raw []byte, _ *backup.Redactor) (any, error) {
			var p struct {
				VaultID string `json:"vault_id"`
				ItemID  string `json:"item_id"`
			}
			_ = json.Unmarshal(raw, &p)
			it, err := mem.GetItem(ctx, p.VaultID, p.ItemID)
			if err != nil {
				return nil, &backup.Error{Code: backup.CodeNotFound, Message: "no such item"}
			}
			type field struct {
				ID        string `json:"id"`
				Title     string `json:"title"`
				SectionID string `json:"section_id"`
				Type      string `json:"type"`
				Value     string `json:"value"`
			}
			type website struct {
				URL   string `json:"url"`
				Label string `json:"label"`
			}
			out := struct {
				Title    string            `json:"title"`
				Category string            `json:"category"`
				Fields   []field           `json:"fields"`
				Sections map[string]string `json:"sections"`
				Websites []website         `json:"websites"`
				Notes    string            `json:"notes"`
				Tags     []string          `json:"tags"`
			}{Title: it.Title, Category: it.Category, Fields: []field{}, Sections: map[string]string{},
				Websites: []website{}, Notes: it.Notes, Tags: append([]string{}, it.Tags...)}
			for _, f := range it.Fields {
				out.Fields = append(out.Fields, field{f.ID, f.Title, f.SectionID, f.Type, f.Value})
			}
			for _, s := range it.Sections {
				out.Sections[s.ID] = s.Title
			}
			for _, w := range it.Websites {
				out.Websites = append(out.Websites, website{w.URL, w.Label})
			}
			return out, nil
		},
		"fake.vault": func(_ context.Context, raw []byte, _ *backup.Redactor) (any, error) {
			var p struct {
				Title string `json:"title"`
			}
			_ = json.Unmarshal(raw, &p)
			v := mem.AddVault(p.Title)
			return map[string]string{"vault_id": v.ID, "title": v.Title}, nil
		},
		"fake.noise": func(context.Context, []byte, *backup.Redactor) (any, error) {
			os.Stdout.WriteString("{\"id\":\"noise-" + strconv.Itoa(os.Getpid()) + "\",\"ok\":true,\"result\":{}}\n")
			return map[string]bool{"noisy": true}, nil
		},
	}
	return true
}

func buildFlavor() string { return ", fake build" }
