//go:build windows

package aghos

// setGroup is a no-op on Windows, which has no setgid(2) equivalent.  The
// supervisor is responsible for running the process with the right identity.
func setGroup(_ string) (err error) { return nil }

// setUser is a no-op on Windows, which has no setuid(2) equivalent.
func setUser(_ string) (err error) { return nil }
