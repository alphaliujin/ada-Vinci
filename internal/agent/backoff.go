package agent

import (
	"math/rand"
	"time"
)

// Backoff 指数退避：base 起、每档翻倍、封顶 max，可选 ±jitter 比例抖动。
// jitter 为 0 时序列完全确定（测试注入 0 断言精确值）。
type Backoff struct {
	base, max time.Duration
	jitter    float64
	cur       time.Duration
	rng       *rand.Rand
}

func NewBackoff(base, max time.Duration, jitter float64, rng *rand.Rand) *Backoff {
	return &Backoff{base: base, max: max, jitter: jitter, rng: rng}
}

// Next 返回本次等待时长（档位 × (1 ± jitter)），并推进档位。
func (b *Backoff) Next() time.Duration {
	if b.cur == 0 {
		b.cur = b.base
	} else if b.cur < b.max {
		b.cur *= 2
	}
	if b.cur > b.max {
		b.cur = b.max
	}
	d := b.cur
	if b.jitter > 0 && b.rng != nil {
		d += time.Duration(float64(d) * (2*b.rng.Float64() - 1) * b.jitter)
	}
	return d
}

func (b *Backoff) Reset() { b.cur = 0 }
