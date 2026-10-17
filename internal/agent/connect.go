package agent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"runtime"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
	"github.com/alpha/ada-vinci/internal/transport"
)

// Dialer 拨号抽象；测试注入内存管道，生产用 defaultDialer。
type Dialer func(ctx context.Context, url string, header http.Header) (proto.Transport, error)

// defaultDialer 生产拨号：WebSocket 连 relay 的 /agent 端点。
func defaultDialer(ctx context.Context, url string, header http.Header) (proto.Transport, error) {
	tr, err := transport.Dial(ctx, url, transport.DialOptions{Header: header})
	if err != nil {
		return nil, err
	}
	return tr, nil
}

// ErrVersionMismatch relay 明确拒绝协议版本——升级 agent 才能恢复。
var ErrVersionMismatch = errors.New("relay 拒绝：协议版本不匹配")

// FatalError 致命错误包装：重试无意义，应停止并告知用户。
type FatalError struct{ Err error }

func (e *FatalError) Error() string { return "致命错误: " + e.Err.Error() }
func (e *FatalError) Unwrap() error { return e.Err }

// IsFatal 致命（不重试）= 401/403 握手拒绝或 VERSION_MISMATCH。
func IsFatal(err error) bool {
	var fe *FatalError
	return errors.As(err, &fe)
}

// Connect 拨号并完成注册握手，返回已 registered 的会话。
// 超时/网络类错误返回裸 err（可重试）；致命错误包 FatalError。
func Connect(ctx context.Context, cfg *Config, h proto.Handler, d Dialer, registerTimeout time.Duration) (*proto.Session, proto.RegisteredEvent, error) {
	if d == nil {
		d = defaultDialer
	}
	hdr := http.Header{}
	hdr.Set("Authorization", "Bearer "+cfg.Token) // token 只进头，永不进日志
	tr, err := d(ctx, agentURL(cfg.RelayURL), hdr)
	if err != nil {
		var he *transport.HandshakeError
		if errors.As(err, &he) && (he.Status == 401 || he.Status == 403) {
			// %w 保留 HandshakeError 链：调用方可同时 errors.As 出 FatalError 与 HTTP 状态码
			return nil, proto.RegisteredEvent{}, &FatalError{Err: fmt.Errorf("认证被拒（HTTP %d），请检查 token: %w", he.Status, he)}
		}
		return nil, proto.RegisteredEvent{}, err
	}
	sess := proto.NewSession(tr, proto.RoleAcceptor, h)

	ev := proto.NewRegisterEvent("agent", cfg.Name)
	ev.Hostname, ev.OS, ev.Arch, ev.AgentVersion = mustHost(), runtime.GOOS, runtime.GOARCH, Version
	b, _ := json.Marshal(ev)
	if err := sess.SendEvent(b); err != nil {
		sess.Close()
		return nil, proto.RegisteredEvent{}, err
	}

	timeout := time.After(registerTimeout)
	for {
		select {
		case raw := <-sess.Events():
			var probe struct {
				Type string `json:"type"`
			}
			if json.Unmarshal(raw, &probe) != nil {
				sess.Close()
				return nil, proto.RegisteredEvent{}, errors.New("registered 等待期收到非法事件")
			}
			switch probe.Type {
			case "registered":
				var reg proto.RegisteredEvent
				if err := json.Unmarshal(raw, &reg); err != nil {
					sess.Close()
					return nil, proto.RegisteredEvent{}, err
				}
				return sess, reg, nil
			case "error":
				var ee proto.ErrorEvent
				json.Unmarshal(raw, &ee)
				sess.Close()
				if ee.Code == "VERSION_MISMATCH" {
					return nil, proto.RegisteredEvent{}, &FatalError{Err: ErrVersionMismatch}
				}
				return nil, proto.RegisteredEvent{}, fmt.Errorf("relay 错误事件: %s", ee.Code)
			default:
				// 其他事件（理论上不会出现）继续等
			}
		case <-sess.Done():
			if err := sess.Err(); err != nil {
				return nil, proto.RegisteredEvent{}, fmt.Errorf("注册期会话终止: %w", err)
			}
			return nil, proto.RegisteredEvent{}, errors.New("注册期会话终止")
		case <-timeout:
			sess.Close()
			return nil, proto.RegisteredEvent{}, errors.New("等待 registered 超时")
		case <-ctx.Done():
			sess.Close()
			return nil, proto.RegisteredEvent{}, ctx.Err()
		}
	}
}

// mustHost 主机名；取不到返回空串（hostname 非关键字段，注册事件容忍缺失）。
func mustHost() string {
	h, err := os.Hostname()
	if err != nil {
		return ""
	}
	return h
}
