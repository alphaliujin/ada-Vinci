package agent

import (
	"errors"
	"io"
	"testing"
)

// fakeTransport 可编程传输：Send 返回 sendErr；Recv 按队列交付字节，
// 队列带 recvErr 时字节与错误同次返回（模拟关闭时排空最后一帧）。
type fakeTransport struct {
	sendErr error
	recvErr error
	recv    [][]byte
}

func (f *fakeTransport) Send([]byte) error { return f.sendErr }

func (f *fakeTransport) Recv() ([]byte, error) {
	if len(f.recv) == 0 {
		if f.recvErr != nil {
			return nil, f.recvErr
		}
		return nil, io.EOF
	}
	b := f.recv[0]
	f.recv = f.recv[1:]
	return b, f.recvErr
}

func (f *fakeTransport) Close() error { return nil }

func TestCountingTransportCountsSuccessfulIO(t *testing.T) {
	fake := &fakeTransport{recv: [][]byte{[]byte("abc")}}
	stats := &trafficStats{}
	ct := &countingTransport{inner: fake, stats: stats}
	if err := ct.Send([]byte("hello")); err != nil {
		t.Fatal(err)
	}
	if _, err := ct.Recv(); err != nil {
		t.Fatal(err)
	}
	in, out := stats.snapshot()
	if in != 3 || out != 5 {
		t.Fatalf("in=%d out=%d", in, out)
	}
}

func TestCountingTransportSkipsFailedSend(t *testing.T) {
	fake := &fakeTransport{sendErr: errors.New("boom")}
	stats := &trafficStats{}
	ct := &countingTransport{inner: fake, stats: stats}
	_ = ct.Send([]byte("hello"))
	if _, out := stats.snapshot(); out != 0 {
		t.Fatalf("out=%d", out)
	}
}

func TestCountingTransportCountsRecvBytesWithError(t *testing.T) {
	fake := &fakeTransport{recv: [][]byte{[]byte("abc")}, recvErr: io.EOF}
	stats := &trafficStats{}
	ct := &countingTransport{inner: fake, stats: stats}
	if _, err := ct.Recv(); err == nil {
		t.Fatal("应返回错误")
	}
	if in, _ := stats.snapshot(); in != 3 {
		t.Fatalf("in=%d", in)
	}
}
