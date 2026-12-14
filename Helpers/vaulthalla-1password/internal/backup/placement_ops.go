package backup

import (
	"context"
	"encoding/base64"
	"fmt"
	"strings"

	"github.com/valkyrianlabs/vaulthalla-desktop/helpers/vaulthalla-1password/internal/store"
)

// --- item.reveal for a placement ---

// revealPlacement returns the item's keys as the placement (node id, vault id) restores them: each version the
// placement recorded, with its own key check and attestation. Every check is recomputed from the item's key over the
// placement's vault id first; a key that isn't what the placement's check says is never returned.
func revealPlacement(parsed parsedItem, p revealParams, r *Redactor) (any, error) {
	if e := validText("node_id", p.NodeID, true); e != nil {
		return nil, e
	}
	if e := validText("vault_uuid", p.VaultUUID, true); e != nil {
		return nil, e
	}
	pl := parsed.placement(p.NodeID, p.VaultUUID)
	if pl == nil {
		return nil, newError(CodeNotFound, "the item records no backup of that node's vault")
	}
	versions := p.Versions
	if len(versions) == 0 {
		versions = pl.sortedVersions()
	}
	res := &RevealResult{ItemID: parsed.Item.ID, VaultID: parsed.Item.VaultID, NodeID: pl.NodeID,
		VaultUUID: pl.VaultUUID, CurrentVersion: pl.CurrentVersion}
	for _, v := range versions {
		pv, recorded := pl.Versions[v]
		sv, held := parsed.Versions[v]
		if !recorded || !held {
			res.wipe()
			return nil, newError(CodeNotFound, fmt.Sprintf("the item records no key version %d for that node", v))
		}
		r.add(sv.Value)
		key, err := base64.StdEncoding.DecodeString(sv.Value)
		if err != nil || len(key) == 0 {
			wipe(key)
			res.wipe()
			return nil, newError(CodeVerifyFailed, fmt.Sprintf("stored version %d isn't a base64 key", v))
		}
		if !keyCheckMatches(key, pl.VaultUUID, v, pv.KeyCheck) || !keyCheckMatches(key, parsed.VaultUUID, v, sv.KeyCheck) {
			wipe(key)
			res.wipe()
			return nil, newError(CodeKeyCheckMismatch, fmt.Sprintf("stored version %d doesn't match its key check", v))
		}
		res.Versions = append(res.Versions, RevealedVersion{Version: v, KeyCheck: pv.KeyCheck, State: sv.State,
			Attestation: pv.Attestation, Key: key})
	}
	return res, nil
}

// --- item.attest for a placement ---

// attestPlacement adds a placement's node's attestations to versions the placement recorded, metadata only, by
// the same rules as the item's own (attest.go): all or nothing, a well-formed stored attestation kept.
func (s *Server) attestPlacement(ctx context.Context, b store.Backend, it store.Item, parsed parsedItem,
	p attestParams, r *Redactor) (any, error) {
	pl := parsed.placement(p.NodeID, p.VaultUUID)
	if pl == nil {
		return nil, newError(CodeVersionConflict, "that item backs up another node or vault; nothing was written")
	}
	updated := *pl
	updated.Versions = map[int]placementVersion{}
	for n, pv := range pl.Versions {
		updated.Versions[n] = pv
	}
	var stored, kept []int
	for _, v := range p.Versions {
		pv, ok := pl.Versions[v.Version]
		if !ok {
			return nil, newError(CodeNotFound, fmt.Sprintf("the item records no key version %d for that node; nothing was written", v.Version))
		}
		if pv.KeyCheck != v.KeyCheck {
			return nil, newError(CodeVersionConflict,
				fmt.Sprintf("version %d is recorded for that node with a different key check; nothing was written", v.Version))
		}
		if pv.Attestation.wellFormed() {
			kept = append(kept, v.Version)
			continue
		}
		pv.Attestation = v.Attestation
		updated.Versions[v.Version] = pv
		stored = append(stored, v.Version)
	}
	written := it
	if len(stored) > 0 {
		desired := it.Clone()
		writePlacement(&desired, updated)
		var err error
		if written, err = b.PutItem(ctx, desired); err != nil {
			return nil, err
		}
	}
	readBack, err := b.GetItem(ctx, p.VaultID, written.ID)
	if err != nil {
		return nil, err
	}
	after, ok := parseItem(readBack)
	if !ok {
		return nil, newError(CodeVerifyFailed, "the item read back from 1Password has no Vaulthalla identifiers")
	}
	for _, sv := range after.Versions {
		r.add(sv.Value)
	}
	fail := func(what string) (any, error) {
		return nil, newError(CodeVerifyFailed, "1Password's copy doesn't match what was written: "+what)
	}
	if after.NodeID != parsed.NodeID || after.VaultUUID != parsed.VaultUUID || after.CurrentVersion != parsed.CurrentVersion ||
		len(after.Versions) != len(parsed.Versions) {
		return fail("identifiers or key versions")
	}
	for n, sv := range parsed.Versions {
		if a, ok := after.Versions[n]; !ok || a.Value != sv.Value || a.KeyCheck != sv.KeyCheck || a.State != sv.State {
			return fail(versionField(n) + " changed")
		}
	}
	got := after.placement(p.NodeID, p.VaultUUID)
	if got == nil || len(got.Versions) != len(pl.Versions) {
		return fail("the mirror's record")
	}
	for n, want := range updated.Versions {
		if g, ok := got.Versions[n]; !ok || g.KeyCheck != want.KeyCheck || !g.Attestation.equal(want.Attestation) {
			return fail("the mirror's " + versionField(n))
		}
	}
	return AttestResult{ItemID: after.Item.ID, VaultID: after.Item.VaultID, Written: len(stored) > 0,
		Stored: nonNil(stored), Kept: nonNil(kept), StoredVersions: got.meta().Versions,
		UpdatedAt: timeString(after.Item.UpdatedAt)}, nil
}

// --- item.reconcile ---
//
// Records an older item that backs up one node's copy of a vault on its own (one item per node: what earlier versions
// wrote, and where a mirror's keys still go while its core's item lacks some of them) in the vault's canonical item,
// so the canonical item covers it: that node's key checks and attestations, for keys the canonical item already holds.
// The app sends it only for a node whose copy it verified is the same vault as the canonical item's. The helper checks
// the keys themselves, and never adds a key version to the canonical item (only the core's own upsert does):
//
//   - a version both items hold with different bytes, or one the canonical item records for that node under another
//     check, fails with version_conflict, nothing written: a real disagreement;
//   - an older item the canonical item doesn't hold every version of (it is ahead of the core's item, or holds a version
//     the core never backed up, or shares none with it) is left as it is and nothing is written: `covered: false`, with
//     the versions the canonical item lacks in `missing`. It stays a separate backup; a later reconcile records it once
//     the canonical item holds them all;
//   - an older item that looks damaged is left as it is (`covered: false`, `reason`), nothing written.
//
// The older item is never changed, archived or deleted. `covered: true` means every version it holds is in the
// canonical item byte for byte with that node's check, so the app may suggest archiving it in 1Password, which the
// person does.

type reconcileParams struct {
	VaultID    string `json:"vault_id"`
	ItemID     string `json:"item_id"`
	FromItemID string `json:"from_item_id"`
}

// ReconcileResult: what the canonical item holds for the older item's node afterwards, read back. Covered is true
// only when every version of the older item is in the canonical item with the same key and the node's check.
type ReconcileResult struct {
	ItemID     string `json:"item_id"`
	VaultID    string `json:"vault_id"`
	FromItemID string `json:"from_item_id"`
	Written    bool   `json:"written"`
	Covered    bool   `json:"covered"`
	// Versions of the older item the canonical item doesn't hold (nothing was written when non-empty).
	Missing []int `json:"missing"`
	// Why the older item wasn't recorded, when Covered is false.
	Reason         string        `json:"reason,omitempty"`
	NodeID         string        `json:"node_id"`
	VaultUUID      string        `json:"vault_uuid"`
	StoredVersions []VersionMeta `json:"stored_versions"`
	UpdatedAt      string        `json:"updated_at,omitempty"`
}

func (s *Server) itemReconcile(ctx context.Context, raw []byte, r *Redactor) (any, error) {
	var p reconcileParams
	if e := decodeParams(raw, &p); e != nil {
		return nil, e
	}
	for _, f := range []struct{ name, value string }{{"vault_id", p.VaultID}, {"item_id", p.ItemID}, {"from_item_id", p.FromItemID}} {
		if e := validText(f.name, f.value, true); e != nil {
			return nil, e
		}
	}
	if p.ItemID == p.FromItemID {
		return nil, newError(CodeBadRequest, "item_id and from_item_id are the same item")
	}
	b, e := s.session()
	if e != nil {
		return nil, e
	}
	read := func(id string) (parsedItem, error) {
		it, err := b.GetItem(ctx, p.VaultID, id)
		if err != nil {
			return parsedItem{}, err
		}
		parsed, ok := parseItem(it)
		if !ok {
			return parsedItem{}, newError(CodeNotFound, "that item isn't a Vaulthalla key backup")
		}
		for _, sv := range parsed.Versions {
			r.add(sv.Value)
		}
		return parsed, nil
	}
	canon, err := read(p.ItemID)
	if err != nil {
		return nil, err
	}
	from, err := read(p.FromItemID)
	if err != nil {
		return nil, err
	}
	refuse := func(code, why string) (any, error) {
		return nil, newError(code, why+"; nothing was written")
	}
	switch {
	case len(canon.Issues) > 0:
		return refuse(CodeVersionConflict, "the canonical item looks damaged ("+strings.Join(canon.Issues, "; ")+")")
	case len(from.Placements) > 0:
		return refuse(CodeBadRequest, "the older item records other nodes itself")
	case from.NodeID == canon.NodeID && from.VaultUUID == canon.VaultUUID:
		return refuse(CodeBadRequest, "both items back up the same node's vault")
	case len(from.Versions) == 0:
		return refuse(CodeBadRequest, "the older item holds no key versions")
	}
	notCovered := func(missing []int, reason string) (any, error) {
		return ReconcileResult{ItemID: canon.Item.ID, VaultID: canon.Item.VaultID, FromItemID: p.FromItemID,
			Missing: nonNil(missing), Reason: reason, NodeID: from.NodeID, VaultUUID: from.VaultUUID,
			StoredVersions: []VersionMeta{}}, nil
	}
	if len(from.Issues) > 0 {
		return notCovered(nil, "the older item looks damaged ("+strings.Join(from.Issues, "; ")+")")
	}
	// The keys decide: a shared version with other bytes is a disagreement; a version only the older item holds keeps it
	// a separate backup.
	var missing []int
	for _, n := range from.sortedVersions() {
		cv, ok := canon.Versions[n]
		if !ok {
			missing = append(missing, n)
			continue
		}
		if !sameKeyText(cv.Value, from.Versions[n].Value) {
			return refuse(CodeVersionConflict, fmt.Sprintf("the two items hold different keys for version %d", n))
		}
	}
	old := canon.placement(from.NodeID, from.VaultUUID)
	if old != nil {
		if len(old.Issues) > 0 {
			return refuse(CodeVersionConflict, "the canonical item's record of that node looks damaged ("+strings.Join(old.Issues, "; ")+")")
		}
		for n, fv := range from.Versions {
			if pv, ok := old.Versions[n]; ok && pv.KeyCheck != fv.KeyCheck {
				return refuse(CodeVersionConflict, fmt.Sprintf("version %d is recorded for that node with a different key check", n))
			}
		}
	}
	if len(missing) > 0 {
		return notCovered(missing, "the vault's item doesn't hold every key version the older item holds")
	}

	// The node's record: the older item's checks and attestations added where it has none; its current and needed
	// versions taken from the older item when it is newer than the record.
	it := canon.Item.Clone()
	before := it.Clone()
	pl := placement{Index: nextPlacementIndex(canon), NodeID: from.NodeID, NodeName: from.NodeName,
		VaultUUID: from.VaultUUID, Versions: map[int]placementVersion{}}
	if old != nil {
		pl = *old
		pl.Versions = map[int]placementVersion{}
		for n, pv := range old.Versions {
			pl.Versions[n] = pv
		}
	}
	if old == nil || from.CurrentVersion > old.CurrentVersion {
		pl.CurrentVersion, pl.BackedUpAt, pl.Needed = from.CurrentVersion, from.BackedUpAt, nil
		for n, fv := range from.Versions {
			if n == from.CurrentVersion || fv.State == StateCurrent || fv.State == StateNeeded {
				pl.Needed = append(pl.Needed, n)
			}
		}
	}
	for n, fv := range from.Versions {
		pv, ok := pl.Versions[n]
		if !ok {
			pv = placementVersion{KeyCheck: fv.KeyCheck}
		}
		if !pv.Attestation.wellFormed() && fv.Attestation.wellFormed() {
			pv.Attestation = fv.Attestation
		}
		pl.Versions[n] = pv
	}
	writePlacement(&it, pl)
	written := canon.Item
	changed := !sameContent(before, it)
	if changed {
		if written, err = b.PutItem(ctx, it); err != nil {
			return nil, err
		}
	}

	readBack, err := b.GetItem(ctx, p.VaultID, written.ID)
	if err != nil {
		return nil, err
	}
	after, ok := parseItem(readBack)
	if !ok {
		return nil, newError(CodeVerifyFailed, "the item read back from 1Password has no Vaulthalla identifiers")
	}
	for _, sv := range after.Versions {
		r.add(sv.Value)
	}
	fail := func(what string) (any, error) {
		return nil, newError(CodeVerifyFailed, "1Password's copy doesn't match what was written: "+what)
	}
	if after.NodeID != canon.NodeID || after.VaultUUID != canon.VaultUUID || after.CurrentVersion != canon.CurrentVersion ||
		len(after.Issues) > 0 || len(after.Versions) != len(canon.Versions) {
		return fail("identifiers, current version or key versions")
	}
	for n, sv := range canon.Versions {
		if a, ok := after.Versions[n]; !ok || a.Value != sv.Value || a.KeyCheck != sv.KeyCheck || a.State != sv.State {
			return fail(versionField(n) + " changed")
		}
	}
	got := after.placement(from.NodeID, from.VaultUUID)
	if got == nil || len(got.Issues) > 0 {
		return fail("the node's record")
	}
	// Coverage, by the keys: every version of the older item, same bytes, with the node's check over its vault id.
	for n, fv := range from.Versions {
		sv, ok := after.Versions[n]
		pv, recorded := got.Versions[n]
		if !ok || !recorded || !sameKeyText(sv.Value, fv.Value) || pv.KeyCheck != fv.KeyCheck ||
			!storedKeyCheckMatches(sv.Value, from.VaultUUID, n, pv.KeyCheck) {
			return fail(versionField(n) + " isn't covered")
		}
	}
	return ReconcileResult{ItemID: after.Item.ID, VaultID: after.Item.VaultID, FromItemID: p.FromItemID,
		Written: changed, Covered: true, Missing: []int{}, NodeID: got.NodeID, VaultUUID: got.VaultUUID,
		StoredVersions: got.meta().Versions, UpdatedAt: timeString(after.Item.UpdatedAt)}, nil
}
