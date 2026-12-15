package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"strings"
	"sync"
	"unicode"
)

const maxMachineAliasRunes = 64

// machineAliasStore 机器别名存储：机器标识 → 别名，持久化到 0600 JSON 文件。
// 别名在继电器重启后保留；被控机离线时也可先保存，重新上线后展示。
type machineAliasStore struct {
	mu      sync.RWMutex
	path    string
	aliases map[string]string
}

func loadMachineAliasStore(path string) (*machineAliasStore, error) {
	st := &machineAliasStore{path: path, aliases: map[string]string{}}
	if path == "" {
		return st, nil
	}
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return st, nil
	}
	if err != nil {
		return nil, err
	}
	var raw map[string]string
	if err := json.Unmarshal(data, &raw); err != nil {
		return nil, fmt.Errorf("解析机器别名文件失败: %w", err)
	}
	for key, alias := range raw {
		key = strings.TrimSpace(key)
		alias = strings.TrimSpace(alias)
		if key == "" || alias == "" {
			continue
		}
		if err := validateMachineAliasKey(key); err != nil {
			return nil, err
		}
		if err := validateMachineAlias(alias); err != nil {
			return nil, fmt.Errorf("机器 %q 的别名无效: %w", key, err)
		}
		st.aliases[key] = alias
	}
	return st, nil
}

func (st *machineAliasStore) get(key string) string {
	if st == nil {
		return ""
	}
	st.mu.RLock()
	defer st.mu.RUnlock()
	return st.aliases[key]
}

func (st *machineAliasStore) set(key, alias string) error {
	st.mu.Lock()
	defer st.mu.Unlock()
	old, hadOld := st.aliases[key]
	if alias == "" {
		delete(st.aliases, key)
	} else {
		st.aliases[key] = alias
	}
	if st.path == "" {
		return nil
	}
	if err := st.persistLocked(); err != nil {
		if hadOld {
			st.aliases[key] = old
		} else {
			delete(st.aliases, key)
		}
		return err
	}
	return nil
}

func (st *machineAliasStore) persistLocked() error {
	data, err := json.MarshalIndent(st.aliases, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	tmp := st.path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	if err := os.Rename(tmp, st.path); err != nil {
		_ = os.Remove(tmp)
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
func (s *Server) applyAliases(machines []MachineInfo) []MachineInfo {
	if s.aliases == nil {
		return machines
	}
	for i := range machines {
		machines[i].Alias = s.aliases.get(machines[i].Key)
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
	if err := s.aliases.set(key, alias); err != nil {
		s.log.Error("保存机器别名失败", "key", key, "err", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "保存机器别名失败"})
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
