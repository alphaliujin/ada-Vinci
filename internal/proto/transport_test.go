package proto

import (
	"io"
	"testing"
)

func TestPipePairOrdering(t *testing.T) {
	a, b := PipePair()
	msgs := [][]byte{[]byte("one"), []byte("two"), Frame{Kind: KindPing}.Encode()}
	go func() {
		for _, m := range msgs {
			if err := a.Send(m); err != nil {
				t.Errorf("Send: %v", err)
			}
		}
	}()
	for _, want := range msgs {
		got, err := b.Recv()
		if err != nil {
			t.Fatalf("Recv: %v", err)
		}
		if string(got) != string(want) {
			t.Fatalf("got %q want %q", got, want)
		}
	}
}

func TestPipePairCloseEOF(t *testing.T) {
	a, b := PipePair()
	a.Close()
	if _, err := b.Recv(); err != io.EOF {
		t.Fatalf("after close err=%v want io.EOF", err)
	}
	// 发送方也必须感知关闭
	if err := b.Send([]byte("x")); err == nil {
		t.Fatal("Send on closed pipe should fail")
	}
}

func TestPipePairCloseDrainsQueued(t *testing.T) {
	// 关闭前已入队的消息必须先于 EOF 送达（贴近 WebSocket「交付完再关闭」语义）
	a, b := PipePair()
	if err := a.Send([]byte("late")); err != nil {
		t.Fatalf("Send: %v", err)
	}
	a.Close()
	got, err := b.Recv()
	if err != nil || string(got) != "late" {
		t.Fatalf("drain got=%q err=%v want \"late\" nil", got, err)
	}
	if _, err := b.Recv(); err != io.EOF {
		t.Fatalf("after drain err=%v want io.EOF", err)
	}
}
