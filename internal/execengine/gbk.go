package execengine

import (
	"io"
	"unicode/utf8"

	"golang.org/x/text/encoding/simplifiedchinese"
	"golang.org/x/text/transform"
)

// newGBKReader GBK→UTF-8 流式解码（Windows 控制台输出，spec §4.3）：无效字节
// 替换为 U+FFFD，双字节序列跨 Read 边界自动续读。
//
// 实现：按 GBK 序列逐字节扫描，成对字节交给 x/text 的 GBK transformer 查表；
// 块尾只留 1 个待配对 lead byte（carry），下一块到达后继续。未映射的双字节
// 序列只替换 lead、保留 trail 参与下一次配对（最大重同步）：例如截断输入
// [... FE][BA F3] 中 FE 单独替换为 U+FFFD 后，BA F3 仍能解出「后」。
func newGBKReader(r io.Reader) io.Reader {
	return &gbkReader{
		src:  r,
		tr:   simplifiedchinese.GBK.NewDecoder().Transformer,
		pend: make([]byte, 0, gbkChunk),
	}
}

const gbkChunk = 4096

type gbkReader struct {
	src   io.Reader
	tr    transform.Transformer
	pend  []byte // 已解码、尚未交付的 UTF-8
	carry []byte // 至多 1 字节：上一块尾部的待配对 lead byte
	raw   [gbkChunk]byte
	err   error // 源读取错误（含 io.EOF）：pend 排干后返回
	empty int   // 连续空读计数（防退化 io.Reader 造成死循环）
}

func (g *gbkReader) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	for len(g.pend) == 0 {
		if g.err != nil {
			return 0, g.err
		}
		g.fill()
	}
	n := copy(p, g.pend)
	g.pend = g.pend[n:]
	return n, nil
}

// fill 读一块原始字节并解码进 pend。
func (g *gbkReader) fill() {
	nCarry := len(g.carry)
	copy(g.raw[:], g.carry)
	g.carry = nil
	n, err := g.src.Read(g.raw[nCarry:])
	raw := g.raw[:nCarry+n]
	if err != nil {
		// 流已终止（EOF 或读取错误）：flush 残缺尾字节为 U+FFFD 后交付错误。
		g.decode(raw, true)
		g.err = err
		g.empty = 0
		return
	}
	if n == 0 {
		// 空读：src 未推进，raw 里可能只有上块 carry——必须重新挂回，否则丢字节。
		g.carry = append(g.carry[:0], raw...)
		g.empty++
		if g.empty >= 100 {
			g.err = io.ErrNoProgress
		}
		return
	}
	g.empty = 0
	g.decode(raw, false)
}

// decode 把 GBK 原始字节解成 UTF-8 追加到 pend。atEOF 表示 raw 是流的末尾。
func (g *gbkReader) decode(raw []byte, atEOF bool) {
	for i := 0; i < len(raw); {
		c := raw[i]
		switch {
		case c < utf8.RuneSelf:
			g.pend = append(g.pend, c)
			i++
		case c == 0x80:
			// CP936（GBK）扩展：0x80 为欧元符。
			g.pend = utf8.AppendRune(g.pend, '€')
			i++
		case c == 0xFF:
			g.pend = utf8.AppendRune(g.pend, utf8.RuneError)
			i++
		default: // 0x81..0xFE：lead byte
			if i+1 >= len(raw) {
				if !atEOF {
					g.carry = append(g.carry[:0], c)
					return
				}
				g.pend = utf8.AppendRune(g.pend, utf8.RuneError)
				i++
				continue
			}
			t := raw[i+1]
			if t < 0x40 || t == 0x7F || t == 0xFF {
				// 非法 trail：单字节替换后重同步。
				g.pend = utf8.AppendRune(g.pend, utf8.RuneError)
				i++
				continue
			}
			if r, ok := g.decodePair(c, t); ok {
				g.pend = utf8.AppendRune(g.pend, r)
				i += 2
			} else {
				// 未映射双字节：只替换 lead，trail 留给下一对。
				g.pend = utf8.AppendRune(g.pend, utf8.RuneError)
				i++
			}
		}
	}
}

// decodePair 用 GBK transformer 查单个双字节序列表；未映射（输出 U+FFFD）返回 ok=false。
func (g *gbkReader) decodePair(lead, trail byte) (rune, bool) {
	var src [2]byte
	src[0], src[1] = lead, trail
	var dst [4]byte
	nDst, _, err := g.tr.Transform(dst[:], src[:], true)
	if err != nil || nDst == 0 {
		return 0, false
	}
	r, _ := utf8.DecodeRune(dst[:nDst])
	if r == utf8.RuneError {
		return 0, false
	}
	return r, true
}
