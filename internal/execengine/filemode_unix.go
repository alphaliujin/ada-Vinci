//go:build unix

package execengine

import "io/fs"

func fileModeString(fm fs.FileMode) string { return fm.String() }
