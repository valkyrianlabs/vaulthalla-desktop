package backup

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"

	"github.com/valkyrianlabs/vaulthalla-desktop/helpers/vaulthalla-1password/internal/store"
)

const kitUID = "0123456789abcdefghjkmnpqrs"

func kitDoc(seed string) string {
	return `{"recovery_seed":"` + seed + `","type":"vh.recovery-kit","v":1,"vaults":[{"attestation_public_keys":[],"vault_uid":"` + kitUID + `"}]}`
}

func kitParams(vaultID, doc string) map[string]any {
	return map[string]any{"vault_id": vaultID, "vault_uid": kitUID, "vault_name": "Ledger",
		"kit_b64": base64.StdEncoding.EncodeToString([]byte(doc))}
}

// Worth: catches a kit stored somewhere it can't be read back from, laid out like a key backup, or replaced.
func TestKitSaveStoresItsOwnItemAndReadsItBack(t *testing.T) {
	h, vaultID := connected(t)
	doc := kitDoc("abcdefghjkmnpqrstvwxyz01234")
	var res KitSaveResult
	h.ok("kit.save", kitParams(vaultID, doc), &res)
	if !res.Created || !res.Written || res.ItemID == "" || res.VaultID != vaultID || res.SavedAt == "" {
		t.Fatalf("result = %+v", res)
	}
	it, err := h.mem.GetItem(context.Background(), vaultID, res.ItemID)
	if err != nil {
		t.Fatal(err)
	}
	if it.Category != store.CategorySecureNote || len(it.Tags) != 0 || !strings.HasPrefix(it.Title, "Vaulthalla recovery kit · Ledger") {
		t.Fatalf("item = %+v", it)
	}
	if f, _ := it.Field(SectionKit, FieldKitDocument); f.Value != doc || f.Type != store.FieldConcealed {
		t.Fatalf("document field = %+v", f)
	}
	if f, _ := it.Field(SectionKit, FieldKitFormat); f.Value != KitFormat {
		t.Fatalf("format = %q", f.Value)
	}
	for _, f := range it.Fields {
		if f.ID == FieldFormat || f.ID == FieldNodeID || f.ID == FieldVaultUUID || f.ID == FieldCredential {
			t.Fatalf("a kit carries a key-backup field: %+v", f)
		}
	}
	// Not a key backup: items.list doesn't see it.
	var list ItemsListResult
	h.ok("items.list", map[string]string{"vault_id": vaultID}, &list)
	if len(list.Items) != 0 {
		t.Fatalf("items.list = %+v", list.Items)
	}
	// The same kit again writes nothing; another kit for the vault is refused and nothing is written.
	writes := h.mem.Writes
	var again KitSaveResult
	h.ok("kit.save", kitParams(vaultID, doc), &again)
	if again.Written || again.Created || again.ItemID != res.ItemID {
		t.Fatalf("again = %+v", again)
	}
	h.fails("kit.save", kitParams(vaultID, kitDoc("zzzzzzzzzzzzzzzzzzzzzzzzzzz")), CodeVersionConflict)
	if h.mem.Writes != writes {
		t.Fatal("a refused kit was written")
	}
}

// Worth: catches the app treating a kit as saved when 1Password holds something else.
func TestKitSaveVerifiesTheReadBack(t *testing.T) {
	h, vaultID := connected(t)
	h.server.Connector, h.server.backend = kitDroppingConnector{h.mem}, kitDroppingBackend{h.mem}
	h.fails("kit.save", kitParams(vaultID, kitDoc("abcdefghjkmnpqrstvwxyz01234")), CodeVerifyFailed)
}

type kitDroppingBackend struct{ *store.Memory }

// CreateItem stores the kit with its document cut short, as a damaged write would.
func (d kitDroppingBackend) CreateItem(ctx context.Context, it store.Item) (store.Item, error) {
	c := it.Clone()
	for i := range c.Fields {
		if c.Fields[i].ID == FieldKitDocument {
			c.Fields[i].Value = c.Fields[i].Value[:10]
		}
	}
	return d.Memory.CreateItem(ctx, c)
}

type kitDroppingConnector struct{ *store.Memory }

func (d kitDroppingConnector) Connect(context.Context, string) (store.Backend, error) {
	return kitDroppingBackend{d.Memory}, nil
}

// Worth: catches a kit that can't be found again for a recovery, a list that leaks the seed, or a reveal of a backup.
func TestKitsListAndReveal(t *testing.T) {
	h, vaultID := connected(t)
	doc := kitDoc("abcdefghjkmnpqrstvwxyz01234")
	var saved KitSaveResult
	h.ok("kit.save", kitParams(vaultID, doc), &saved)
	var backup UpsertResult
	h.ok("item.upsert", upsertParams(vaultID, 1, v(1, 1)), &backup)

	r := h.ok("kits.list", map[string]string{"vault_id": vaultID}, nil)
	if strings.Contains(string(r.raw), "abcdefghjkmnpqrstvwxyz01234") {
		t.Fatal("kits.list carries the seed")
	}
	var list KitsListResult
	if err := json.Unmarshal(r.Result, &list); err != nil {
		t.Fatal(err)
	}
	if len(list.Kits) != 1 || list.Kits[0].ItemID != saved.ItemID || list.Kits[0].VaultUID != kitUID || list.Kits[0].VaultName != "Ledger" {
		t.Fatalf("kits = %+v", list.Kits)
	}

	var revealed struct {
		ItemID   string `json:"item_id"`
		VaultUID string `json:"vault_uid"`
		Kit      string `json:"key_b64"`
	}
	h.ok("kit.reveal", map[string]string{"vault_id": vaultID, "item_id": saved.ItemID}, &revealed)
	got, _ := base64.StdEncoding.DecodeString(revealed.Kit)
	if string(got) != doc || revealed.VaultUID != kitUID || revealed.ItemID != saved.ItemID {
		t.Fatalf("revealed = %+v", revealed)
	}
	h.fails("kit.reveal", map[string]string{"vault_id": vaultID, "item_id": backup.ItemID}, CodeNotFound)
	if strings.Contains(h.log.String(), "abcdefghjkmnpqrstvwxyz01234") {
		t.Fatal("the log carries the seed")
	}
}

// Worth: catches a malformed request reaching 1Password.
func TestKitSaveValidatesParams(t *testing.T) {
	h, vaultID := connected(t)
	doc := kitDoc("abcdefghjkmnpqrstvwxyz01234")
	cases := map[string]map[string]any{
		"not a kit":      kitParams(vaultID, `{"type":"other","v":1}`),
		"another vault":  kitParams(vaultID, strings.ReplaceAll(doc, kitUID, "zzzzzzzzzzzzzzzzzzzzzzzzzz")),
		"bad uid":        func() map[string]any { p := kitParams(vaultID, doc); p["vault_uid"] = "UPPER"; return p }(),
		"no name":        func() map[string]any { p := kitParams(vaultID, doc); p["vault_name"] = ""; return p }(),
		"unknown field":  func() map[string]any { p := kitParams(vaultID, doc); p["extra"] = 1; return p }(),
		"not base64":     func() map[string]any { p := kitParams(vaultID, doc); p["kit_b64"] = "!!"; return p }(),
		"version 2 kits": kitParams(vaultID, strings.Replace(doc, `"v":1`, `"v":2`, 1)),
	}
	for name, params := range cases {
		t.Run(name, func(t *testing.T) { h.fails("kit.save", params, CodeBadRequest) })
	}
	if h.mem.Writes != 0 {
		t.Fatalf("writes = %d", h.mem.Writes)
	}
}
