//go:build windows

package ossvc

import (
	"context"
	"log/slog"

	"github.com/AdguardTeam/golibs/osutil/executil"
	"github.com/kardianos/service"
)

// configureOSOptions defines additional settings of the service configuration
// on Windows.
func configureOSOptions(conf *service.Config) {
	conf.Option["LogOutput"] = true
	conf.Option["Restart"] = "always"
}

// chooseSystem is a no-op on Windows, because the kardianos/service package
// already supports the Windows service manager out of the box.
func chooseSystem(_ context.Context, _ *slog.Logger, _ executil.CommandConstructor) {
}

// reload is the Windows implementation of the Reload method.  A Windows
// service is restarted through the service manager, so a plain reload has no
// meaning here.
func (m *manager) reload(_ context.Context, _ ServiceName) (err error) {
	return nil
}
