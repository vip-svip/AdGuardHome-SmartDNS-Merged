//go:build windows

package aghos

import (
	"os"

	"golang.org/x/sys/windows"
)

// setRlimit is a no-op on Windows, which has no equivalent of setrlimit(2).
func setRlimit(_ uint64) (err error) { return nil }

// haveAdminRights returns true if the current process token is elevated.
func haveAdminRights() (bool, error) {
	t := windows.GetCurrentProcessToken()

	return t.IsElevated(), nil
}

// isOpenWrt always returns false on Windows.
func isOpenWrt() (ok bool) { return false }

// sendShutdownSignal does nothing on Windows.  The service manager and the
// console control handler deliver their own notifications.
func sendShutdownSignal(_ chan<- os.Signal) {}

// rootDir returns the empty string on Windows, since the concept of a single
// filesystem root doesn't exist.
func rootDir() (dir string) { return "" }
