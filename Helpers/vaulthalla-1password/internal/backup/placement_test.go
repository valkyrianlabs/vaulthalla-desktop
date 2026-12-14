package backup

import (
	"bytes"
	"context"
	"encoding/json"
	"reflect"
	"strings"
	"testing"

	"github.com/valkyrianlabs/vaulthalla-desktop/helpers/vaulthalla-1password/internal/store"
)

// One item per vault, however many nodes hold it (desktop#175): a core and its mirrors back up into the core's item,
// each mirror's own key checks (over its own vault id) and attestations recorded beside the keys, which are stored
// once and only by the core. Worth: catches a mirror that creates its own item again once the core's holds its keys, a
// mirror that adds a version to the core's item, creates it, or moves its current version (and so blocks the core's
// own key), a lagging mirror that rolls a record back or retires a version its core still needs, any write that changes
// stored key bytes, and an older per-node item that is changed, merged without matching keys, reported covered when it
// isn't, or blocks a backup when it merely holds other versions.

// The vault's placements in these tests: the core holds it as vault 42 on node-1 (testVault), its mirrors as vault 7
// on node-2 and vault 9 on node-3. Same key bytes, different vault ids, so different key checks.
const (
	coreNode, mirrorA, mirrorB         = "node-1", "node-2", "node-3"
	coreVault, vaultA, vaultB          = testVault, "7", "9"
	coreName, mirrorAName, mirrorBName = "Home Lab", "Offsite", "Cabin"
)

func pv(vault string, n int, k byte) ver {
	return ver{Version: n, Key: b64(key(k)), KeyCheck: kcFor(vault, n, k), Needed: true}
}

func canonical() map[string]any {
	return map[string]any{"node_id": coreNode, "node_name": coreName, "vault_uuid": coreVault, "vault_name": "Photos"}
}

// mirrorParams is a mirror's upsert: its own node, vault id and checks, and the canonical (core) placement.
func mirrorParams(vaultID, node, nodeName, vault string, current int, versions ...ver) map[string]any {
	return map[string]any{
		"vault_id": vaultID, "node_id": node, "node_name": nodeName, "vault_uuid": vault, "vault_name": "Photos",
		"versions": versions, "current_version": current, "canonical": canonical(),
	}
}

func (h *harness) list(vaultID string) []ItemMeta {
	h.t.Helper()
	var list ItemsListResult
	h.ok("items.list", map[string]string{"vault_id": vaultID}, &list)
	return list.Items
}

func placementOf(t *testing.T, it ItemMeta, node string) PlacementMeta {
	t.Helper()
	for _, p := range it.Placements {
		if p.NodeID == node {
			return p
		}
	}
	t.Fatalf("item has no placement for %s: %+v", node, it.Placements)
	return PlacementMeta{}
}

func TestCoreAndTwoMirrorsConvergeOnOneItem(t *testing.T) {
	for _, order := range [][]string{{coreNode, mirrorA, mirrorB}, {mirrorA, coreNode, mirrorB}, {mirrorB, mirrorA, coreNode}} {
		t.Run(strings.Join(order, ","), func(t *testing.T) {
			h, vaultID := connected(t)
			sync := map[string]func(){
				coreNode: func() { h.ok("item.upsert", upsertParams(vaultID, 2, v(2, 2), v(1, 1)), nil) },
				mirrorA: func() {
					h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 2, pv(vaultA, 2, 2), pv(vaultA, 1, 1)), nil)
				},
				mirrorB: func() {
					h.ok("item.upsert", mirrorParams(vaultID, mirrorB, mirrorBName, vaultB, 2, pv(vaultB, 2, 2), pv(vaultB, 1, 1)), nil)
				},
			}
			// A mirror that backs up before its core keeps its own item (nothing waits on the core); once the core's
			// item holds its keys, its next backup is recorded there and its own item is reconciled into it.
			for _, node := range order {
				sync[node]()
			}
			for _, node := range order {
				sync[node]()
			}
			var canon ItemMeta
			for _, it := range h.list(vaultID) {
				if it.NodeID == coreNode {
					canon = it
				}
			}
			for _, it := range h.list(vaultID) {
				if it.NodeID != coreNode {
					var res ReconcileResult
					h.ok("item.reconcile", map[string]any{"vault_id": vaultID, "item_id": canon.ItemID, "from_item_id": it.ItemID}, &res)
					if !res.Covered {
						t.Fatalf("an older mirror item isn't covered: %+v", res)
					}
				}
			}
			// Repeated syncs, in any order, write nothing more.
			writes := h.mem.Writes
			for _, node := range []string{mirrorB, coreNode, mirrorA} {
				sync[node]()
			}
			if h.mem.Writes != writes {
				t.Fatalf("a repeated sync wrote %d times", h.mem.Writes-writes)
			}
			items := h.list(vaultID)
			var it ItemMeta
			for _, i := range items {
				if i.NodeID == coreNode {
					it = i
				} else if len(i.Placements) != 0 {
					t.Fatalf("a mirror's own item records placements: %+v", i)
				}
			}
			if it.NodeID != coreNode || it.VaultUUID != coreVault || it.CurrentVersion != 2 || it.KeyCheck != kc(2, 2) ||
				len(it.Issues) != 0 || len(it.Placements) != 2 {
				t.Fatalf("canonical item %+v", it)
			}
			for _, m := range []struct{ node, vault string }{{mirrorA, vaultA}, {mirrorB, vaultB}} {
				p := placementOf(t, it, m.node)
				if p.VaultUUID != m.vault || p.CurrentVersion != 2 || p.KeyCheck != kcFor(m.vault, 2, 2) || len(p.Issues) != 0 ||
					len(p.Versions) != 2 || p.Versions[1].KeyCheck != kcFor(m.vault, 1, 1) || !reflect.DeepEqual(p.Needed, []int{2, 1}) {
					t.Fatalf("placement %+v", p)
				}
			}
		})
	}
}

func TestTheCoreFirstEndsWithOneItem(t *testing.T) {
	h, vaultID := connected(t)
	h.ok("item.upsert", upsertParams(vaultID, 2, v(2, 2), v(1, 1)), nil)
	var res UpsertResult
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 2, pv(vaultA, 2, 2), pv(vaultA, 1, 1)), &res)
	h.ok("item.upsert", mirrorParams(vaultID, mirrorB, mirrorBName, vaultB, 2, pv(vaultB, 2, 2), pv(vaultB, 1, 1)), nil)
	if !res.InCanonical || res.Created || res.CurrentVersion != 2 || res.KeyCheck != kcFor(vaultA, 2, 2) {
		t.Fatalf("result %+v", res)
	}
	if items := h.list(vaultID); len(items) != 1 || len(items[0].Placements) != 2 {
		t.Fatalf("%+v", items)
	}
}

// Finding 1 of the review: a mirror that backs up before its core never creates the core's item or writes under its
// identity; its keys go to its own item, as before #175.
func TestAMirrorBeforeItsCoreKeepsItsOwnItem(t *testing.T) {
	h, vaultID := connected(t)
	var res UpsertResult
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 1, pv(vaultA, 1, 1)), &res)
	// The result is the mirror's: what the app confirms to that node.
	if res.InCanonical || !res.Created || res.CurrentVersion != 1 || res.KeyCheck != kcFor(vaultA, 1, 1) {
		t.Fatalf("result %+v", res)
	}
	it := h.item(vaultID, res.ItemID)
	if field(t, it, SectionMeta, FieldNodeID) != mirrorA || field(t, it, SectionMeta, FieldVaultUUID) != vaultA {
		t.Fatalf("the mirror's keys were filed under another identity: %+v", it)
	}
	// The core then backs up into an item of its own, with its own attestation; the mirror's next backup is recorded
	// there, and its own item is left as it is.
	var core UpsertResult
	h.ok("item.upsert", upsertParams(vaultID, 1, attested(1, 1, 4, "Y29yZS1zaWc=")), &core)
	if !core.Created || core.ItemID == res.ItemID {
		t.Fatalf("core %+v", core)
	}
	before := h.item(vaultID, res.ItemID)
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 1, pv(vaultA, 1, 1)), &res)
	if !res.InCanonical || res.ItemID != core.ItemID {
		t.Fatalf("the mirror wasn't recorded in its core's item: %+v", res)
	}
	if after := h.item(vaultID, before.ID); !reflect.DeepEqual(before, after) {
		t.Fatal("the mirror's own item was changed")
	}
}

func TestRotationAndALaggingMirrorNeverRollBackOrRetire(t *testing.T) {
	h, vaultID := connected(t)
	h.ok("item.upsert", upsertParams(vaultID, 1, v(1, 1)), nil)
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 1, pv(vaultA, 1, 1)), nil)
	// The core rotates to v2 and no longer needs v1; the mirror hasn't applied the rotation yet and still needs v1.
	h.ok("item.upsert", upsertParams(vaultID, 2, v(2, 2)), nil)
	it := h.list(vaultID)[0]
	if it.CurrentVersion != 2 || it.Versions[1].Version != 1 || it.Versions[1].State != StateNeeded {
		t.Fatalf("core rotation retired a version its mirror needs: %+v", it.Versions)
	}
	// The lagging mirror syncs again with v1 current: the item stays on v2, nothing removed, nothing rewritten.
	var res UpsertResult
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 1, pv(vaultA, 1, 1)), &res)
	it = h.list(vaultID)[0]
	if res.Written || it.CurrentVersion != 2 || it.KeyCheck != kc(2, 2) || len(it.Versions) != 2 {
		t.Fatalf("a lagging mirror rolled the item back: %+v (%+v)", it, res)
	}
	// The mirror applies v2 and drops v1; the core's next backup may now retire v1 (kept, never removed).
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 2, pv(vaultA, 2, 2)), nil)
	h.ok("item.upsert", upsertParams(vaultID, 2, v(2, 2)), nil)
	it = h.list(vaultID)[0]
	if it.Versions[1].State != StateRetired || it.Versions[1].KeyCheck != kc(1, 1) {
		t.Fatalf("v1 after everyone moved on: %+v", it.Versions)
	}
	if p := placementOf(t, it, mirrorA); p.CurrentVersion != 2 || len(p.Versions) != 2 {
		t.Fatalf("mirror's record %+v", p)
	}
	// The core itself can't roll back either.
	h.fails("item.upsert", upsertParams(vaultID, 1, v(1, 1)), CodeVersionConflict)
}

// Finding 1 of the review: the item holds v1; a mirror ahead of it backs up v2. Before the fix its v2 joined the
// core's item and became current, so the core's real v2 (other bytes) could never be stored, nor its v1 again.
func TestAMirrorAheadOfItsCoreNeverTakesTheCoresNextVersion(t *testing.T) {
	h, vaultID := connected(t)
	var core UpsertResult
	h.ok("item.upsert", upsertParams(vaultID, 1, v(1, 1)), &core)
	before := h.item(vaultID, core.ItemID)
	var res UpsertResult
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 2, pv(vaultA, 2, 9), pv(vaultA, 1, 1)), &res)
	if res.InCanonical || res.ItemID == core.ItemID || res.CurrentVersion != 2 || res.KeyCheck != kcFor(vaultA, 2, 9) {
		t.Fatalf("result %+v", res)
	}
	if after := h.item(vaultID, core.ItemID); !reflect.DeepEqual(before, after) {
		t.Fatal("a mirror's backup changed its core's item")
	}
	// The core's own rotation is stored.
	h.ok("item.upsert", upsertParams(vaultID, 2, v(2, 2)), nil)
	// The two now disagree about v2: recording the mirror's item in the core's is refused, both left as they are.
	mirrorItem := h.item(vaultID, res.ItemID)
	h.fails("item.reconcile", map[string]any{"vault_id": vaultID, "item_id": core.ItemID, "from_item_id": res.ItemID}, CodeVersionConflict)
	if after := h.item(vaultID, res.ItemID); !reflect.DeepEqual(mirrorItem, after) {
		t.Fatal("the mirror's item was changed")
	}
	// And the mirror's next backup can't be recorded in the core's item either.
	h.fails("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 2, pv(vaultA, 2, 9), pv(vaultA, 1, 1)), CodeVersionConflict)
}

func TestAMirrorAheadOfItsCoreIsRecordedOnceTheCoreCatchesUp(t *testing.T) {
	h, vaultID := connected(t)
	var core UpsertResult
	h.ok("item.upsert", upsertParams(vaultID, 1, v(1, 1)), &core)
	var res UpsertResult
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 2, pv(vaultA, 2, 2), pv(vaultA, 1, 1)), &res)
	if res.InCanonical {
		t.Fatalf("%+v", res)
	}
	it := h.list(vaultID)
	if len(it) != 2 {
		t.Fatalf("want the core's item and the mirror's own: %+v", it)
	}
	// Until the core's item holds v2, the mirror's own item isn't covered and is left alone.
	var rec ReconcileResult
	h.ok("item.reconcile", map[string]any{"vault_id": vaultID, "item_id": core.ItemID, "from_item_id": res.ItemID}, &rec)
	if rec.Covered || rec.Written || !reflect.DeepEqual(rec.Missing, []int{2}) {
		t.Fatalf("%+v", rec)
	}
	h.ok("item.upsert", upsertParams(vaultID, 2, v(2, 2), v(1, 1)), nil)
	h.ok("item.reconcile", map[string]any{"vault_id": vaultID, "item_id": core.ItemID, "from_item_id": res.ItemID}, &rec)
	if !rec.Covered || !rec.Written {
		t.Fatalf("%+v", rec)
	}
	if p := placementOf(t, h.list(vaultID)[0], mirrorA); p.CurrentVersion != 2 || len(p.Versions) != 2 {
		t.Fatalf("%+v", p)
	}
}

// A mirror's record changes nothing in the item but its own section: not the item's states, keys or current version.
func TestAMirrorsWriteChangesOnlyItsRecord(t *testing.T) {
	h, vaultID := connected(t)
	var core UpsertResult
	h.ok("item.upsert", upsertParams(vaultID, 1, v(1, 1)), &core)
	h.ok("item.upsert", upsertParams(vaultID, 2, v(2, 2)), &core) // v1 retired: the core no longer needs it
	ours := func(it store.Item) []store.Field {
		var out []store.Field
		for _, f := range it.Fields {
			if !strings.HasPrefix(f.SectionID, placementSectionPrefix) {
				out = append(out, f)
			}
		}
		return out
	}
	before := ours(h.item(vaultID, core.ItemID))
	// The mirror still needs v1.
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 2, pv(vaultA, 2, 2), pv(vaultA, 1, 1)), nil)
	if after := ours(h.item(vaultID, core.ItemID)); !reflect.DeepEqual(before, after) {
		t.Fatalf("a mirror's write changed the core's fields:\n%+v\n%+v", before, after)
	}
	// Its own record says what it needs.
	p := placementOf(t, h.list(vaultID)[0], mirrorA)
	if p.Versions[0].State != StateCurrent || p.Versions[1].State != StateNeeded {
		t.Fatalf("%+v", p.Versions)
	}
	// The core's next backup keeps v1 as needed, for the mirror.
	h.ok("item.upsert", upsertParams(vaultID, 2, v(2, 2)), nil)
	if it := h.list(vaultID)[0]; it.Versions[1].State != StateNeeded {
		t.Fatalf("%+v", it.Versions)
	}
	// A mirror reporting an older current version than it recorded was reset: refused, as for the core.
	h.fails("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 1, pv(vaultA, 1, 1)), CodeVersionConflict)
}

func TestASameVersionConflictChangesNothing(t *testing.T) {
	h, vaultID := connected(t)
	var res UpsertResult
	h.ok("item.upsert", upsertParams(vaultID, 1, v(1, 1)), &res)
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 1, pv(vaultA, 1, 1)), nil)
	before := h.item(vaultID, res.ItemID)
	// A "mirror" whose v1 is another key: refused, whatever its own check says.
	h.fails("item.upsert", mirrorParams(vaultID, mirrorB, mirrorBName, vaultB, 1, pv(vaultB, 1, 9)), CodeVersionConflict)
	// A check over another vault id than the one the request names is refused before anything is read.
	bad := pv(vaultA, 1, 1)
	bad.KeyCheck = kcFor("8", 1, 1)
	p := mirrorParams(vaultID, mirrorA, mirrorAName, "8", 1, bad)
	p["vault_uuid"] = vaultA
	h.fails("item.upsert", p, CodeKeyCheckMismatch)
	if after := h.item(vaultID, res.ItemID); !reflect.DeepEqual(before, after) {
		t.Fatal("a refused request changed the item")
	}
}

func TestDifferentDestinationsAreNeverMerged(t *testing.T) {
	h, vaultID := connected(t)
	other := h.mem.AddVault("Vaulthalla Work")
	h.ok("item.upsert", upsertParams(vaultID, 1, v(1, 1)), nil)
	h.ok("item.upsert", mirrorParams(other.ID, mirrorA, mirrorAName, vaultA, 1, pv(vaultA, 1, 1)), nil)
	if a, b := h.list(vaultID), h.list(other.ID); len(a) != 1 || len(b) != 1 || len(a[0].Placements) != 0 ||
		len(b[0].Placements) != 0 || b[0].NodeID != mirrorA {
		t.Fatalf("destinations mixed: %+v / %+v", a, b)
	}
}

func TestRenamesKeepOneRecordPerNode(t *testing.T) {
	h, vaultID := connected(t)
	h.ok("item.upsert", upsertParams(vaultID, 1, v(1, 1)), nil)
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 1, pv(vaultA, 1, 1)), nil)
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, "Offsite (renamed)", vaultA, 1, pv(vaultA, 1, 1)), nil)
	it := h.list(vaultID)[0]
	if len(it.Placements) != 1 || it.Placements[0].NodeName != "Offsite (renamed)" {
		t.Fatalf("%+v", it.Placements)
	}
}

// A sync that races another one: 1Password refuses the stale write, the retry converges, no item or record is lost.
type racingBackend struct {
	*store.Memory
	race func()
}

func (r *racingBackend) PutItem(ctx context.Context, it store.Item) (store.Item, error) {
	if race := r.race; race != nil {
		r.race = nil
		race()
	}
	return r.Memory.PutItem(ctx, it)
}

type racingConnector struct{ b *racingBackend }

func (c racingConnector) Connect(context.Context, string) (store.Backend, error) { return c.b, nil }

func TestConcurrentSyncsDoNotDuplicateOrLoseRecords(t *testing.T) {
	h, vaultID := connected(t)
	h.ok("item.upsert", upsertParams(vaultID, 1, v(1, 1)), nil)
	racing := &racingBackend{Memory: h.mem}
	other := &Server{Connector: h.mem, Now: h.server.Now}
	racing.race = func() {
		// Another helper (another sync) records mirror B between this one's read and its write.
		line := `{"id":1,"op":"account.check","params":{"account":"Cooper"}}` + "\n"
		p, _ := json.Marshal(mirrorParams(vaultID, mirrorB, mirrorBName, vaultB, 1, pv(vaultB, 1, 1)))
		line += `{"id":2,"op":"item.upsert","params":` + string(p) + "}\n"
		var out bytes.Buffer
		if err := other.Serve(context.Background(), strings.NewReader(line), &out); err != nil || !strings.Contains(out.String(), `"id":2,"ok":true`) {
			t.Errorf("racing sync: %v %s", err, out.String())
		}
	}
	h.server.Connector, h.server.backend = racingConnector{racing}, racing
	h.fails("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 1, pv(vaultA, 1, 1)), CodeConcurrentModification)
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 1, pv(vaultA, 1, 1)), nil)
	items := h.list(vaultID)
	if len(items) != 1 || len(items[0].Placements) != 2 {
		t.Fatalf("after the race: %+v", items)
	}
}

// --- restore and attestations for a mirror ---

func TestRevealForAMirrorUsesItsOwnChecksAndAttestations(t *testing.T) {
	h, vaultID := connected(t)
	var res UpsertResult
	h.ok("item.upsert", upsertParams(vaultID, 2, attested(2, 2, 1, "Y29yZQ=="), v(1, 1)), &res)
	m2 := pv(vaultA, 2, 2)
	m2.Attestation = &Attestation{KeyID: 5, Signature: "bWlycm9y"}
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 2, m2, pv(vaultA, 1, 1)), nil)

	// The core is gone: the mirror's copy restores from the same item, as the mirror knows it.
	r := h.ok("item.reveal", map[string]any{"vault_id": vaultID, "item_id": res.ItemID, "node_id": mirrorA, "vault_uuid": vaultA}, nil)
	var got struct {
		NodeID         string `json:"node_id"`
		VaultUUID      string `json:"vault_uuid"`
		CurrentVersion int    `json:"current_version"`
		Versions       []struct {
			Version     int          `json:"version"`
			KeyCheck    string       `json:"key_check"`
			Attestation *Attestation `json:"attestation"`
			Key         string       `json:"key_b64"`
		} `json:"versions"`
	}
	if err := json.Unmarshal(r.Result, &got); err != nil {
		t.Fatal(err)
	}
	if got.NodeID != mirrorA || got.VaultUUID != vaultA || got.CurrentVersion != 2 || len(got.Versions) != 2 ||
		got.Versions[0].KeyCheck != kcFor(vaultA, 2, 2) || got.Versions[0].Attestation.KeyID != 5 ||
		got.Versions[0].Key != b64(key(2)) || got.Versions[1].Attestation != nil {
		t.Fatalf("revealed %+v", got)
	}
	// The core's reveal is unchanged.
	r = h.ok("item.reveal", map[string]any{"vault_id": vaultID, "item_id": res.ItemID}, nil)
	if !strings.Contains(string(r.Result), `"node_id":"node-1"`) || !strings.Contains(string(r.Result), kc(2, 2)) {
		t.Fatalf("core reveal %s", r.Result)
	}
	// A node the item doesn't record gets nothing.
	h.fails("item.reveal", map[string]any{"vault_id": vaultID, "item_id": res.ItemID, "node_id": mirrorB, "vault_uuid": vaultB}, CodeNotFound)

	// A hand-edited mirror check is an issue, and its key is never revealed under it.
	it := h.item(vaultID, res.ItemID)
	for i, f := range it.Fields {
		if strings.HasSuffix(f.ID, "_v2_check") && strings.HasPrefix(f.SectionID, placementSectionPrefix) {
			it.Fields[i].Value = kcFor(vaultA, 2, 3)
		}
	}
	h.mem.Put(it)
	if p := placementOf(t, h.list(vaultID)[0], mirrorA); len(p.Issues) == 0 {
		t.Fatal("a mirror check that doesn't match the key isn't an issue")
	}
	h.fails("item.reveal", map[string]any{"vault_id": vaultID, "item_id": res.ItemID, "node_id": mirrorA, "vault_uuid": vaultA,
		"versions": []int{2}}, CodeKeyCheckMismatch)
}

func TestAttestFillsAMirrorsRecordOnly(t *testing.T) {
	h, vaultID := connected(t)
	var res UpsertResult
	h.ok("item.upsert", upsertParams(vaultID, 1, v(1, 1)), &res)
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 1, pv(vaultA, 1, 1)), nil)
	sig := b64(bytes.Repeat([]byte{7}, 64))
	attest := func(vault, check string) map[string]any {
		return map[string]any{"vault_id": vaultID, "item_id": res.ItemID, "node_id": mirrorA, "vault_uuid": vault,
			"versions": []map[string]any{{"version": 1, "key_check": check, "attestation": map[string]any{"key_id": 6, "signature": sig}}}}
	}
	h.fails("item.attest", attest(vaultA, kc(1, 1)), CodeVersionConflict) // the core's check isn't the mirror's
	var out AttestResult
	h.ok("item.attest", attest(vaultA, kcFor(vaultA, 1, 1)), &out)
	if !out.Written || !reflect.DeepEqual(out.Stored, []int{1}) {
		t.Fatalf("%+v", out)
	}
	it := h.list(vaultID)[0]
	if it.Versions[0].Attestation != nil || placementOf(t, it, mirrorA).Versions[0].Attestation.KeyID != 6 {
		t.Fatalf("attestation landed on the wrong record: %+v", it)
	}
	h.ok("item.attest", attest(vaultA, kcFor(vaultA, 1, 1)), &out)
	if out.Written || !reflect.DeepEqual(out.Kept, []int{1}) {
		t.Fatalf("a well-formed attestation was replaced: %+v", out)
	}
	h.fails("item.attest", attest(vaultB, kcFor(vaultB, 1, 1)), CodeVersionConflict) // not recorded in the item
}

// --- older per-node items ---

// legacy writes the item an earlier Desktop made for the mirror on its own: one item per node.
func legacy(h *harness, vaultID string, current int, versions ...ver) string {
	h.t.Helper()
	var res UpsertResult
	h.ok("item.upsert", map[string]any{"vault_id": vaultID, "node_id": mirrorA, "node_name": mirrorAName,
		"vault_uuid": vaultA, "vault_name": "Photos", "versions": versions, "current_version": current}, &res)
	return res.ItemID
}

func TestReconcileRecordsAnOlderItemWithoutTouchingIt(t *testing.T) {
	h, vaultID := connected(t)
	var core UpsertResult
	h.ok("item.upsert", upsertParams(vaultID, 2, v(2, 2), v(1, 1)), &core)
	// The older mirror item: its v1 carries the mirror's attestation; the user added a note, a tag and a field.
	old1 := pv(vaultA, 1, 1)
	old1.Attestation = &Attestation{KeyID: 2, Signature: b64(bytes.Repeat([]byte{2}, 64))}
	from := legacy(h, vaultID, 2, pv(vaultA, 2, 2), old1)
	it := h.item(vaultID, from)
	it.Notes += "\nMy note."
	it.Tags = append(it.Tags, "mine")
	it.Fields = append(it.Fields, store.Field{ID: "own", Title: "own", SectionID: "extra", Type: store.FieldText, Value: "kept"})
	h.mem.Put(it)
	untouched := h.item(vaultID, from)

	var res ReconcileResult
	h.ok("item.reconcile", map[string]any{"vault_id": vaultID, "item_id": core.ItemID, "from_item_id": from}, &res)
	if !res.Covered || !res.Written || res.NodeID != mirrorA || res.VaultUUID != vaultA || len(res.Missing) != 0 {
		t.Fatalf("%+v", res)
	}
	if after := h.item(vaultID, from); !reflect.DeepEqual(untouched, after) {
		t.Fatal("the older item was changed")
	}
	items := h.list(vaultID)
	if len(items) != 2 {
		t.Fatalf("an item was removed: %d", len(items))
	}
	var canon ItemMeta
	for _, i := range items {
		if i.ItemID == core.ItemID {
			canon = i
		}
	}
	p := placementOf(t, canon, mirrorA)
	if len(p.Versions) != 2 || p.Versions[1].Attestation == nil || p.Versions[1].Attestation.KeyID != 2 || len(p.Issues) != 0 {
		t.Fatalf("the older item's attestation wasn't kept: %+v", p)
	}
	// Idempotent.
	h.ok("item.reconcile", map[string]any{"vault_id": vaultID, "item_id": core.ItemID, "from_item_id": from}, &res)
	if res.Written || !res.Covered {
		t.Fatalf("second reconcile %+v", res)
	}
}

// The sibling of finding 1 in item.reconcile: a version only the older item holds is never added to the core's item.
// The older item stays a separate backup, untouched, and isn't reported covered.
func TestReconcileNeverAddsAVersionToTheCoresItem(t *testing.T) {
	h, vaultID := connected(t)
	var core UpsertResult
	h.ok("item.upsert", upsertParams(vaultID, 3, v(3, 3), v(2, 2)), &core)
	before := h.item(vaultID, core.ItemID)
	from := legacy(h, vaultID, 2, pv(vaultA, 2, 2), pv(vaultA, 1, 1))
	var res ReconcileResult
	h.ok("item.reconcile", map[string]any{"vault_id": vaultID, "item_id": core.ItemID, "from_item_id": from}, &res)
	if res.Covered || res.Written || !reflect.DeepEqual(res.Missing, []int{1}) {
		t.Fatalf("%+v", res)
	}
	if after := h.item(vaultID, core.ItemID); !reflect.DeepEqual(before, after) {
		t.Fatal("the core's item was changed")
	}
}

func TestReconcileTakesANewerCurrentFromTheOlderItem(t *testing.T) {
	h, vaultID := connected(t)
	var core UpsertResult
	h.ok("item.upsert", upsertParams(vaultID, 1, v(1, 1)), &core)
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 1, pv(vaultA, 1, 1)), nil)
	// The mirror moved to v2 before the core backed it up: its own item holds it.
	var own UpsertResult
	h.ok("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 2, pv(vaultA, 2, 2), pv(vaultA, 1, 1)), &own)
	if own.InCanonical {
		t.Fatalf("%+v", own)
	}
	h.ok("item.upsert", upsertParams(vaultID, 2, v(2, 2), v(1, 1)), nil)
	var res ReconcileResult
	h.ok("item.reconcile", map[string]any{"vault_id": vaultID, "item_id": core.ItemID, "from_item_id": own.ItemID}, &res)
	p := placementOf(t, h.list(vaultID)[0], mirrorA)
	if !res.Covered || p.CurrentVersion != 2 || p.KeyCheck != kcFor(vaultA, 2, 2) || len(p.Issues) != 0 {
		t.Fatalf("%+v / %+v", res, p)
	}
}

func TestAmbiguousOlderItemsStayIntact(t *testing.T) {
	h, vaultID := connected(t)
	var core UpsertResult
	h.ok("item.upsert", upsertParams(vaultID, 2, v(2, 2)), &core)
	before := h.item(vaultID, core.ItemID)
	call := func(from string) map[string]any {
		return map[string]any{"vault_id": vaultID, "item_id": core.ItemID, "from_item_id": from}
	}
	// Another key under a shared version number: a diverged copy.
	diverged := legacy(h, vaultID, 2, pv(vaultA, 2, 9))
	h.fails("item.reconcile", call(diverged), CodeVersionConflict)
	// No version in common (finding 3 of the review): not a conflict, a separate older backup, left as it is.
	h2, vaultID2 := connected(t)
	var c2 UpsertResult
	h2.ok("item.upsert", upsertParams(vaultID2, 2, v(2, 2)), &c2)
	disjoint := legacy(h2, vaultID2, 1, pv(vaultA, 1, 1))
	var res ReconcileResult
	h2.ok("item.reconcile", map[string]any{"vault_id": vaultID2, "item_id": c2.ItemID, "from_item_id": disjoint}, &res)
	if res.Covered || res.Written || !reflect.DeepEqual(res.Missing, []int{1}) {
		t.Fatalf("%+v", res)
	}
	// An older item that looks damaged: left as it is, not covered, nothing written.
	damaged := legacy(h2, vaultID2, 2, pv(vaultA, 2, 2))
	dm := h2.item(vaultID2, damaged)
	for i, f := range dm.Fields {
		if f.ID == "v2_check" {
			dm.Fields[i].Value = kcFor(vaultA, 2, 5)
		}
	}
	h2.mem.Put(dm)
	h2.ok("item.reconcile", map[string]any{"vault_id": vaultID2, "item_id": c2.ItemID, "from_item_id": damaged}, &res)
	if res.Covered || res.Written || res.Reason == "" {
		t.Fatalf("%+v", res)
	}
	// The same item, or two backups of the same node's vault.
	h.fails("item.reconcile", call(core.ItemID), CodeBadRequest)
	if after := h.item(vaultID, core.ItemID); !reflect.DeepEqual(before, after) {
		t.Fatal("a refused reconcile changed the canonical item")
	}
}

func TestAPlacementNamingTheItemItselfIsAnIssue(t *testing.T) {
	h, vaultID := connected(t)
	var res UpsertResult
	h.ok("item.upsert", upsertParams(vaultID, 1, v(1, 1)), &res)
	it := h.item(vaultID, res.ItemID)
	writePlacement(&it, placement{Index: 1, NodeID: coreNode, NodeName: coreName, VaultUUID: coreVault, CurrentVersion: 1,
		Needed: []int{1}, Versions: map[int]placementVersion{1: {KeyCheck: kc(1, 1)}}})
	h.mem.Put(it)
	if items := h.list(vaultID); len(items[0].Issues) == 0 {
		t.Fatal("a record naming the item itself isn't an issue")
	}
	h.fails("item.upsert", mirrorParams(vaultID, mirrorA, mirrorAName, vaultA, 1, pv(vaultA, 1, 1)), CodeVersionConflict)
}

func TestACanonicalNamingTheRequestItselfIsAPlainUpsert(t *testing.T) {
	h, vaultID := connected(t)
	p := upsertParams(vaultID, 1, v(1, 1))
	p["canonical"] = canonical()
	var res UpsertResult
	h.ok("item.upsert", p, &res)
	if it := h.list(vaultID)[0]; len(it.Placements) != 0 || res.KeyCheck != kc(1, 1) {
		t.Fatalf("%+v", it)
	}
	p["canonical"] = map[string]any{"node_id": coreNode, "node_name": coreName, "vault_uuid": "x", "vault_name": "Photos"}
	h.fails("item.upsert", p, CodeBadRequest)
}
