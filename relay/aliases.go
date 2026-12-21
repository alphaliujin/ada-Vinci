package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"unicode"
)

const (
	maxMachineAliasRunes   = 64
	maxMachineAliasEntries = 4096
)

var (
	errMachineAliasLimit     = errors.New("机器别名条目已达上限")
	errMachineAliasForbidden = errors.New("无权修改该机器的别名")
)

// machineAliasRecord 单条别名及其所属控制端可见范围（machine token 哈希集合）。
// hashes 为空表示不限范围（all 可见模式或旧版本写入的别名）。
type machineAliasRecord struct {
	Alias  string   `json:"alias"`
	Hashes []string `json:"hashes,omitempty"`
}

// machineAliasStore 机器别名存储：机器标识 → 别名，持久化到 0600 JSON 文件。
// 别名在继电器重启后保留；被控机离线时也可先保存，重新上线后展示。
type machineAliasStore struct {
	mu      sync.RWMutex
	path    string
	records map[string]machineAliasRecord
}

func loadMachineAliasStore(path string) (*machineAliasStore, error) {
	st := &machineAliasStore{path: path, records: map[string]machineAliasRecord{}}
	if path == "" {
		return st, nil
	}
	if info, err := os.Stat(path); err == nil {
		if info.Mode().Perm()&0o077 != 0 {
			return nil, fmt.Errorf("机器别名文件 %s 权限过宽（需仅所有者可读写）", path)
		}
	}
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return st, nil
	}
	if err != nil {
		return nil, err
	}
	// 兼容旧格式 map[string]string 与新格式 map[string]machineAliasRecord。
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(data, &raw); err != nil {
		return nil, fmt.Errorf("解析机器别名文件失败: %w", err)
	}
	for key, value := range raw {
		key = strings.TrimSpace(key)
		var rec machineAliasRecord
		var legacy string
		if err := json.Unmarshal(value, &legacy); err == nil {
			rec.Alias = legacy
		} else if err := json.Unmarshal(value, &rec); err != nil {
			return nil, fmt.Errorf("解析机器 %q 的别名失败: %w", key, err)
		}
		rec.Alias = strings.TrimSpace(rec.Alias)
		if key == "" || rec.Alias == "" {
			continue
		}
		if err := validateMachineAliasKey(key); err != nil {
			return nil, err
		}
		if err := validateMachineAlias(rec.Alias); err != nil {
			return nil, fmt.Errorf("机器 %q 的别名无效: %w", key, err)
		}
		for _, hash := range rec.Hashes {
			if !machineTokenHashPattern.MatchString(hash) {
				return nil, fmt.Errorf("机器 %q 的别名范围含非法哈希", key)
			}
		}
		sort.Strings(rec.Hashes)
		st.records[key] = rec
	}
	return st, nil
}

func (st *machineAliasStore) get(key string) string {
	if st == nil {
		return ""
	}
	st.mu.RLock()
	defer st.mu.RUnlock()
	return st.records[key].Alias
}

// getVisible 取调用方可见范围内的别名；allowed 为 nil 表示管理面/全量可见。
func (st *machineAliasStore) getVisible(key string, allowed map[string]struct{}) string {
	if st == nil {
		return ""
	}
	st.mu.RLock()
	defer st.mu.RUnlock()
	rec, ok := st.records[key]
	if !ok {
		return ""
	}
	if allowed == nil || len(rec.Hashes) == 0 {
		return rec.Alias
	}
	for _, hash := range rec.Hashes {
		if _, ok := allowed[hash]; ok {
			return rec.Alias
		}
	}
	return ""
}

// set 设置或清除别名。allowed 为 nil 表示不受可见范围限制；非 nil 时要求调用方
// 可见范围与既有别名归属有交集（防止 scoped 模式跨范围修改）。hashes 为空表示
// 旧数据不限范围。
func (st *machineAliasStore) set(key, alias string, allowed map[string]struct{}) error {
	st.mu.Lock()
	defer st.mu.Unlock()
	old, hadOld := st.records[key]
	if hadOld && allowed != nil && len(old.Hashes) > 0 && !hashesIntersect(old.Hashes, allowed) {
		return errMachineAliasForbidden
	}
	if alias == "" {
		if !hadOld {
			return nil
		}
		delete(st.records, key)
	} else {
		if !hadOld && len(st.records) >= maxMachineAliasEntries {
			return errMachineAliasLimit
		}
		rec := machineAliasRecord{Alias: alias}
		if allowed != nil {
			merged := map[string]struct{}{}
			for _, h := range old.Hashes {
				merged[h] = struct{}{}
			}
			for h := range allowed {
				merged[h] = struct{}{}
			}
			rec.Hashes = sortedKeys(merged)
		}
		st.records[key] = rec
	}
	if st.path == "" {
		return nil
	}
	if err := st.persistLocked(); err != nil {
		if hadOld {
			st.records[key] = old
		} else {
			delete(st.records, key)
		}
		return err
	}
	return nil
}

func hashesIntersect(hashes []string, allowed map[string]struct{}) bool {
	for _, h := range hashes {
		if _, ok := allowed[h]; ok {
			return true
		}
	}
	return false
}

func sortedKeys(m map[string]struct{}) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

func (st *machineAliasStore) persistLocked() error {
	data, err := json.MarshalIndent(st.records, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	dir := filepath.Dir(st.path)
	tmp, err := os.CreateTemp(dir, ".machine-aliases-*.tmp")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := func() {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
	}
	if err := tmp.Chmod(0o600); err != nil {
		cleanup()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		cleanup()
		return err
	}
	if err := tmp.Sync(); err != nil {
		cleanup()
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	if err := os.Rename(tmpName, st.path); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	return nil
}

func validateMachineAliasKey(key string) error {
	if key == "" {
		return errors.New("机器标识为空")
	}
	if len([]rune(key)) > 200 {
		return errors.New("机器标识超过 200 字符")
	}
	for _, r := range key {
		if unicode.IsControl(r) || unicode.Is(unicode.Cf, r) || r == '\u2028' || r == '\u2029' {
			return errors.New("机器标识含控制字符")
		}
	}
	return nil
}

// validateMachineAlias 校验别名（空串表示删除别名，允许）。
func validateMachineAlias(alias string) error {
	if alias == "" {
		return nil
	}
	if len([]rune(alias)) > maxMachineAliasRunes {
		return fmt.Errorf("别名超过 %d 个字符", maxMachineAliasRunes)
	}
	for _, r := range alias {
		if unicode.IsControl(r) || unicode.Is(unicode.Cf, r) || r == '\u2028' || r == '\u2029' {
			return errors.New("别名含控制字符或换行")
		}
	}
	return nil
}

// applyAliases 给机器快照补上别名（集中在一处，避免各接口漏字段）。
// allowed 为 nil 表示管理面/全量可见；非 nil 时仅返回调用方范围可读的别名。
func (s *Server) applyAliases(machines []MachineInfo,
	allowed map[string]struct{}) []MachineInfo {
	if s.aliases == nil {
		return machines
	}
	for i := range machines {
		if allowed == nil {
			machines[i].Alias = s.aliases.get(machines[i].Key)
		} else {
			machines[i].Alias = s.aliases.getVisible(machines[i].Key, allowed)
		}
	}
	return machines
}

// handleMachineAlias 控制端设置/清除机器别名：
// PUT /api/discovery/machines/{key}/alias  body {"alias":"..."}（空串清除）。
// 仅接受有效控制端令牌（static client_token 或 app_token）。
func (s *Server) handleMachineAlias(w http.ResponseWriter, r *http.Request) {
	if !s.clientTokenValid(bearerToken(r)) {
		writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
		return
	}
	key := strings.TrimSpace(r.PathValue("key"))
	if err := validateMachineAliasKey(key); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid machine key"})
		return
	}
	// scoped 可见模式：调用方须提供其导入的 machine token 哈希，且只能修改
	// 可见范围内（在线机器按注册 tokenHash 校验；离线机器按别名归属校验）。
	var allowed map[string]struct{}
	if s.cfg.Access.MachineVisibility != machineVisibilityAll {
		parsed, err := parseMachineTokenHashes(r.Header.Values(machineTokenHashesHeader))
		if err != nil {
			writeJSON(w, http.StatusBadRequest,
				map[string]string{"error": "invalid machine token hashes"})
			return
		}
		if len(parsed) == 0 {
			writeJSON(w, http.StatusForbidden,
				map[string]string{"error": "machine token hashes required"})
			return
		}
		if m := s.reg.MachineByKey(key); m != nil {
			if _, ok := parsed[m.tokenHash]; !ok {
				writeJSON(w, http.StatusForbidden, map[string]string{"error": "forbidden"})
				return
			}
		}
		allowed = parsed
	}
	r.Body = http.MaxBytesReader(w, r.Body, 4096)
	var req struct {
		Alias string `json:"alias"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad request"})
		return
	}
	alias := strings.TrimSpace(req.Alias)
	if err := validateMachineAlias(alias); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	if s.aliases == nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "alias store unavailable"})
		return
	}
	if err := s.aliases.set(key, alias, allowed); err != nil {
		switch {
		case errors.Is(err, errMachineAliasLimit):
			writeJSON(w, http.StatusConflict, map[string]any{
				"error": "alias_limit",
				"message": fmt.Sprintf("最多保存 %d 台机器的别名，请先清除不用的别名",
					maxMachineAliasEntries),
			})
		case errors.Is(err, errMachineAliasForbidden):
			writeJSON(w, http.StatusForbidden, map[string]string{"error": "forbidden"})
		default:
			s.log.Error("保存机器别名失败", "key", key, "err", err)
			writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "保存机器别名失败"})
		}
		return
	}
	if alias == "" {
		s.log.Info("清除机器别名", "key", key)
	} else {
		s.log.Info("设置机器别名", "key", key, "alias", alias)
	}
	s.notifyState()
	writeJSON(w, http.StatusOK, map[string]any{"key": key, "alias": alias})
}
