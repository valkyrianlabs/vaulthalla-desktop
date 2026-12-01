package backup

import (
	"encoding/base64"
	"errors"
	"strings"
	"testing"

	"github.com/valkyrianlabs/vaulthalla-desktop/helpers/vaulthalla-1password/internal/store"
)

func text64(s string) string { return base64.StdEncoding.EncodeToString([]byte(s)) }

func cfield(label, typ, value string, extra ...string) map[string]any {
	f := map[string]any{"label": label, "type": typ, "value_b64": text64(value)}
	for i := 0; i+1 < len(extra); i += 2 {
		f[extra[i]] = extra[i+1]
	}
	return f
}

func TestVaultsListNeedsSessionAndSortsByTitle(t *testing.T) {
	h := newHarness(t)
	h.fails("vaults.list", map[string]any{}, CodeNoSession)
	h.mem.AddVault("Work")
	h.mem.AddVault("archive")
	h.mem.AddVault("Personal")
	h.ok("account.check", map[string]string{"account": "Cooper"}, nil)

	var res VaultsListResult
	h.ok("vaults.list", map[string]any{}, &res)
	var titles []string
	for _, v := range res.Vaults {
		if v.VaultID == "" {
			t.Fatalf("vault without id: %+v", v)
		}
		titles = append(titles, v.Title)
	}
	if strings.Join(titles, ",") != "archive,Personal,Work" {
		t.Fatalf("titles = %v", titles)
	}
	h.fails("vaults.list", map[string]any{"title": "x"}, CodeBadRequest)
}

func TestItemCreateLogin(t *testing.T) {
	h, _ := connected(t)
	vault := h.mem.AddVault("Personal")
	var res CreateResult
	h.ok("item.create", map[string]any{
		"vault_id": vault.ID,
		"title":    "Staging admin",
		"category": "login",
		"fields": []any{
			cfield("Email", "text", "ada@example.com", "purpose", "username"),
			cfield("Password", "concealed", "hunter2-secret", "purpose", "password"),
			cfield("Recovery code", "concealed", "R3C0VERY"),
			cfield("Server", "text", "eu-1", "section", "Details"),
			cfield("Second login", "text", "bob", "section", "Details"),
		},
		"websites":  []any{map[string]any{"url_b64": text64("https://staging.example.com"), "label": "Admin"}},
		"notes_b64": text64("Rotate after go-live.\nThanks!"),
	}, &res)
	if res.ItemID == "" || res.VaultID != vault.ID || res.Title != "Staging admin" || res.Category != "login" {
		t.Fatalf("result = %+v", res)
	}

	it, err := h.mem.GetItem(t.Context(), vault.ID, res.ItemID)
	if err != nil {
		t.Fatal(err)
	}
	if it.Category != store.CategoryLogin || it.Notes != "Rotate after go-live.\nThanks!" || len(it.Tags) != 0 {
		t.Fatalf("item = %+v", it)
	}
	want := []store.Field{
		{ID: "username", Title: "Email", Type: store.FieldText, Value: "ada@example.com"},
		{ID: "password", Title: "Password", Type: store.FieldConcealed, Value: "hunter2-secret"},
		{ID: "field_1", Title: "Recovery code", SectionID: defaultSectionID, Type: store.FieldConcealed, Value: "R3C0VERY"},
		{ID: "field_2", Title: "Server", SectionID: "section_1", Type: store.FieldText, Value: "eu-1"},
		{ID: "field_3", Title: "Second login", SectionID: "section_1", Type: store.FieldText, Value: "bob"},
	}
	if len(it.Fields) != len(want) {
		t.Fatalf("fields = %+v", it.Fields)
	}
	for i := range want {
		if it.Fields[i] != want[i] {
			t.Fatalf("field %d = %+v, want %+v", i, it.Fields[i], want[i])
		}
	}
	if len(it.Sections) != 2 || it.Sections[0] != (store.Section{ID: defaultSectionID}) ||
		it.Sections[1] != (store.Section{ID: "section_1", Title: "Details"}) {
		t.Fatalf("sections = %+v", it.Sections)
	}
	if len(it.Websites) != 1 || it.Websites[0] != (store.Website{URL: "https://staging.example.com", Label: "Admin"}) {
		t.Fatalf("websites = %+v", it.Websites)
	}
	for _, s := range []string{"hunter2-secret", "R3C0VERY", "ada@example.com", "staging.example.com", "go-live"} {
		if strings.Contains(h.log.String(), s) {
			t.Fatalf("log holds %q: %s", s, h.log.String())
		}
	}
}

func TestItemCreateAPICredentialAndSecureNote(t *testing.T) {
	h, _ := connected(t)
	vault := h.mem.AddVault("Shared")
	var api CreateResult
	h.ok("item.create", map[string]any{
		"vault_id": vault.ID, "title": "Stripe", "category": "api_credential",
		"fields": []any{
			cfield("Secret key", "concealed", "sk_test_123", "purpose", "credential"),
			cfield("Dashboard", "url", "https://dashboard.example.com"),
		},
	}, &api)
	it, _ := h.mem.GetItem(t.Context(), vault.ID, api.ItemID)
	if it.Category != store.CategoryAPICredentials || it.Fields[0].ID != "credential" || it.Fields[0].SectionID != "" ||
		it.Fields[1].Type != store.FieldURL || it.Notes != "" {
		t.Fatalf("api item = %+v", it)
	}

	var note CreateResult
	h.ok("item.create", map[string]any{
		"vault_id": vault.ID, "title": "Wi-Fi", "category": "secure_note",
		"fields": []any{cfield("Network", "concealed", "Home")},
	}, &note)
	it, _ = h.mem.GetItem(t.Context(), vault.ID, note.ItemID)
	if it.Category != store.CategorySecureNote || len(it.Fields) != 1 || it.Fields[0].SectionID != defaultSectionID {
		t.Fatalf("note item = %+v", it)
	}
}

func TestItemCreateRefusesBadRequestsWithoutWriting(t *testing.T) {
	h, _ := connected(t)
	vault := h.mem.AddVault("Personal")
	base := func(mut func(p map[string]any)) map[string]any {
		p := map[string]any{"vault_id": vault.ID, "title": "T", "category": "login",
			"fields": []any{cfield("Password", "concealed", "pw-value", "purpose", "password")}}
		mut(p)
		return p
	}
	cases := map[string]map[string]any{
		"no vault":         base(func(p map[string]any) { delete(p, "vault_id") }),
		"no title":         base(func(p map[string]any) { p["title"] = "" }),
		"category":         base(func(p map[string]any) { p["category"] = "document" }),
		"field type":       base(func(p map[string]any) { p["fields"] = []any{cfield("A", "totp", "x")} }),
		"no label":         base(func(p map[string]any) { p["fields"] = []any{cfield("", "text", "x")} }),
		"purpose category": base(func(p map[string]any) { p["fields"] = []any{cfield("K", "concealed", "x", "purpose", "credential")} }),
		"purpose type":     base(func(p map[string]any) { p["fields"] = []any{cfield("P", "text", "x", "purpose", "password")} }),
		"purpose section": base(func(p map[string]any) {
			p["fields"] = []any{cfield("P", "concealed", "x", "purpose", "password", "section", "S")}
		}),
		"purpose twice": base(func(p map[string]any) {
			p["fields"] = []any{cfield("P", "concealed", "x", "purpose", "password"), cfield("Q", "concealed", "y", "purpose", "password")}
		}),
		"websites on note": base(func(p map[string]any) {
			p["category"] = "secure_note"
			p["fields"] = []any{}
			p["websites"] = []any{map[string]any{"url_b64": text64("https://x")}}
		}),
		"empty url":   base(func(p map[string]any) { p["websites"] = []any{map[string]any{"url_b64": ""}} }),
		"url newline": base(func(p map[string]any) { p["websites"] = []any{map[string]any{"url_b64": text64("https://x\n")}} }),
		"not utf8": base(func(p map[string]any) {
			p["fields"] = []any{map[string]any{"label": "A", "type": "text", "value_b64": "/w=="}}
		}),
		"bad base64":    base(func(p map[string]any) { p["notes_b64"] = "not base64!" }),
		"unknown field": base(func(p map[string]any) { p["tags"] = []string{"x"} }),
		"unknown nested": base(func(p map[string]any) {
			p["fields"] = []any{map[string]any{"label": "A", "type": "text", "value_b64": text64("x"), "id": "custom"}}
		}),
	}
	for name, params := range cases {
		e := h.fails("item.create", params, CodeBadRequest)
		if strings.Contains(e.Message, "pw-value") || strings.Contains(e.Message, text64("pw-value")) {
			t.Fatalf("%s: message echoes a value: %s", name, e.Message)
		}
	}
	if h.mem.Writes != 0 {
		t.Fatalf("%d writes after refused requests", h.mem.Writes)
	}
}

func TestItemCreateNeedsSessionAndMapsBackendErrors(t *testing.T) {
	h := newHarness(t)
	vault := h.mem.AddVault("Personal")
	params := map[string]any{"vault_id": vault.ID, "title": "T", "category": "secure_note",
		"fields": []any{cfield("PIN", "concealed", "8642")}, "notes_b64": text64("the long secret note")}
	h.fails("item.create", params, CodeNoSession)
	h.ok("account.check", map[string]string{"account": "Cooper"}, nil)

	h.fails("item.create", map[string]any{"vault_id": "nope", "title": "T", "category": "secure_note"}, CodeNotFound)

	h.mem.FailCreate = errors.New("You do not have the right permissions: 8642 / the long secret note")
	e := h.fails("item.create", params, CodeDenied)
	if strings.Contains(e.Detail, "8642") || strings.Contains(e.Detail, "the long secret note") || !strings.Contains(e.Detail, "[redacted]") {
		t.Fatalf("detail not scrubbed: %q", e.Detail)
	}
	if strings.Contains(h.log.String(), "8642") {
		t.Fatalf("log holds the value: %s", h.log.String())
	}
}
