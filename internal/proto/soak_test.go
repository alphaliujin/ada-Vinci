package proto

import (
	"bytes"
	"crypto/rand"
	"io"
	"sync"
	"testing"
)

// TestSoakConcurrentChannels 16 条并发通道 × 双向各 256 KiB 随机数据，
// 每条都触发多次 WINDOW 往返，验证多路复用无串道、无死锁、无数据错配。
func TestSoakConcurrentChannels(t *testing.T) {
	init, _, accepted := newPair(t)

	const n = 16
	const size = 256 << 10

	var wg sync.WaitGroup
	wg.Add(n)

	// 接受方：每条通道起读→回写
	for i := 0; i < n; i++ {
		go func() {
			srv := recvChannel(t, accepted)
			in := readN(t, srv, size)
			if _, err := srv.Write(in); err != nil {
				t.Errorf("srv write: %v", err)
			}
			srv.Close()
		}()
	}

	// 发起方：写随机数据，读回显并比对
	errCh := make(chan error, n)
	for i := 0; i < n; i++ {
		go func() {
			defer wg.Done()
			c, err := init.OpenChannel([]byte(`{"type":"exec"}`))
			if err != nil {
				errCh <- err
				return
			}
			payload := make([]byte, size)
			rand.Read(payload)
			go func() {
				c.Write(payload)
			}()
			echo := readN(t, c, size)
			if !bytes.Equal(echo, payload) {
				errCh <- io.ErrUnexpectedEOF
				return
			}
			if _, err := c.Read(make([]byte, 1)); err == nil {
				errCh <- io.ErrUnexpectedEOF // 回显通道已半关，应得 EOF 或 CloseError
			}
		}()
	}
	wg.Wait()
	close(errCh)
	for err := range errCh {
		t.Error(err)
	}
	select {
	case <-init.Done():
		t.Fatalf("会话意外终止: %v", init.Err())
	default:
	}
}
