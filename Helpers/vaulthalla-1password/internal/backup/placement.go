package backup

import (
	"context"
	"fmt"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/valkyrianlabs/vaulthalla-desktop/helpers/vaulthalla-1password/internal/store"
)

// Placements: one item for a vault that more than one node holds (a server and its mirror).
//
// The item's own identifiers (vh_node_id, vh_vault_id, its key checks and attestations) stay those of the vault's
// core: the canonical placement. Each other node that holds the same vault (a mirror whose keys the app verified came
// from that core) gets a section of its own, "Mirror on <node>", recording what that node needs to restore its copy:
//
//	section vh_placement_<k>
//	  p<k>_node_id, p<k>_node_name, p<k>_vault_id   the node and its own numeric vault id (its key checks bind it)
//	  p<k>_key_version                              the node's current version when it last backed up
//	  p<k>_needed                                   the versions that node needs, comma-separated, newest first
//	  p<k>_backed_up_at                             when its record last changed
//	  p<k>_v<N>_check                               version N's key check over that node's vault id
//	  p<k>_v<N>_attest_key_id, p<k>_v<N>_attest_sig that node's attestation of version N, when it made one
//
// The key bytes are stored once, in the item's own "Key versions" section, and only the core's own backups put them
// there: a mirror is recorded only for versions the item already holds with the same bytes, and its record changes
// nothing else in the item. A mirror's versions the core's item lacks go to the mirror's own item (one item per node,
// as before), which item.reconcile records here once the core's item holds them all. A placement's key check is
// verified against the item's bytes under the placement's vault id whenever the item is read, so a placement can only
// ever name exactly the keys the item holds. Format stays vaulthalla-key-backup/1: an item without placement sections
// is exactly what earlier versions wrote, and earlier helpers keep the sections untouched (fields they don't own).
//
// The helper never decides that two nodes hold the same vault; the app does, from the nodes' own records (vault uid,
// each version's origin, the mirror relationship on both sides), and sends `canonical` only then. What the helper
// guarantees is that it never stores different key bytes under one version number, and that a mirror never takes a
// version number or the current-version slot of its core's item: a placement whose key differs from the item's fails
// with version_conflict and nothing is written.

const placementSectionPrefix = "vh_placement_"

var (
	placementSectionID = regexp.MustCompile(`^vh_placement_([1-9][0-9]{0,3})$`)
	placementVersionID = regexp.MustCompile(`^p([1-9][0-9]{0,3})_v([1-9][0-9]{0,9})_(check|attest_key_id|attest_sig)$`)
)

func placementSection(k int) string { return placementSectionPrefix + strconv.Itoa(k) }

func pField(k int, name string) string { return "p" + strconv.Itoa(k) + "_" + name }

func pVersionField(k, v int, suffix string) string {
	return "p" + strconv.Itoa(k) + "_v" + strconv.Itoa(v) + "_" + suffix
}

// placementVersion is what one placement records for a version: its own key check and attestation. The key itself is
// the item's.
type placementVersion struct {
	KeyCheck    string
	Attestation *Attestation
}

type placement struct {
	Index          int
	NodeID         string
	NodeName       string
	VaultUUID      string
	CurrentVersion int
	Needed         []int
	BackedUpAt     string
	Versions       map[int]placementVersion
	Issues         []string
}

func (pl placement) sortedVersions() []int {
	out := make([]int, 0, len(pl.Versions))
	for v := range pl.Versions {
		out = append(out, v)
	}
	sort.Sort(sort.Reverse(sort.IntSlice(out)))
	return out
}

func (pl placement) is(nodeID, vaultUUID string) bool {
	return pl.NodeID == nodeID && pl.VaultUUID == vaultUUID
}

// placement returns the item's record of (node id, vault id), nil when it has none.
func (p parsedItem) placement(nodeID, vaultUUID string) *placement {
	for i := range p.Placements {
		if p.Placements[i].is(nodeID, vaultUUID) {
			return &p.Placements[i]
		}
	}
	return nil
}

// neededElsewhere is every version a placement other than (nodeID, vaultUUID) still needs: never marked retired.
func (p parsedItem) neededElsewhere(nodeID, vaultUUID string) map[int]bool {
	out := map[int]bool{}
	for _, pl := range p.Placements {
		if pl.is(nodeID, vaultUUID) {
			continue
		}
		for _, v := range pl.Needed {
			out[v] = true
		}
	}
	return out
}

func parseVersionList(s string) ([]int, bool) {
	if strings.TrimSpace(s) == "" {
		return []int{}, true
	}
	var out []int
	for _, part := range strings.Split(s, ",") {
		n, err := strconv.Atoi(strings.TrimSpace(part))
		if err != nil || n < 1 {
			return nil, false
		}
		out = append(out, n)
	}
	sort.Sort(sort.Reverse(sort.IntSlice(out)))
	return slices.Compact(out), true
}

func formatVersionList(vs []int) string {
	sorted := append([]int(nil), vs...)
	sort.Sort(sort.Reverse(sort.IntSlice(sorted)))
	sorted = slices.Compact(sorted)
	parts := make([]string, len(sorted))
	for i, v := range sorted {
		parts[i] = strconv.Itoa(v)
	}
	return strings.Join(parts, ",")
}

// parsePlacements reads every placement section of a parsed item and checks each against the item's keys. Issues
// that make the item itself ambiguous (two records of one node's vault, a record of the item's own identity) go to the
// item; the rest stay with the placement.
func parsePlacements(p *parsedItem) {
	text := func(section, id string) string {
		f, _ := p.Item.Field(section, id)
		return f.Value
	}
	seen := map[string]bool{}
	for _, s := range p.Item.Sections {
		m := placementSectionID.FindStringSubmatch(s.ID)
		if m == nil {
			continue
		}
		k, _ := strconv.Atoi(m[1])
		pl := placement{Index: k, Versions: map[int]placementVersion{}}
		pl.NodeID, pl.NodeName = text(s.ID, pField(k, "node_id")), text(s.ID, pField(k, "node_name"))
		pl.VaultUUID, pl.BackedUpAt = text(s.ID, pField(k, "vault_id")), text(s.ID, pField(k, "backed_up_at"))
		if pl.NodeID == "" || pl.VaultUUID == "" {
			continue // an empty or hand-made section: not a placement
		}
		if n, err := strconv.Atoi(text(s.ID, pField(k, "key_version"))); err == nil && n > 0 {
			pl.CurrentVersion = n
		} else {
			pl.Issues = append(pl.Issues, "the key version field isn't a version number")
		}
		if needed, ok := parseVersionList(text(s.ID, pField(k, "needed"))); ok {
			pl.Needed = needed
		} else {
			pl.Issues = append(pl.Issues, "the needed versions field isn't a list of versions")
			pl.Needed = []int{}
		}
		for _, f := range p.Item.Fields {
			if f.SectionID != s.ID {
				continue
			}
			vm := placementVersionID.FindStringSubmatch(f.ID)
			if vm == nil || vm[1] != m[1] || vm[3] != "check" {
				continue
			}
			v, _ := strconv.Atoi(vm[2])
			pv := placementVersion{KeyCheck: f.Value}
			keyID := text(s.ID, pVersionField(k, v, "attest_key_id"))
			sig := text(s.ID, pVersionField(k, v, "attest_sig"))
			if id, err := strconv.ParseUint(keyID, 10, 32); err == nil && validKeyID(id) && sig != "" {
				pv.Attestation = &Attestation{KeyID: uint32(id), Signature: sig}
			}
			pl.Versions[v] = pv
		}
		identity := pl.NodeID + "\x00" + pl.VaultUUID
		switch {
		case pl.NodeID == p.NodeID && pl.VaultUUID == p.VaultUUID:
			p.Issues = append(p.Issues, "a mirror record names the item's own node and vault")
		case seen[identity]:
			p.Issues = append(p.Issues, "two mirror records name the same node and vault")
		}
		seen[identity] = true
		if !isVaultNumber(pl.VaultUUID) {
			pl.Issues = append(pl.Issues, "the mirror's vault id isn't a Vaulthalla vault number, so its key checks can't be verified")
		} else {
			for _, v := range pl.sortedVersions() {
				sv, held := p.Versions[v]
				switch {
				case !held:
					pl.Issues = append(pl.Issues, fmt.Sprintf("%s is recorded for the mirror but the item has no such key", versionField(v)))
				case !storedKeyCheckMatches(sv.Value, pl.VaultUUID, v, pl.Versions[v].KeyCheck):
					// The mirror's check, recomputed from the item's key under the mirror's vault id: a record that
					// names another key is never used for a restore.
					pl.Issues = append(pl.Issues, fmt.Sprintf("the mirror's %s check doesn't match the item's key", versionField(v)))
				}
			}
			if _, ok := pl.Versions[pl.CurrentVersion]; pl.CurrentVersion != 0 && !ok {
				pl.Issues = append(pl.Issues, fmt.Sprintf("the mirror's current version %s has no key check", versionField(pl.CurrentVersion)))
			}
		}
		p.Placements = append(p.Placements, pl)
	}
	sort.Slice(p.Placements, func(i, j int) bool { return p.Placements[i].Index < p.Placements[j].Index })
}

// PlacementMeta is what items.list says about one placement: no key values.
type PlacementMeta struct {
	NodeID         string        `json:"node_id"`
	NodeName       string        `json:"node_name"`
	VaultUUID      string        `json:"vault_uuid"`
	CurrentVersion int           `json:"current_version"`
	KeyCheck       string        `json:"key_check"`
	Needed         []int         `json:"needed"`
	Versions       []VersionMeta `json:"versions"`
	BackedUpAt     string        `json:"backed_up_at,omitempty"`
	Issues         []string      `json:"issues"`
}

// meta is the placement as listed: each version with the placement's own check and attestation, and its state for
// that node (current, needed by it, or retired for it; the item's own states are the core's).
func (pl placement) meta() PlacementMeta {
	m := PlacementMeta{NodeID: pl.NodeID, NodeName: pl.NodeName, VaultUUID: pl.VaultUUID,
		CurrentVersion: pl.CurrentVersion, KeyCheck: pl.Versions[pl.CurrentVersion].KeyCheck,
		Needed: append([]int{}, pl.Needed...), BackedUpAt: pl.BackedUpAt, Issues: append([]string{}, pl.Issues...),
		Versions: []VersionMeta{}}
	for _, v := range pl.sortedVersions() {
		pv := pl.Versions[v]
		state := StateRetired
		switch {
		case v == pl.CurrentVersion:
			state = StateCurrent
		case slices.Contains(pl.Needed, v):
			state = StateNeeded
		}
		m.Versions = append(m.Versions, VersionMeta{Version: v, KeyCheck: pv.KeyCheck, State: state,
			Attestation: pv.Attestation})
	}
	return m
}

// writePlacement replaces placement pl's section in the item: our fields regenerated in a fixed order, any other
// field the user added to the section kept after them.
func writePlacement(it *store.Item, pl placement) {
	sid := placementSection(pl.Index)
	it.Sections = ensureSection(it.Sections, sid, "Mirror on "+pl.NodeName)
	ours := func(id string) bool {
		for _, name := range []string{"node_id", "node_name", "vault_id", "key_version", "needed", "backed_up_at"} {
			if id == pField(pl.Index, name) {
				return true
			}
		}
		m := placementVersionID.FindStringSubmatch(id)
		return m != nil && m[1] == strconv.Itoa(pl.Index)
	}
	text := func(id, title, value string) store.Field {
		return store.Field{ID: id, Title: title, SectionID: sid, Type: store.FieldText, Value: value}
	}
	k := pl.Index
	section := []store.Field{
		text(pField(k, "node_id"), "node id", pl.NodeID),
		text(pField(k, "node_name"), "node", pl.NodeName),
		text(pField(k, "vault_id"), "vault id", pl.VaultUUID),
		text(pField(k, "key_version"), "key version", strconv.Itoa(pl.CurrentVersion)),
		text(pField(k, "needed"), "needed versions", formatVersionList(pl.Needed)),
		text(pField(k, "backed_up_at"), "backed up", pl.BackedUpAt),
	}
	for _, v := range pl.sortedVersions() {
		pv := pl.Versions[v]
		name := versionField(v)
		section = append(section, text(pVersionField(k, v, "check"), name+" key check", pv.KeyCheck))
		if pv.Attestation != nil {
			section = append(section,
				text(pVersionField(k, v, "attest_key_id"), name+" attestation key", strconv.FormatUint(uint64(pv.Attestation.KeyID), 10)),
				text(pVersionField(k, v, "attest_sig"), name+" attestation", pv.Attestation.Signature))
		}
	}
	replaceSection(it, sid, ours, section)
}

func nextPlacementIndex(p parsedItem) int {
	next := 1
	for _, s := range p.Item.Sections {
		if m := placementSectionID.FindStringSubmatch(s.ID); m != nil {
			if k, _ := strconv.Atoi(m[1]); k >= next {
				next = k + 1
			}
		}
	}
	return next
}

// --- item.upsert with `canonical` ---

// CanonicalRef names the placement whose item is the vault's one item (its core), when the request is for another
// placement of the same vault.
type CanonicalRef struct {
	NodeID    string `json:"node_id"`
	NodeName  string `json:"node_name"`
	VaultUUID string `json:"vault_uuid"`
	VaultName string `json:"vault_name"`
}

func (c *CanonicalRef) validate() *Error {
	for _, f := range []struct{ name, value string }{
		{"canonical.node_id", c.NodeID}, {"canonical.node_name", c.NodeName},
		{"canonical.vault_uuid", c.VaultUUID}, {"canonical.vault_name", c.VaultName},
	} {
		if e := validText(f.name, f.value, true); e != nil {
			return e
		}
	}
	if !isVaultNumber(c.VaultUUID) {
		return newError(CodeBadRequest, "canonical.vault_uuid must be the Vaulthalla vault's numeric id")
	}
	return nil
}

// placementUpsert records a mirror's backup in its vault's canonical item (the core's), when that item already holds
// every version the mirror sent, byte for byte: the mirror's section gets its own key checks and attestations, and
// nothing else in the item changes. Only the core's own upsert adds key versions to its item or moves its current
// version (finding 1 of the desktop#175 review: a mirror that could add a version, or raise the current one, could take
// a version number the core later needs for its own key).
//
// A version the canonical item holds with other bytes fails with version_conflict and nothing is written anywhere. When
// there is no canonical item yet, or it lacks a version the mirror sent (the core hasn't backed up yet, or the mirror is
// ahead of it), the mirror's keys go to the mirror's own item, exactly as a request without `canonical` would store
// them; item.reconcile records that item in the canonical one once the core's item holds all of its versions.
func (s *Server) placementUpsert(ctx context.Context, b store.Backend, p *UpsertParams, r *Redactor) (any, error) {
	canon := p.Canonical
	existing, err := findBackup(ctx, b, p.VaultID, canon.NodeID, canon.VaultUUID)
	if err != nil {
		return nil, err
	}
	if existing == nil {
		return s.ownUpsert(ctx, b, p, r)
	}
	desired, changed, held, merr := mergePlacement(existing, p, s.now(), r)
	if merr != nil {
		return nil, merr
	}
	if !held {
		return s.ownUpsert(ctx, b, p, r)
	}

	written := existing.Item
	if changed {
		if written, err = b.PutItem(ctx, desired); err != nil {
			return nil, err
		}
	}
	readBack, err := b.GetItem(ctx, p.VaultID, written.ID)
	if err != nil {
		return nil, err
	}
	stored, ok := parseItem(readBack)
	if !ok {
		return nil, newError(CodeVerifyFailed, "the item read back from 1Password has no Vaulthalla identifiers")
	}
	for _, v := range stored.Versions {
		r.add(v.Value)
	}
	pl, e := verifyPlacement(stored, *existing, p)
	if e != nil {
		return nil, e
	}
	meta := pl.meta()
	return UpsertResult{ItemID: stored.Item.ID, VaultID: stored.Item.VaultID, Created: false, Written: changed,
		CurrentVersion: pl.CurrentVersion, KeyCheck: meta.KeyCheck, StoredVersions: meta.Versions,
		UpdatedAt: timeString(stored.Item.UpdatedAt), InCanonical: true}, nil
}

// mergePlacement computes the canonical item with p's placement recorded. held is false (and nothing else is
// computed) when the item lacks a version p sent: p then belongs in its own node's item. changed is false when the item
// already says everything p says. Only the placement's own section is ever rewritten.
func mergePlacement(base *parsedItem, p *UpsertParams, now time.Time, r *Redactor) (store.Item, bool, bool, *Error) {
	if len(base.Issues) > 0 {
		return store.Item{}, false, false, newError(CodeVersionConflict,
			"1Password's item for this vault looks damaged ("+strings.Join(base.Issues, "; ")+"); nothing was written")
	}
	// The keys decide first: a shared version with other bytes is a real disagreement, wherever the keys would go.
	held := true
	for _, v := range p.Versions {
		sv, ok := base.Versions[v.Version]
		if !ok {
			held = false
			continue
		}
		r.add(sv.Value)
		if !sameKey(sv.Value, v.Key) {
			return store.Item{}, false, false, newError(CodeVersionConflict,
				fmt.Sprintf("1Password already holds a different key for version %d of this vault; nothing was written", v.Version))
		}
	}
	if !held {
		return store.Item{}, false, false, nil
	}
	old := base.placement(p.NodeID, p.VaultUUID)
	if old != nil {
		if len(old.Issues) > 0 {
			return store.Item{}, false, false, newError(CodeVersionConflict,
				"the item's record of this mirror looks damaged ("+strings.Join(old.Issues, "; ")+"); nothing was written")
		}
		for _, v := range p.Versions {
			if pv, ok := old.Versions[v.Version]; ok && pv.KeyCheck != v.KeyCheck {
				return store.Item{}, false, false, newError(CodeVersionConflict,
					fmt.Sprintf("version %d is recorded for this node with a different key check; nothing was written", v.Version))
			}
		}
		// As for an item's own current version: a node reporting an older one than it backed up was reset or restored
		// from an old copy.
		if old.CurrentVersion > p.CurrentVersion {
			return store.Item{}, false, false, newError(CodeVersionConflict, fmt.Sprintf(
				"1Password already records version %d as this node's current key, newer than %d; nothing was written",
				old.CurrentVersion, p.CurrentVersion))
		}
	}

	it := base.Item.Clone()
	before := it.Clone()
	// The placement's own record: its checks over its own vault id, its node's attestations (a newer one replaces a
	// stored one, as for the item's own versions; none sent keeps what is stored), the versions it needs.
	pl := placement{Index: nextPlacementIndex(*base), NodeID: p.NodeID, NodeName: p.NodeName, VaultUUID: p.VaultUUID,
		Versions: map[int]placementVersion{}}
	if old != nil {
		pl.Index, pl.BackedUpAt = old.Index, old.BackedUpAt
		for n, pv := range old.Versions {
			pl.Versions[n] = pv
		}
	}
	pl.CurrentVersion = p.CurrentVersion
	needs := map[int]bool{p.CurrentVersion: true}
	for _, v := range p.Versions {
		if v.Needed {
			needs[v.Version] = true
		}
	}
	for n := range needs {
		pl.Needed = append(pl.Needed, n)
	}
	for _, v := range p.Versions {
		pv := pl.Versions[v.Version]
		pv.KeyCheck = v.KeyCheck
		if v.Attestation != nil {
			pv.Attestation = v.Attestation
		}
		pl.Versions[v.Version] = pv
	}
	writePlacement(&it, pl)
	changed := !sameContent(before, it)
	if changed {
		pl.BackedUpAt = now.UTC().Format(time.RFC3339)
		writePlacement(&it, pl)
	}
	return it, changed, true, nil
}

// verifyPlacement checks the read-back item against a placement request: the canonical identity, the item's key bytes
// for every version sent, the placement's record of each with the check sent, that check recomputed from the item's key
// over the placement's vault id, and every key the item held before (`base`) still there unchanged.
func verifyPlacement(stored, base parsedItem, p *UpsertParams) (placement, *Error) {
	fail := func(what string) (placement, *Error) {
		return placement{}, newError(CodeVerifyFailed, "1Password's copy doesn't match what was written: "+what)
	}
	if stored.NodeID != p.Canonical.NodeID || stored.VaultUUID != p.Canonical.VaultUUID {
		return fail("identifiers")
	}
	if len(stored.Issues) > 0 {
		return fail(strings.Join(stored.Issues, "; "))
	}
	pl := stored.placement(p.NodeID, p.VaultUUID)
	if pl == nil {
		return fail("the mirror's record is missing")
	}
	if len(pl.Issues) > 0 {
		return fail(strings.Join(pl.Issues, "; "))
	}
	for _, v := range p.Versions {
		sv, ok := stored.Versions[v.Version]
		if !ok || !sameKey(sv.Value, v.Key) {
			return fail(versionField(v.Version) + " differs")
		}
		pv, ok := pl.Versions[v.Version]
		if !ok || pv.KeyCheck != v.KeyCheck || !storedKeyCheckMatches(sv.Value, p.VaultUUID, v.Version, pv.KeyCheck) {
			return fail("the mirror's " + versionField(v.Version) + " check differs")
		}
		if v.Attestation != nil && !pv.Attestation.equal(v.Attestation) {
			return fail("the mirror's " + versionField(v.Version) + " attestation differs")
		}
	}
	for _, n := range stored.sortedVersions() {
		sv := stored.Versions[n]
		if !storedKeyCheckMatches(sv.Value, stored.VaultUUID, n, sv.KeyCheck) {
			return fail(versionField(n) + " doesn't match its key check")
		}
	}
	for n, bv := range base.Versions {
		if sv, ok := stored.Versions[n]; !ok || sv.Value != bv.Value || sv.KeyCheck != bv.KeyCheck {
			return fail(versionField(n) + " changed")
		}
	}
	if pl.CurrentVersion != p.CurrentVersion || stored.CurrentVersion < base.CurrentVersion {
		return fail("current version")
	}
	return *pl, nil
}
