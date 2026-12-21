package main

import (
	"net/http"
	"time"
)

// discoveredMachineView 是给控制端令牌持有者的只读机器视图：
// 只暴露路由名与展示所需的系统信息，不含管理面字段。
type discoveredMachineView struct {
	Key             string    `json:"key"`
	Name            string    `json:"name"`
	Hostname        string    `json:"hostname"`
	Identity        string    `json:"identity"`
	Alias           string    `json:"alias,omitempty"`
	OS              string    `json:"os"`
	Arch            string    `json:"arch"`
	AgentVersion    string    `json:"agentVersion"`
	ConnectedAt     time.Time `json:"connectedAt"`
	ConnectedForSec int64     `json:"connectedForSec"`
}

// clientTokenValid 判定 token 是否为当前模式下的控制端身份。
// app_token 模式只认令牌存储（只读校验），static 模式常量时间比较 client_token。
func (s *Server) clientTokenValid(token string) bool {
	if token == "" {
		return false
	}
	if s.cfg.Auth.Mode == AuthModeAppToken {
		store, err := s.tokens()
		if err != nil {
			return false
		}
		return store.verify(token)
	}
	return constantTimeEqual(token, s.cfg.Auth.ClientToken)
}

// handleDiscoveryMachines 返回当前在线 agent 的精简清单。
// 匿名请求一律 401；轮询不得记录令牌用量。
func (s *Server) handleDiscoveryMachines(w http.ResponseWriter, r *http.Request) {
	if !s.clientTokenValid(bearerToken(r)) {
		writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
		return
	}
	var machines []MachineInfo
	var allowed map[string]struct{}
	if s.cfg.Access.MachineVisibility == machineVisibilityAll {
		machines, _ = s.reg.Snapshot()
	} else {
		parsed, err := parseMachineTokenHashes(r.Header.Values(machineTokenHashesHeader))
		if err != nil {
			writeJSON(w, http.StatusBadRequest,
				map[string]string{"error": "invalid machine token hashes"})
			return
		}
		allowed = parsed
		machines = s.reg.VisibleMachines(allowed)
	}
	machines = s.applyAliases(machines, allowed)
	views := make([]discoveredMachineView, 0, len(machines))
	for _, m := range machines {
		views = append(views, discoveredMachineView{
			Key: m.Key, Name: m.Name, Hostname: m.Hostname, Identity: m.Identity,
			Alias: m.Alias, OS: m.OS, Arch: m.Arch, AgentVersion: m.AgentVersion,
			ConnectedAt: m.ConnectedAt, ConnectedForSec: m.ConnectedForSec,
		})
	}
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, map[string]any{"machines": views})
}
