package backup

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"fmt"
	"slices"
	"strings"

	"github.com/valkyrianlabs/vaulthalla-desktop/helpers/vaulthalla-1password/internal/store"
)

// Recovery kits (kit.save, kit.reveal, kits.list): the recovery kit of a vault Vaulthalla Desktop holds with no
// Vaulthalla Cloud account (a `vh.recovery-kit` document holding that vault's recovery seed), kept as its own Secure
// Note. Nothing about it resembles a key backup: another category, its own section and field ids, its own format
// marker, no tags; backups() never reads it and these ops never read a backup. The helper writes a kit once and never
// replaces it: a different kit for the same vault fails with version_conflict, nothing written. After the write the item
// is read back and compared byte for byte (verify_failed otherwise), so the app treats a kit as saved only on what
// 1Password holds. The document crosses the pipe as base64 into a buffer the handler wipes, and leaves it only in
// kit.reveal's `key_b64` (the app lifts that out of the line as it does keys); it is never logged.
//
//	title    Vaulthalla recovery kit · <vault>
//	section "Vaulthalla recovery kit"   vh_kit_format, vh_kit_vault_uid, vh_kit_vault_name, vh_kit_saved_at,
//	                                    vh_kit_document (concealed: the kit document)
//	notes    what the kit is and how to recover with it (written at creation, then left to the user)
const (
	SectionKit       = "vaulthalla_recovery_kit"
	FieldKitFormat   = "vh_kit_format"
	FieldKitVaultUID = "vh_kit_vault_uid"
	FieldKitName     = "vh_kit_vault_name"
	FieldKitSavedAt  = "vh_kit_saved_at"
	FieldKitDocument = "vh_kit_document"

	KitFormat = "vaulthalla-recovery-kit/1"

	maxKitDocument = 64 << 10
)

// A vault uid: 26 symbols of Vaulthalla's lower-case Crockford base32.
func validVaultUID(s string) bool {
	if len(s) != 26 {
		return false
	}
	for _, c := range s {
		if !strings.ContainsRune("0123456789abcdefghjkmnpqrstvwxyz", c) {
			return false
		}
	}
	return true
}

type parsedKit struct {
	Item      store.Item
	VaultUID  string
	VaultName string
	SavedAt   string
	Document  string
}

// parseKit reads a kit item; false for anything else (a backup, a plain item, a kit of another format).
func parseKit(it store.Item) (parsedKit, bool) {
	if it.Category != store.CategorySecureNote {
		return parsedKit{}, false
	}
	text := func(id string) string {
		f, _ := it.Field(SectionKit, id)
		return f.Value
	}
	k := parsedKit{Item: it, VaultUID: text(FieldKitVaultUID), VaultName: text(FieldKitName), SavedAt: text(FieldKitSavedAt),
		Document: text(FieldKitDocument)}
	if text(FieldKitFormat) != KitFormat || !validVaultUID(k.VaultUID) || k.Document == "" {
		return parsedKit{}, false
	}
	return k, true
}

func kits(ctx context.Context, b store.Backend, vaultID string) ([]parsedKit, error) {
	overviews, err := b.ListItems(ctx, vaultID)
	if err != nil {
		return nil, err
	}
	var out []parsedKit
	for _, o := range overviews {
		if o.Category != store.CategorySecureNote {
			continue
		}
		it, err := b.GetItem(ctx, vaultID, o.ID)
		if err != nil {
			return nil, err
		}
		if k, ok := parseKit(it); ok {
			out = append(out, k)
		}
	}
	return out, nil
}

// --- kit.save ---

type KitSaveParams struct {
	VaultID   string `json:"vault_id"`
	VaultUID  string `json:"vault_uid"`
	VaultName string `json:"vault_name"`
	Kit       []byte `json:"kit_b64"`
}

// wipe zeroes the kit document received (it holds the vault's recovery seed).
func (p *KitSaveParams) wipe() { wipe(p.Kit) }

// addKit registers a kit document with the redactor, and the recovery seed inside it on its own: a message of
// 1Password's may quote the seed without the rest of the document.
func addKit(r *Redactor, doc []byte) {
	r.add(string(doc))
	var kit struct {
		Seed string `json:"recovery_seed"`
	}
	if json.Unmarshal(doc, &kit) == nil {
		r.add(kit.Seed)
	}
}

type KitSaveResult struct {
	ItemID  string `json:"item_id"`
	VaultID string `json:"vault_id"`
	Created bool   `json:"created"`
	Written bool   `json:"written"`
	SavedAt string `json:"saved_at"`
}

// checkKitDocument: a `vh.recovery-kit` of version 1 that names vaultUID. The helper reads no further (the seed is the
// app's to check, by opening the vault's envelope with the kit read back).
func checkKitDocument(doc []byte, vaultUID string) *Error {
	if e := validValue("kit", doc, maxKitDocument, true); e != nil {
		return e
	}
	var kit struct {
		Type   string `json:"type"`
		V      int    `json:"v"`
		Vaults []struct {
			VaultUID string `json:"vault_uid"`
		} `json:"vaults"`
	}
	if err := json.Unmarshal(doc, &kit); err != nil || kit.Type != "vh.recovery-kit" || kit.V != 1 {
		return newError(CodeBadRequest, "kit_b64 isn't a vh.recovery-kit document of version 1")
	}
	if !slices.ContainsFunc(kit.Vaults, func(v struct {
		VaultUID string `json:"vault_uid"`
	}) bool {
		return v.VaultUID == vaultUID
	}) {
		return newError(CodeBadRequest, "the kit doesn't name vault_uid")
	}
	return nil
}

func kitNotes(name string) string {
	return "The recovery kit of the Vaulthalla vault “" + name + "”, saved by Vaulthalla Desktop.\n\n" +
		"With this kit and the vault's storage (your bucket), Vaulthalla Desktop recovers the vault on any Mac, even if the Mac " +
		"that made it is gone: This Mac ▸ Vaults ▸ Recover a Vault…, then choose this kit.\n\n" +
		"Anyone with this kit and access to the vault's storage can read the vault. Keep it, and don't share it."
}

func (s *Server) kitSave(ctx context.Context, raw []byte, r *Redactor) (any, error) {
	var p KitSaveParams
	defer func() {
		p.wipe() // p.Kit is decoded below: wiping it is deferred as a call on p, not on today's (nil) slice
		if s.kitParamsWiped != nil {
			s.kitParamsWiped(p.Kit)
		}
	}()
	if err := strictUnmarshal(raw, &p); err != nil {
		msg := sanitizeJSONError(err)
		if strings.Contains(err.Error(), "illegal base64") {
			msg = "kit_b64 isn't valid base64"
		}
		return nil, newError(CodeBadRequest, "invalid params: "+msg)
	}
	if e := validText("vault_id", p.VaultID, true); e != nil {
		return nil, e
	}
	if !validVaultUID(p.VaultUID) {
		return nil, newError(CodeBadRequest, "vault_uid isn't a vault uid")
	}
	if e := validText("vault_name", p.VaultName, true); e != nil {
		return nil, e
	}
	addKit(r, p.Kit)
	if e := checkKitDocument(p.Kit, p.VaultUID); e != nil {
		return nil, e
	}
	b, e := s.session()
	if e != nil {
		return nil, e
	}
	document := string(p.Kit) // the SDK takes strings, which can't be wiped (see secure.go)
	existing, err := kits(ctx, b, p.VaultID)
	if err != nil {
		return nil, err
	}
	for _, k := range existing {
		if k.VaultUID != p.VaultUID {
			continue
		}
		addKit(r, []byte(k.Document))
		if subtle.ConstantTimeCompare([]byte(k.Document), p.Kit) == 1 {
			return KitSaveResult{ItemID: k.Item.ID, VaultID: k.Item.VaultID, SavedAt: k.SavedAt}, nil
		}
		return nil, newError(CodeVersionConflict,
			"1Password already holds another recovery kit for this vault ("+k.Item.ID+"); nothing was written")
	}
	saved := s.now().UTC().Format("2006-01-02T15:04:05Z")
	item := store.Item{
		Title:    "Vaulthalla recovery kit · " + p.VaultName,
		Category: store.CategorySecureNote,
		VaultID:  p.VaultID,
		Sections: []store.Section{{ID: SectionKit, Title: "Vaulthalla recovery kit"}},
		Fields: []store.Field{
			{ID: FieldKitFormat, Title: "Format", SectionID: SectionKit, Type: store.FieldText, Value: KitFormat},
			{ID: FieldKitVaultUID, Title: "Vault", SectionID: SectionKit, Type: store.FieldText, Value: p.VaultUID},
			{ID: FieldKitName, Title: "Vault name", SectionID: SectionKit, Type: store.FieldText, Value: p.VaultName},
			{ID: FieldKitSavedAt, Title: "Saved", SectionID: SectionKit, Type: store.FieldText, Value: saved},
			{ID: FieldKitDocument, Title: "Recovery kit", SectionID: SectionKit, Type: store.FieldConcealed, Value: document},
		},
		Notes: kitNotes(p.VaultName),
	}
	created, err := b.CreateItem(ctx, item)
	if err != nil {
		return nil, err
	}
	readBack, err := b.GetItem(ctx, p.VaultID, created.ID)
	if err != nil {
		return nil, err
	}
	stored, ok := parseKit(readBack)
	if ok {
		addKit(r, []byte(stored.Document))
	}
	if !ok || stored.VaultUID != p.VaultUID || subtle.ConstantTimeCompare([]byte(stored.Document), p.Kit) != 1 {
		return nil, newError(CodeVerifyFailed, "1Password's copy of the recovery kit doesn't match what was written")
	}
	return KitSaveResult{ItemID: stored.Item.ID, VaultID: p.VaultID, Created: true, Written: true, SavedAt: stored.SavedAt}, nil
}

// --- kits.list ---

type KitMeta struct {
	ItemID    string `json:"item_id"`
	VaultID   string `json:"vault_id"`
	Title     string `json:"title"`
	VaultUID  string `json:"vault_uid"`
	VaultName string `json:"vault_name"`
	SavedAt   string `json:"saved_at,omitempty"`
}

type KitsListResult struct {
	Kits []KitMeta `json:"kits"`
}

func (s *Server) kitsList(ctx context.Context, raw []byte, r *Redactor) (any, error) {
	var p listParams
	if e := decodeParams(raw, &p); e != nil {
		return nil, e
	}
	if e := validText("vault_id", p.VaultID, true); e != nil {
		return nil, e
	}
	b, e := s.session()
	if e != nil {
		return nil, e
	}
	all, err := kits(ctx, b, p.VaultID)
	if err != nil {
		return nil, err
	}
	res := KitsListResult{Kits: make([]KitMeta, 0, len(all))}
	for _, k := range all {
		addKit(r, []byte(k.Document))
		res.Kits = append(res.Kits, KitMeta{ItemID: k.Item.ID, VaultID: k.Item.VaultID, Title: k.Item.Title,
			VaultUID: k.VaultUID, VaultName: k.VaultName, SavedAt: k.SavedAt})
	}
	slices.SortFunc(res.Kits, func(a, b KitMeta) int {
		if c := strings.Compare(strings.ToLower(a.VaultName), strings.ToLower(b.VaultName)); c != 0 {
			return c
		}
		return strings.Compare(a.ItemID, b.ItemID)
	})
	return res, nil
}

// --- kit.reveal ---

type kitRevealParams struct {
	VaultID string `json:"vault_id"`
	ItemID  string `json:"item_id"`
}

// KitRevealResult carries the kit's seed; it encodes itself into a secureBuf (the document as `key_b64`).
type KitRevealResult struct {
	ItemID    string
	VaultID   string
	VaultUID  string
	VaultName string
	Document  []byte
}

func (k *KitRevealResult) appendJSON(buf *secureBuf) error {
	head := struct {
		ItemID    string `json:"item_id"`
		VaultID   string `json:"vault_id"`
		VaultUID  string `json:"vault_uid"`
		VaultName string `json:"vault_name"`
	}{k.ItemID, k.VaultID, k.VaultUID, k.VaultName}
	if err := buf.writeJSON(head); err != nil {
		return err
	}
	buf.b = buf.b[:len(buf.b)-1] // reopen the object
	buf.writeString(`,"key_b64":`)
	buf.writeBase64(k.Document)
	buf.writeByte('}')
	return nil
}

func (k *KitRevealResult) wipe() { wipe(k.Document) }

func (s *Server) kitReveal(ctx context.Context, raw []byte, r *Redactor) (any, error) {
	var p kitRevealParams
	if e := decodeParams(raw, &p); e != nil {
		return nil, e
	}
	if e := validText("vault_id", p.VaultID, true); e != nil {
		return nil, e
	}
	if e := validText("item_id", p.ItemID, true); e != nil {
		return nil, e
	}
	b, e := s.session()
	if e != nil {
		return nil, e
	}
	it, err := b.GetItem(ctx, p.VaultID, p.ItemID)
	if err != nil {
		return nil, err
	}
	k, ok := parseKit(it)
	if !ok {
		return nil, newError(CodeNotFound, fmt.Sprintf("item %s isn't a Vaulthalla recovery kit", p.ItemID))
	}
	addKit(r, []byte(k.Document))
	return &KitRevealResult{ItemID: it.ID, VaultID: it.VaultID, VaultUID: k.VaultUID, VaultName: k.VaultName,
		Document: []byte(k.Document)}, nil
}
