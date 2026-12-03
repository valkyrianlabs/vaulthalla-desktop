package opsdk

import (
	"errors"
	"os"
	"testing"

	"github.com/valkyrianlabs/vaulthalla-desktop/helpers/vaulthalla-1password/internal/store"
)

// fakeValidator fails the paths in bad and records every path it was asked about.
type fakeValidator struct {
	bad     map[string]bool
	checked []string
}

func (f *fakeValidator) Validate(p string) error {
	f.checked = append(f.checked, p)
	if f.bad[p] {
		return errors.New("not signed by team")
	}
	return nil
}

func present(paths ...string) func(string) bool {
	set := map[string]bool{}
	for _, p := range paths {
		set[p] = true
	}
	return func(p string) bool { return set[p] }
}

// Worth: the helper's candidate list drifting from the SDK's would leave the library the SDK loads unchecked.
func TestLibraryCandidatesFollowTheSDK(t *testing.T) {
	got := libraryCandidates("/Users/u")
	want := []string{
		"/Applications/1Password.app/Contents/Frameworks/libop_sdk_ipc_client.dylib",
		"/Users/u/Applications/1Password.app/Contents/Frameworks/libop_sdk_ipc_client.dylib",
	}
	if len(got) != len(want) || got[0] != want[0] || got[1] != want[1] {
		t.Fatalf("candidates %q", got)
	}
}

// Worth: a library someone put at 1Password's path (the helper has disable-library-validation) must never load.
func TestVerifyLibraryRefusesTheLibraryTheSDKWouldLoad(t *testing.T) {
	c := libraryCandidates("/Users/u")
	v := &fakeValidator{bad: map[string]bool{c[0]: true}}
	err := verifyLibrary(c, present(c[0]), v)
	var untrusted *store.UntrustedLibraryError
	if !errors.As(err, &untrusted) || untrusted.Path != c[0] || untrusted.Reason != "not signed by team" {
		t.Fatalf("err = %v", err)
	}

	// Only the per-user copy present: the SDK falls back to it, so it is the one checked.
	v = &fakeValidator{bad: map[string]bool{c[1]: true}}
	if err := verifyLibrary(c, present(c[1]), v); !errors.As(err, &untrusted) || untrusted.Path != c[1] {
		t.Fatalf("fallback copy not refused: %v", err)
	}
}

// Worth: if the first copy vanished after the check, the SDK would load the second one unchecked.
func TestVerifyLibraryChecksEveryCopyTheSDKCouldPick(t *testing.T) {
	c := libraryCandidates("/Users/u")
	v := &fakeValidator{bad: map[string]bool{c[1]: true}}
	if err := verifyLibrary(c, present(c...), v); err == nil {
		t.Fatal("a bad fallback copy was accepted")
	}
	v = &fakeValidator{}
	if err := verifyLibrary(c, present(c...), v); err != nil || len(v.checked) != 2 {
		t.Fatalf("err %v, checked %q", err, v.checked)
	}
}

// Worth: with 1Password absent the SDK's own "not found" must still reach the user as app_not_installed.
func TestVerifyLibraryLeavesAMissingAppToTheSDK(t *testing.T) {
	v := &fakeValidator{}
	if err := verifyLibrary(libraryCandidates("/Users/u"), present(), v); err != nil || len(v.checked) != 0 {
		t.Fatalf("err %v, checked %q", err, v.checked)
	}
}

// Worth: proves the real SecStaticCode check accepts 1Password's library and rejects code from another team.
// Real boundary, opt-in: VH_INTEGRATION_TESTS=1.
func TestSignatureValidatorAgainstInstalledCode(t *testing.T) {
	if os.Getenv("VH_INTEGRATION_TESTS") != "1" {
		t.Skip("set VH_INTEGRATION_TESTS=1")
	}
	v := defaultValidator()
	if err := v.Validate("/bin/ls"); err == nil {
		t.Fatal("an Apple platform binary passed 1Password's requirement")
	}
	if err := v.Validate("/nonexistent/libop_sdk_ipc_client.dylib"); err == nil {
		t.Fatal("a missing file passed")
	}
	lib := libraryCandidates("")[0]
	if !fileExists(lib) {
		t.Skip("1Password isn't installed in /Applications")
	}
	if err := v.Validate(lib); err != nil {
		t.Fatalf("installed 1Password library refused: %v", err)
	}
}
