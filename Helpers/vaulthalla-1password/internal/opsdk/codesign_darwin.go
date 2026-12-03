//go:build darwin && cgo

package opsdk

/*
#cgo LDFLAGS: -framework Security -framework CoreFoundation
#include <Security/Security.h>
#include <stdlib.h>
#include <string.h>

// vh_check_code validates the code signature at path against a requirement string, strictly and for every
// architecture. On failure *message (if set) is a CFString the caller releases.
static OSStatus vh_check_code(const char *path, const char *req, CFStringRef *message) {
	*message = NULL;
	CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
	if (url == NULL) return errSecParam;
	SecStaticCodeRef code = NULL;
	OSStatus status = SecStaticCodeCreateWithPath(url, kSecCSDefaultFlags, &code);
	CFRelease(url);
	if (status != errSecSuccess) {
		*message = SecCopyErrorMessageString(status, NULL);
		return status;
	}
	CFStringRef reqString = CFStringCreateWithCString(NULL, req, kCFStringEncodingUTF8);
	SecRequirementRef requirement = NULL;
	status = SecRequirementCreateWithString(reqString, kSecCSDefaultFlags, &requirement);
	CFRelease(reqString);
	if (status == errSecSuccess) {
		status = SecStaticCodeCheckValidity(code, kSecCSStrictValidate | kSecCSCheckAllArchitectures, requirement);
		CFRelease(requirement);
	}
	CFRelease(code);
	if (status != errSecSuccess) *message = SecCopyErrorMessageString(status, NULL);
	return status;
}

static int vh_cfstring_copy(CFStringRef s, char *buf, CFIndex size) {
	return CFStringGetCString(s, buf, size, kCFStringEncodingUTF8) ? 1 : 0;
}
*/
import "C"

import (
	"fmt"
	"unsafe"
)

// signatureValidator checks a file with SecStaticCode against a code requirement.
type signatureValidator struct {
	requirement string
}

func (v signatureValidator) Validate(path string) error {
	cPath := C.CString(path)
	defer C.free(unsafe.Pointer(cPath))
	cReq := C.CString(v.requirement)
	defer C.free(unsafe.Pointer(cReq))
	var message C.CFStringRef
	status := C.vh_check_code(cPath, cReq, &message)
	if status == C.errSecSuccess {
		return nil
	}
	text := ""
	if message != 0 {
		var buf [256]C.char
		if C.vh_cfstring_copy(message, &buf[0], C.CFIndex(len(buf))) != 0 {
			text = C.GoString(&buf[0])
		}
		C.CFRelease(C.CFTypeRef(message))
	}
	if text == "" {
		return fmt.Errorf("code signature check failed (OSStatus %d)", int32(status))
	}
	return fmt.Errorf("code signature check failed: %s (OSStatus %d)", text, int32(status))
}

func defaultValidator() LibraryValidator { return signatureValidator{requirement: libraryRequirement} }
