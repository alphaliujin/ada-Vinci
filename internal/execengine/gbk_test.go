package execengine

import (
	"bytes"
	"io"
	"strings"
	"testing"

	"golang.org/x/text/encoding/simplifiedchinese"
)

func gbkBytes(t *testing.T, s string) []byte {
	t.Helper()
	b, err := simplifiedchinese.GBK.NewEncoder().Bytes([]byte(s))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestGBKDecoderPassThrough(t *testing.T) {
	in := gbkBytes(t, "中文测试")
	r := newGBKReader(bytes.NewReader(in))
	out, _ := io.ReadAll(r)
	if string(out) != "中文测试" {
		t.Fatalf("got %q", out)
	}
}

func TestGBKDecoderInvalidByteReplaced(t *testing.T) {
	in := append(gbkBytes(t, "前"), 0xFF, 0xFE) // 0xFF 非法 lead；0xFE 同
	in = append(in, gbkBytes(t, "后")...)
	r := newGBKReader(bytes.NewReader(in))
	out, _ := io.ReadAll(r)
	if !strings.Contains(string(out), "前") || !strings.Contains(string(out), "后") {
		t.Fatalf("前后应保留: %q", out)
	}
	if strings.Count(string(out), "�") < 2 {
		t.Fatalf("非法字节应替换 U+FFFD: %q", out)
	}
}

func TestGBKDecoderSplitAcrossChunks(t *testing.T) {
	// 一个 GBK 双字节序列被 Read 边界劈开：用小 buffer 的 reader 模拟
	in := gbkBytes(t, "中文字")
	src := &oneByteReader{r: bytes.NewReader(in)}
	r := newGBKReader(src)
	out, _ := io.ReadAll(r)
	if string(out) != "中文字" {
		t.Fatalf("劈开序列应正确续读: %q", out)
	}
}

type oneByteReader struct{ r io.Reader }

func (o *oneByteReader) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	return o.r.Read(p[:1])
}

// stallOneByteReader 每次只给 1 字节，且每隔一次 Read 返回 (0, nil)：复现
// 「空读返回时 carry 被清空丢字节」的回归。
type stallOneByteReader struct {
	r     io.Reader
	calls int
}

func (s *stallOneByteReader) Read(p []byte) (int, error) {
	s.calls++
	if s.calls%2 == 0 {
		return 0, nil
	}
	if len(p) == 0 {
		return 0, nil
	}
	return s.r.Read(p[:1])
}

func TestGBKDecoderCarrySurvivesEmptyRead(t *testing.T) {
	in := gbkBytes(t, "中文字")
	r := newGBKReader(&stallOneByteReader{r: bytes.NewReader(in)})
	out, _ := io.ReadAll(r)
	if string(out) != "中文字" {
		t.Fatalf("空读不应丢失待配对字节: %q", out)
	}
}
