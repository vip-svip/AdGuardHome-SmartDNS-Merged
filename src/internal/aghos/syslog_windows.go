//go:build windows

package aghos

// configureSyslog is a no-op on Windows, which has no syslog daemon.  The log
// stays on stderr, which the service supervisor redirects to a file.
func configureSyslog(_ string) (err error) { return nil }
