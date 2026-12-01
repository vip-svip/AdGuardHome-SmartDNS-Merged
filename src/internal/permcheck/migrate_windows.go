//go:build windows

package permcheck

import (
	"context"
	"log/slog"
)

// needsMigration is the Windows-specific implementation of [NeedsMigration].
// ACL-based permissions are managed by the installer, so nothing to migrate.
func needsMigration(_ context.Context, _ *slog.Logger, _, _ string) (ok bool) {
	return false
}

// migrate is the Windows-specific implementation of [Migrate].  It does
// nothing, since the installer sets the ACLs once.
func migrate(
	_ context.Context,
	_ *slog.Logger,
	_ string,
	_ string,
	_ string,
	_ string,
	_ string,
) {
}
