package backup

import (
	"context"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/valkyrianlabs/vaulthalla-desktop/helpers/vaulthalla-1password/internal/store"
)

// Plain items: vaults.list and item.create, for saving something the user received (an opened lockbox) as a
// regular 1Password entry. Nothing Vaulthalla-specific is added to these items: no tag, no section, no
// identifiers. Values (field values, website addresses, notes) cross the pipe as base64 into byte slices the
// handler wipes, like keys in item.upsert; they are never logged and never appear in error text.

// --- vaults.list ---

type VaultSummary struct {
	VaultID string `json:"vault_id"`
	Title   string `json:"title"`
}

type VaultsListResult struct {
	Vaults []VaultSummary `json:"vaults"`
}

type emptyParams struct{}

// vaultsList lists the vaults the session sees. 1Password's SDK doesn't report the user's own permissions in a
// vault listing, so a read-only vault is listed too; creating an item in it fails with `denied`.
func (s *Server) vaultsList(ctx context.Context, raw []byte, _ *Redactor) (any, error) {
	var p emptyParams
	if e := decodeParams(raw, &p); e != nil {
		return nil, e
	}
	b, e := s.session()
	if e != nil {
		return nil, e
	}
	vaults, err := b.ListVaults(ctx)
	if err != nil {
		return nil, err
	}
	res := VaultsListResult{Vaults: make([]VaultSummary, 0, len(vaults))}
	for _, v := range vaults {
		res.Vaults = append(res.Vaults, VaultSummary{VaultID: v.ID, Title: v.Title})
	}
	slices.SortStableFunc(res.Vaults, func(a, b VaultSummary) int {
		if c := strings.Compare(strings.ToLower(a.Title), strings.ToLower(b.Title)); c != 0 {
			return c
		}
		return strings.Compare(a.VaultID, b.VaultID)
	})
	return res, nil
}

// --- item.create ---

// Protocol vocabulary → 1Password's.
var createCategories = map[string]string{
	"login":          store.CategoryLogin,
	"api_credential": store.CategoryAPICredentials,
	"secure_note":    store.CategorySecureNote,
}

var createFieldTypes = map[string]string{
	"text":      store.FieldText,
	"concealed": store.FieldConcealed,
	"url":       store.FieldURL,
}

// Built-in fields a field may claim with `purpose`, per category, and the type each must have. A built-in field
// has no section and 1Password's own id.
var createPurposes = map[string]map[string]string{
	"login":          {"username": "text", "password": "concealed"},
	"api_credential": {"username": "text", "credential": "concealed"},
	"secure_note":    {},
}

const (
	maxCreateFields   = 128
	maxCreateWebsites = 32
	maxCreateValue    = 64 << 10
	maxCreateNotes    = 256 << 10
	// The section unsectioned custom fields go in: untitled, so 1Password shows them without a heading.
	defaultSectionID = "fields"
)

type CreateField struct {
	Label   string `json:"label"`
	Type    string `json:"type"`
	Section string `json:"section"`
	Purpose string `json:"purpose"`
	Value   []byte `json:"value_b64"`
}

type CreateWebsite struct {
	URL   []byte `json:"url_b64"`
	Label string `json:"label"`
}

type CreateParams struct {
	VaultID  string          `json:"vault_id"`
	Title    string          `json:"title"`
	Category string          `json:"category"`
	Fields   []CreateField   `json:"fields"`
	Websites []CreateWebsite `json:"websites"`
	Notes    []byte          `json:"notes_b64"`
}

func (p *CreateParams) wipe() {
	for i := range p.Fields {
		wipe(p.Fields[i].Value)
	}
	for i := range p.Websites {
		wipe(p.Websites[i].URL)
	}
	wipe(p.Notes)
}

type CreateResult struct {
	ItemID   string `json:"item_id"`
	VaultID  string `json:"vault_id"`
	Title    string `json:"title"`
	Category string `json:"category"`
}

// validValue: UTF-8 (the SDK takes strings), bounded, and on one line unless multiline is allowed.
func validValue(name string, b []byte, max int, multiline bool) *Error {
	if len(b) > max {
		return newError(CodeBadRequest, name+" is too long")
	}
	if !utf8.Valid(b) {
		return newError(CodeBadRequest, name+" isn't UTF-8 text")
	}
	if !multiline {
		for _, r := range string(b) {
			if unicode.IsControl(r) {
				return newError(CodeBadRequest, name+" contains control characters")
			}
		}
	}
	return nil
}

func (p *CreateParams) validate() *Error {
	if e := validText("vault_id", p.VaultID, true); e != nil {
		return e
	}
	if e := validText("title", p.Title, true); e != nil {
		return e
	}
	purposes, ok := createPurposes[p.Category]
	if !ok {
		return newError(CodeBadRequest, "category must be login, api_credential or secure_note")
	}
	if len(p.Fields) > maxCreateFields {
		return newError(CodeBadRequest, fmt.Sprintf("at most %d fields", maxCreateFields))
	}
	claimed := map[string]bool{}
	for i, f := range p.Fields {
		name := "field " + strconv.Itoa(i+1)
		if e := validText(name+": label", f.Label, true); e != nil {
			return e
		}
		if _, ok := createFieldTypes[f.Type]; !ok {
			return newError(CodeBadRequest, name+": type must be text, concealed or url")
		}
		if e := validText(name+": section", f.Section, false); e != nil {
			return e
		}
		if f.Purpose != "" {
			want, ok := purposes[f.Purpose]
			switch {
			case !ok:
				return newError(CodeBadRequest, fmt.Sprintf("%s: a %s item has no built-in %q field", name, p.Category, f.Purpose))
			case want != f.Type:
				return newError(CodeBadRequest, fmt.Sprintf("%s: the built-in %s field must be %s", name, f.Purpose, want))
			case f.Section != "":
				return newError(CodeBadRequest, name+": a built-in field has no section")
			case claimed[f.Purpose]:
				return newError(CodeBadRequest, fmt.Sprintf("%s: the built-in %s field is set twice", name, f.Purpose))
			}
			claimed[f.Purpose] = true
		}
		// Concealed values may span lines (private keys); text and addresses may too, since a lockbox's long
		// text answers do. Only validity and size are checked.
		if e := validValue(name+": value", f.Value, maxCreateValue, true); e != nil {
			return e
		}
	}
	if len(p.Websites) > 0 && p.Category != "login" {
		return newError(CodeBadRequest, "websites are for login items only")
	}
	if len(p.Websites) > maxCreateWebsites {
		return newError(CodeBadRequest, fmt.Sprintf("at most %d websites", maxCreateWebsites))
	}
	for i, w := range p.Websites {
		name := "website " + strconv.Itoa(i+1)
		if len(w.URL) == 0 {
			return newError(CodeBadRequest, name+": url_b64 is required")
		}
		if e := validValue(name+": url", w.URL, maxTextLength*4, false); e != nil {
			return e
		}
		if e := validText(name+": label", w.Label, false); e != nil {
			return e
		}
	}
	return validValue("notes", p.Notes, maxCreateNotes, true)
}

// item builds the 1Password item. Built-in fields keep 1Password's ids; custom fields get positional ids in their
// section (named sections in order of first use, unsectioned ones in an untitled section).
func (p *CreateParams) item(r *Redactor) store.Item {
	it := store.Item{Title: p.Title, Category: createCategories[p.Category], VaultID: p.VaultID}
	sectionIDs := map[string]string{}
	named := 0
	sectionFor := func(title string) string {
		if id, ok := sectionIDs[title]; ok {
			return id
		}
		id := defaultSectionID
		if title != "" {
			named++
			id = "section_" + strconv.Itoa(named)
		}
		sectionIDs[title] = id
		it.Sections = append(it.Sections, store.Section{ID: id, Title: title})
		return id
	}
	custom := 0
	for _, f := range p.Fields {
		value := string(f.Value) // the SDK takes strings, which can't be wiped (see secure.go)
		r.addValue(value)
		field := store.Field{Title: f.Label, Type: createFieldTypes[f.Type], Value: value}
		if f.Purpose != "" {
			field.ID = f.Purpose
		} else {
			custom++
			field.ID = "field_" + strconv.Itoa(custom)
			field.SectionID = sectionFor(f.Section)
		}
		it.Fields = append(it.Fields, field)
	}
	for _, w := range p.Websites {
		url := string(w.URL)
		r.addValue(url)
		it.Websites = append(it.Websites, store.Website{URL: url, Label: w.Label})
	}
	it.Notes = string(p.Notes)
	r.addValue(it.Notes)
	return it
}

func (s *Server) itemCreate(ctx context.Context, raw []byte, r *Redactor) (any, error) {
	var p CreateParams
	defer p.wipe()
	if err := strictUnmarshal(raw, &p); err != nil {
		msg := sanitizeJSONError(err)
		if strings.Contains(err.Error(), "illegal base64") {
			msg = "a value_b64, url_b64 or notes_b64 isn't valid base64"
		}
		return nil, newError(CodeBadRequest, "invalid params: "+msg)
	}
	if e := p.validate(); e != nil {
		return nil, e
	}
	b, e := s.session()
	if e != nil {
		return nil, e
	}
	created, err := b.CreateItem(ctx, p.item(r))
	if err != nil {
		return nil, err
	}
	vaultID := created.VaultID
	if vaultID == "" {
		vaultID = p.VaultID
	}
	return CreateResult{ItemID: created.ID, VaultID: vaultID, Title: created.Title, Category: p.Category}, nil
}
