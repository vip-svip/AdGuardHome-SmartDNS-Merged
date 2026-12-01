//go:build windows

package arpdb

import (
	"log/slog"

	"github.com/AdguardTeam/golibs/osutil/executil"
)

// newARPDB returns an [Empty] implementation on Windows.  The ARP table
// handling is only used by the DHCP server, which isn't supported on Windows.
func newARPDB(_ *slog.Logger, _ executil.CommandConstructor) (arp Interface) {
	return Empty{}
}
