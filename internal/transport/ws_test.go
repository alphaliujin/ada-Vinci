package transport

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/alpha/ada-vinci/internal/proto"
)

const testTimeout = 5 * time.Second

const testToken = "tok-transport-0123456789abcdef"

// wsURL 把 httptest 的 http(s) URL 换成 ws(s)。
func wsURL(srv *httptest.Server) string {
	return strings.Replace(srv.URL, "http", "ws", 1)
}

// echoServer 升级后原样回显，并断言 Authorization 头按约定透传。
func echoServer(t *testing.T) *httptest.Server {
	t.Helper()
	h := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if got := r.Header.Get("Authorization"); got != "Bearer "+testToken {
			t.Errorf("Authorization = %q", got)
		}
		tr, err := Upgrade(w, r)
		if err != nil {
			t.Errorf("Upgrade: %v", err)
			return
		}
		for {
			b, err := tr.Recv()
			if err != nil {
				return
			}
			if err := tr.Send(b); err != nil {
				return
			}
		}
	})
	srv := httptest.NewServer(h)
	t.Cleanup(srv.Close)
	return srv
}

func dial(t *testing.T, url string, httpClient *http.Client) *WSTransport {
	t.Helper()
	h := http.Header{"Authorization": []string{"Bearer " + testToken}}
	ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
	defer cancel()
	tr, err := Dial(ctx, url, DialOptions{Header: h, HTTPClient: httpClient})
	if err != nil {
		t.Fatalf("Dial: %v", err)
	}
	t.Cleanup(func() { tr.Close() })
	return tr
}

// TestWSTransportRoundtrip 三条消息（小帧 / 恰好满帧 32774 字节 / 空 payload）原样往返。
func TestWSTransportRoundtrip(t *testing.T) {
	srv := echoServer(t)
	tr := dial(t, wsURL(srv), nil)

	frames := [][]byte{
		proto.Frame{Kind: proto.KindData, Channel: 1, Payload: []byte("hello")}.Encode(),
		proto.Frame{Kind: proto.KindData, Channel: 1, Payload: bytes.Repeat([]byte{0xA5}, proto.MaxPayload)}.Encode(),
		proto.Frame{Kind: proto.KindPing, Payload: nil}.Encode(),
	}
	if len(frames[1]) != proto.HeaderSize+proto.MaxPayload {
		t.Fatalf("满帧长度 = %d, want %d", len(frames[1]), proto.HeaderSize+proto.MaxPayload)
	}
	for i, f := range frames {
		if err := tr.Send(f); err != nil {
			t.Fatalf("Send #%d: %v", i, err)
		}
		got, err := tr.Recv()
		if err != nil {
			t.Fatalf("Recv #%d: %v", i, err)
		}
		if !bytes.Equal(got, f) {
			t.Fatalf("Recv #%d 字节不一致: got %d bytes", i, len(got))
		}
	}
}

// TestUpgradeClearsServerTimeouts 升级后清除 http.Server 的读写 deadline：
// 即使服务器配置了远短于连接寿命的超时，长连接仍能继续收发。
func TestUpgradeClearsServerTimeouts(t *testing.T) {
	const timeout = 150 * time.Millisecond
	h := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		tr, err := Upgrade(w, r)
		if err != nil {
			t.Errorf("Upgrade: %v", err)
			return
		}
		defer tr.Close()
		b, err := tr.Recv()
		if err != nil {
			t.Errorf("Recv: %v", err)
			return
		}
		if err := tr.Send(b); err != nil {
			t.Errorf("Send: %v", err)
		}
	})
	srv := httptest.NewUnstartedServer(h)
	srv.Config.ReadTimeout = timeout
	srv.Config.WriteTimeout = timeout
	srv.Start()
	t.Cleanup(srv.Close)

	tr := dial(t, wsURL(srv), nil)
	time.Sleep(3 * timeout)

	frame := proto.Frame{Kind: proto.KindPing}.Encode()
	if err := tr.Send(frame); err != nil {
		t.Fatalf("Send after timeout: %v", err)
	}
	got, err := tr.Recv()
	if err != nil {
		t.Fatalf("Recv after timeout: %v", err)
	}
	if !bytes.Equal(got, frame) {
		t.Fatalf("Recv 字节不一致")
	}
}

// TestWSTransportDrainThenEOF 对端先发两条再正常关闭：两条都收到，之后才是 io.EOF（排空优先）。
func TestWSTransportDrainThenEOF(t *testing.T) {
	errCh := make(chan error, 1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		tr, err := Upgrade(w, r)
		if err != nil {
			t.Errorf("Upgrade: %v", err)
			return
		}
		for {
			b, err := tr.Recv()
			if err != nil {
				errCh <- err
				return
			}
			if err := tr.Send(b); err != nil {
				return
			}
		}
	}))
	t.Cleanup(srv.Close)

	tr := dial(t, wsURL(srv), nil)
	m1 := proto.Frame{Kind: proto.KindData, Channel: 1, Payload: []byte("m1")}.Encode()
	m2 := proto.Frame{Kind: proto.KindData, Channel: 1, Payload: []byte("m2")}.Encode()
	if err := tr.Send(m1); err != nil {
		t.Fatal(err)
	}
	if err := tr.Send(m2); err != nil {
		t.Fatal(err)
	}
	if got, err := tr.Recv(); err != nil || !bytes.Equal(got, m1) {
		t.Fatalf("echo1: %v", err)
	}
	if got, err := tr.Recv(); err != nil || !bytes.Equal(got, m2) {
		t.Fatalf("echo2: %v", err)
	}
	tr.Close() // 正常关闭帧（1000）
	select {
	case err := <-errCh:
		if !errors.Is(err, io.EOF) {
			t.Fatalf("对端 Recv err = %v, want io.EOF", err)
		}
	case <-time.After(testTimeout):
		t.Fatal("对端未观察到关闭")
	}
}

// TestWSTransportReadLimit 超过 32774 字节的消息：服务端 Recv 报 websocket.ErrMessageTooBig。
func TestWSTransportReadLimit(t *testing.T) {
	errCh := make(chan error, 1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		tr, err := Upgrade(w, r)
		if err != nil {
			t.Errorf("Upgrade: %v", err)
			return
		}
		_, err = tr.Recv()
		errCh <- err
	}))
	t.Cleanup(srv.Close)

	tr := dial(t, wsURL(srv), nil)
	if err := tr.Send(make([]byte, proto.HeaderSize+proto.MaxPayload+1)); err != nil {
		t.Fatalf("Send: %v", err)
	}
	select {
	case err := <-errCh:
		if !errors.Is(err, websocket.ErrMessageTooBig) {
			t.Fatalf("Recv err = %v, want ErrMessageTooBig", err)
		}
	case <-time.After(testTimeout):
		t.Fatal("服务端未拒绝超限消息")
	}
}

// TestDialHandshakeError 服务端拒绝握手（401）：Dial 返回 HandshakeError 且携带状态码。
func TestDialHandshakeError(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
	}))
	defer srv.Close()

	ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
	defer cancel()
	_, err := Dial(ctx, wsURL(srv)+"/agent", DialOptions{})
	if err == nil {
		t.Fatal("期望握手失败，得到 nil")
	}
	var he *HandshakeError
	if !errors.As(err, &he) {
		t.Fatalf("期望 HandshakeError，得到 %T: %v", err, err)
	}
	if he.Status != http.StatusUnauthorized {
		t.Fatalf("期望 Status=401，得到 %d", he.Status)
	}
}

// TestWSTransportTLS wss 拨号（自签证书 + RootCAs 注入）往返一帧。
func TestWSTransportTLS(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		tr, err := Upgrade(w, r)
		if err != nil {
			t.Errorf("Upgrade: %v", err)
			return
		}
		b, err := tr.Recv()
		if err != nil {
			return
		}
		tr.Send(b)
	}))
	t.Cleanup(srv.Close)

	pool := x509.NewCertPool()
	pool.AddCert(srv.Certificate())
	client := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool}}}

	tr := dial(t, wsURL(srv), client)
	f := proto.Frame{Kind: proto.KindData, Channel: 3, Payload: []byte("tls")}.Encode()
	if err := tr.Send(f); err != nil {
		t.Fatal(err)
	}
	got, err := tr.Recv()
	if err != nil || !bytes.Equal(got, f) {
		t.Fatalf("Recv: %v", err)
	}
}
