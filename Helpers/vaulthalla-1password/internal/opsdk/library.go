package opsdk

import (
	"os"
	"path"

	"github.com/valkyrianlabs/vaulthalla-desktop/helpers/vaulthalla-1password/internal/store"
)

// OnePasswordTeamID is the Developer ID team that signs the 1Password app for Mac and its IPC library (AgileBits
// Inc., read from `codesign -dv --verbose=4 /Applications/1Password.app`).
const OnePasswordTeamID = "2BUA8C4S2C"

// libraryRequirement admits only code signed with a Developer ID Application certificate of 1Password's team.
// The helper runs with disable-library-validation (helper.entitlements), so this check is what keeps it from
// loading a library that someone put at 1Password's path.
const libraryRequirement = `anchor apple generic` +
	` and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */` +
	` and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */` +
	` and certificate leaf[subject.OU] = "` + OnePasswordTeamID + `"`

// libraryCandidates are the paths the SDK may dlopen, in its order (onepassword-sdk-go v0.4.1,
// internal/shared_lib_core.go, find1PasswordLibPath for darwin: the first that exists is loaded). Re-check this
// list whenever the SDK is upgraded.
func libraryCandidates(home string) []string {
	return []string{
		"/Applications/1Password.app/Contents/Frameworks/libop_sdk_ipc_client.dylib",
		path.Join(home, "Applications/1Password.app/Contents/Frameworks/libop_sdk_ipc_client.dylib"),
	}
}

// LibraryValidator checks the code signature of a library before it may be loaded.
type LibraryValidator interface {
	Validate(path string) error
}

// verifyLibrary validates every candidate that exists, so the one the SDK picks has passed, and so has any it
// could fall back to if the first disappears between this check and the SDK's own lookup. Any failure refuses
// the connection. With no candidate present it returns nil and the SDK reports the app as not installed.
func verifyLibrary(candidates []string, exists func(string) bool, v LibraryValidator) error {
	for _, p := range candidates {
		if !exists(p) {
			continue
		}
		if err := v.Validate(p); err != nil {
			return &store.UntrustedLibraryError{Path: p, Reason: err.Error()}
		}
	}
	return nil
}

func fileExists(p string) bool {
	_, err := os.Stat(p) // the SDK's own test
	return err == nil
}
