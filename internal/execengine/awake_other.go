//go:build !windows

package execengine

func newPlatformKeepAwakeBackend() keepAwakeBackend {
	return unsupportedKeepAwakeBackend{}
}
