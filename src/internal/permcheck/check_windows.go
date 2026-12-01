//go:build windows

package permcheck

import (
	"context"
	"log/slog"
)

// check is the Windows-specific implementation of [Check].  Windows uses ACLs
// rather than POSIX permission bits, so there is nothing meaningful to report
// here.
func check(
	_ context.Context,
	l *slog.Logger,
	_ string,
	_ string,
	_ string,
	_ string,
	_ string,
) {
	l.Debug("permission check skipped on windows")
}
