package main

import (
	"errors"
	"regexp"
	"strings"
)

const (
	machineTokenHashesHeader = "X-Ada-Machine-Token-Hashes"
	maxMachineTokenHashes    = 256
)

var errInvalidMachineTokenHashes = errors.New("relay: 机器 token 哈希列表非法")

var machineTokenHashPattern = regexp.MustCompile(`^[0-9a-f]{64}$`)

// parseMachineTokenHashes 解析发现请求头（可多值、逗号分隔）；空项忽略。
func parseMachineTokenHashes(values []string) (map[string]struct{}, error) {
	return collectMachineTokenHashes(strings.Split(strings.Join(values, ","), ","), true)
}

// validateMachineTokenHashes 校验 client 注册事件中的数组；空项非法。
func validateMachineTokenHashes(list []string) (map[string]struct{}, error) {
	return collectMachineTokenHashes(list, false)
}

func collectMachineTokenHashes(items []string, ignoreEmpty bool) (map[string]struct{}, error) {
	out := make(map[string]struct{}, len(items))
	for _, raw := range items {
		item := strings.TrimSpace(raw)
		if item == "" {
			if ignoreEmpty {
				continue
			}
			return nil, errInvalidMachineTokenHashes
		}
		if !machineTokenHashPattern.MatchString(item) {
			return nil, errInvalidMachineTokenHashes
		}
		if _, ok := out[item]; ok {
			continue
		}
		if len(out) >= maxMachineTokenHashes {
			return nil, errInvalidMachineTokenHashes
		}
		out[item] = struct{}{}
	}
	return out, nil
}
