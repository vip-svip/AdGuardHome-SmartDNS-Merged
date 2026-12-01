//go:build windows

package aghrenameio

import (
	"io/fs"
	"os"
	"path/filepath"
)

// pendingFile is the Windows implementation of [PendingFile].  It is backed by
// a temporary file in the destination directory plus a rename on close.
type pendingFile struct {
	file *os.File
	dest string
}

// type check
var _ PendingFile = (*pendingFile)(nil)

// Cleanup implements the [PendingFile] interface for *pendingFile.
func (f *pendingFile) Cleanup() (err error) {
	name := f.file.Name()

	closeErr := f.file.Close()
	removeErr := os.Remove(name)

	if closeErr != nil {
		return closeErr
	}

	return removeErr
}

// CloseReplace implements the [PendingFile] interface for *pendingFile.  It
// closes the temporary file and moves it over the destination.
func (f *pendingFile) CloseReplace() (err error) {
	if err = f.file.Close(); err != nil {
		return err
	}

	return os.Rename(f.file.Name(), f.dest)
}

// Write implements the [PendingFile] interface for *pendingFile.
func (f *pendingFile) Write(b []byte) (n int, err error) {
	return f.file.Write(b)
}

// newPendingFile creates a temporary file next to filePath and returns a
// [PendingFile] that replaces filePath on CloseReplace.
func newPendingFile(filePath string, _ fs.FileMode) (f PendingFile, err error) {
	dir, base := filepath.Split(filePath)

	file, err := os.CreateTemp(dir, "."+base+".tmp-*")
	if err != nil {
		// Don't wrap the error, because it's informative enough as is.
		return nil, err
	}

	return &pendingFile{
		file: file,
		dest: filePath,
	}, nil
}
