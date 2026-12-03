//go:build !(darwin && cgo)

package opsdk

import "errors"

// Without cgo on macOS the SDK can't load 1Password's library either; refuse rather than skip the check.
type refuseValidator struct{}

func (refuseValidator) Validate(string) error {
	return errors.New("code signatures can't be checked in this build (needs macOS and cgo)")
}

func defaultValidator() LibraryValidator { return refuseValidator{} }
