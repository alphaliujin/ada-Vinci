// Package transport 提供 proto.Transport 的真实 WebSocket 实现与心跳辅助。
package transport

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"sync"
	"time"

	"github.com/coder/websocket"

	"github.com/alpha/ada-vinci/internal/proto"
)

// sendTimeout 单次 Send 的写超时。对端僵死触顶后 coder 会关闭整条连接
// （其文档：任何方法出错、含 context 超时，都会关闭连接）——正是「死链尽快暴露」
// 的期望行为，早于 90s 心跳判定。
const sendTimeout = 30 * time.Second

// readLimit 单条消息上限 = 6 字节帧头 + 32 KiB payload。
// coder 默认读限 32768 恰好容不下帧头，两端都必须显式放大。
const readLimit = proto.HeaderSize + proto.MaxPayload

// HandshakeError WebSocket 握手被非 101 响应拒绝（如 token 错的 401）。
// coder/websocket 的 Dial 失败时仍返回 resp，从 StatusCode 提取。
type HandshakeError struct{ Status int }

func (e *HandshakeError) Error() string {
	return fmt.Sprintf("transport: WebSocket 握手被拒绝，HTTP %d", e.Status)
}

// WSTransport 将一条 WebSocket 连接适配为 proto.Transport：一条消息 = 一帧。
type WSTransport struct {
	c      *websocket.Conn
	ctx    context.Context
	cancel context.CancelFunc
	once   sync.Once
}

// Upgrade 将已通过认证的 HTTP 升级请求转为 WSTransport（服务端）。
// 认证必须在调用本函数之前完成；调用后不得再写 w。
func Upgrade(w http.ResponseWriter, r *http.Request) (*WSTransport, error) {
	// WebSocket 是长连接：清除 http.Server 为升级请求设置的读写 deadline，
	// 之后由应用层 Keepalive 管理存活；否则 ReadTimeout/WriteTimeout 会在
	// 升级后继续生效并误杀正常连接。
	rc := http.NewResponseController(w)
	_ = rc.SetReadDeadline(time.Time{})
	_ = rc.SetWriteDeadline(time.Time{})
	c, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		// 保留默认 Origin 校验（非浏览器客户端无 Origin 头，不受影响）；
		// 关闭压缩：一条消息 = 一帧，不做多余变换。
		CompressionMode: websocket.CompressionDisabled,
	})
	if err != nil {
		return nil, err
	}
	c.SetReadLimit(readLimit)
	return newWS(c), nil
}

// DialOptions 客户端拨号选项。
type DialOptions struct {
	Header     http.Header  // 认证头（Authorization）
	HTTPClient *http.Client // 测试 TLS 用；nil = 默认客户端
}

// Dial 以 WebSocket 客户端连接 relay（P1 测试与 P2 agent 复用）。
func Dial(ctx context.Context, url string, opts DialOptions) (*WSTransport, error) {
	c, resp, err := websocket.Dial(ctx, url, &websocket.DialOptions{
		HTTPHeader: opts.Header,
		HTTPClient: opts.HTTPClient,
	})
	if err != nil {
		if resp != nil {
			return nil, &HandshakeError{Status: resp.StatusCode}
		}
		return nil, err
	}
	c.SetReadLimit(readLimit)
	return newWS(c), nil
}

func newWS(c *websocket.Conn) *WSTransport {
	ctx, cancel := context.WithCancel(context.Background())
	return &WSTransport{c: c, ctx: ctx, cancel: cancel}
}

// Send 发送一条二进制消息。实现不保留 b（一次 Write 返回后即可复用）。
func (t *WSTransport) Send(b []byte) error {
	ctx, cancel := context.WithTimeout(t.ctx, sendTimeout)
	defer cancel()
	return t.c.Write(ctx, websocket.MessageBinary, b)
}

// Recv 接收一条消息；对端正常关闭后返回 io.EOF（已入队消息先于 EOF 交付）。
func (t *WSTransport) Recv() ([]byte, error) {
	_, b, err := t.c.Read(t.ctx)
	if err != nil {
		return nil, normalizeRecvErr(err)
	}
	return b, nil
}

// Close 发送正常关闭帧并取消未完成的读写。
func (t *WSTransport) Close() error {
	t.once.Do(func() {
		_ = t.c.Close(websocket.StatusNormalClosure, "")
		t.cancel()
	})
	return nil
}

// normalizeRecvErr 把「正常关闭」类错误归一为 io.EOF；异常关闭（如 1006）
// 保留为错误，由 proto.Session 包为 ErrTransport 供上层区分。
//
// 注意：coder 以值类型 CloseError 随错误链传递（CloseStatus 同样按值 errors.As），
// 故此处目标必须是 websocket.CloseError 值而非指针，否则永远匹配不中。
func normalizeRecvErr(err error) error {
	var ce websocket.CloseError
	if errors.As(err, &ce) {
		switch ce.Code {
		case websocket.StatusNormalClosure, websocket.StatusGoingAway, websocket.StatusNoStatusRcvd:
			return io.EOF
		}
		return err
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, net.ErrClosed) {
		return io.EOF
	}
	return err
}

var _ proto.Transport = (*WSTransport)(nil)
