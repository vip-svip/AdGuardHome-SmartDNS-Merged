//go:build windows

package aghnet

import (
	"context"
	"io"
	"log/slog"
	"syscall"

	"github.com/AdguardTeam/golibs/osutil/executil"
	"golang.org/x/sys/windows"
)

// closePortChecker closes c.  c must be non-nil.
func closePortChecker(c io.Closer) (err error) {
	return c.Close()
}

// isAddrInUse returns true if err is the Windows "address already in use"
// error.
func isAddrInUse(err syscall.Errno) (ok bool) {
	return err == windows.WSAEADDRINUSE
}

// canBindPrivilegedPorts returns true on Windows.
func canBindPrivilegedPorts(_ context.Context, _ *slog.Logger) (can bool, err error) {
	return true, nil
}

// ifaceHasStaticIP always returns false on Windows.
func ifaceHasStaticIP(
	_ context.Context,
	_ executil.CommandConstructor,
	_ string,
) (has bool, err error) {
	return false, nil
}

// ifaceSetStaticIP does nothing on Windows.
func ifaceSetStaticIP(
	_ context.Context,
	_ *slog.Logger,
	_ executil.CommandConstructor,
	_ string,
) (err error) {
	return nil
}
