package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"io"
	"log/slog"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
	"github.com/alpha/ada-vinci/internal/transport"
)

// generateSelfSigned 生成 127.0.0.1 自签证书（P-256），返回 PEM 文件路径与证书 PEM。
func generateSelfSigned(t *testing.T, dir string) (certPath, keyPath string, certPEM []byte) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "ada-relay-test"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		IsCA:                  true, // 自签即信任根
		IPAddresses:           []net.IP{net.ParseIP("127.0.0.1")},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	certPEM = pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})
	certPath = filepath.Join(dir, "cert.pem")
	keyPath = filepath.Join(dir, "key.pem")
	if err := os.WriteFile(certPath, certPEM, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(keyPath, keyPEM, 0o600); err != nil {
		t.Fatal(err)
	}
	return certPath, keyPath, certPEM
}

func TestBuildTLSConfigModes(t *testing.T) {
	cfg := testConfig()
	dir := t.TempDir()

	// off → 无 TLS
	cfg.TLS.Mode = TLSModeOff
	if tc, err := buildTLSConfig(cfg); err != nil || tc != nil {
		t.Fatalf("off: tc=%v err=%v", tc, err)
	}

	// files 缺证书 → 报错；补齐后成功且 TLS1.2 起步
	cfg.TLS.Mode = TLSModeFiles
	cfg.TLS.CertFile = filepath.Join(dir, "missing.pem")
	cfg.TLS.KeyFile = filepath.Join(dir, "missing-key.pem")
	if _, err := buildTLSConfig(cfg); err == nil {
		t.Fatal("证书缺失应报错")
	}
	certPath, keyPath, _ := generateSelfSigned(t, dir)
	cfg.TLS.CertFile, cfg.TLS.KeyFile = certPath, keyPath
	tc, err := buildTLSConfig(cfg)
	if err != nil || tc == nil {
		t.Fatalf("files: tc=%v err=%v", tc, err)
	}
	if tc.MinVersion < tls.VersionTLS12 {
		t.Fatalf("MinVersion = %x, want ≥ TLS1.2", tc.MinVersion)
	}

	// autocert → GetCertificate 就绪（签发在真域名验收时验）
	cfg.TLS.Mode = TLSModeAutocert
	cfg.TLS.Hosts = []string{"relay.example.com"}
	cfg.TLS.CacheDir = t.TempDir()
	tc, err = buildTLSConfig(cfg)
	if err != nil || tc == nil || tc.GetCertificate == nil {
		t.Fatalf("autocert: tc=%v GetCertificate=%v err=%v", tc, tc != nil && tc.GetCertificate != nil, err)
	}
}

// TestWSSEndToEnd files 模式全链路：tls.NewListener + wss 拨号 + 注册成功。
func TestWSSEndToEnd(t *testing.T) {
	dir := t.TempDir()
	certPath, keyPath, certPEM := generateSelfSigned(t, dir)

	cfg := testConfig()
	cfg.TLS.Mode = TLSModeFiles
	cfg.TLS.CertFile, cfg.TLS.KeyFile = certPath, keyPath
	cfg.applyDefaults()
	if err := cfg.Validate(); err != nil {
		t.Fatal(err)
	}
	tlsCfg, err := buildTLSConfig(cfg)
	if err != nil {
		t.Fatal(err)
	}
	srv := NewServer(cfg, slog.New(slog.NewTextHandler(io.Discard, nil)))
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		if err := srv.ServeWS(tls.NewListener(ln, tlsCfg)); err != nil {
			t.Logf("ServeWS 退出: %v", err)
		}
	}()
	t.Cleanup(srv.Close)

	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(certPEM) {
		t.Fatal("追加自签根失败")
	}
	ctx, cancel := context.WithTimeout(context.Background(), testTimeout)
	defer cancel()
	tr, err := transport.Dial(ctx, "wss://"+ln.Addr().String()+"/agent", transport.DialOptions{
		Header:     http.Header{"Authorization": []string{"Bearer " + testMachineToken}},
		HTTPClient: &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool}}},
	})
	if err != nil {
		t.Fatalf("wss Dial: %v", err)
	}
	sess := proto.NewSession(tr, proto.RoleAcceptor, nil)
	t.Cleanup(func() { sess.Close() })
	ev := proto.NewRegisterEvent(roleAgent, testMachineName)
	ev.Hostname, ev.OS, ev.Arch, ev.AgentVersion = "web-01", "linux", "amd64", "0.1.0"
	sendEvent(t, sess, ev)
	if got := waitEvent(t, sess); got["type"] != "registered" {
		t.Fatalf("期望 registered，得到 %v", got)
	}
}
