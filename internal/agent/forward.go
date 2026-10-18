package agent

import (
	"context"
	"errors"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"github.com/alpha/ada-vinci/internal/proto"
)

const dialTimeout = 10 * time.Second

type closeWriter interface{ CloseWrite() error }

// Forward 把通道桥接到 dialAddr 的 TCP 连接（spec §3.5 收尾顺序）：
// 通道→TCP 读 EOF 后 TCP CloseWrite；TCP→通道读 EOF 后 Close 通道；
// 两方向都结束才关 TCP。拨号失败自行 CLOSE(0x0003)。
func Forward(ctx context.Context, ch *proto.Channel, dialAddr string) error {
	d := net.Dialer{Timeout: dialTimeout}
	conn, err := d.DialContext(ctx, "tcp", dialAddr)
	if err != nil {
		ch.CloseReason(proto.CloseRejected)
		// 排空对端在途数据：归还流控信用，避免 relay 桥接泵永久阻塞。
		// 半关闭纪律允许对端收到 CLOSE 后继续发完在途数据；无人读则其
		// Write 在 256 KiB 初始窗口耗尽后永久挂起（每通道漏一个 relay goroutine）。
		go io.Copy(io.Discard, ch)
		return err
	}
	defer conn.Close()
	// ctx 取消（会话死亡/上层收尾）必须有界终止泵：关闭拨号连接以唤醒阻塞在
	// conn.Read 的 TCP→通道方向。通道侧由上层 kill 后以 EOF 结束，但拨号连接
	// 只有 Forward 持有，对端读到 FIN 后仍活着不发不收时 Read 会永久阻塞。
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()

	var wg sync.WaitGroup
	wg.Add(2)
	// peerClosed 标记 conn 是被对端 CLOSE 唤醒的读错误间接关闭的：此时
	// TCP→通道方向读到的 net.ErrClosed 是正常收尾，不能误报 PROTOCOL。
	var peerClosed atomic.Bool
	go func() { // 通道 → TCP
		defer wg.Done()
		if _, err := io.Copy(conn, ch); err != nil && ctx.Err() == nil {
			// 读端错误（含 CloseError）：连接已不可用，直接关。
			// 必须真关：否则对端不再收发时 TCP→通道方向的 Read 永久阻塞，
			// wg.Wait 永不返回（defer conn.Close 轮不到）。
			var ce *proto.CloseError
			if errors.As(err, &ce) {
				peerClosed.Store(true)
			}
			conn.Close()
			return
		}
		if cw, ok := conn.(closeWriter); ok {
			cw.CloseWrite() // 半关闭传播：不再发数据，但仍可收
		}
	}()
	go func() { // TCP → 通道
		defer wg.Done()
		if _, err := io.Copy(ch, conn); err != nil && ctx.Err() == nil {
			// 排空通道读侧：半关闭纪律允许对端在本端 CLOSE 后继续发完
			// 在途数据；无人读则其流控 Write 永久挂起，relay 桥接泵漏
			// goroutine。对端已 CLOSE 时排空会立即收敛，无副作用。
			drain := func() { go io.Copy(io.Discard, ch) }
			if errors.Is(err, net.ErrClosed) && peerClosed.Load() {
				// conn 因对端 CLOSE 被同侧关闭：回送 NORMAL 完成双向关闭。
				// 以 PROTOCOL 关闭会把客户端的正常半关闭渲染成协议错误。
				ch.Close()
				drain()
				return
			}
			// 上游 TCP 读错误（对端 reset 等）：协议 v1 无专门的上游错误码，
			// 用 PROTOCOL 作通用异常关闭。以 NORMAL 收尾会把故障伪装成正常
			// 半关闭，客户端误以为数据已完整送达。
			ch.CloseReason(proto.CloseProtocol)
			conn.Close() // 唤醒通道→TCP 方向，否则其 Read/Write 可能永久阻塞
			drain()
			return
		}
		ch.Close() // 正常 EOF：CloseReason(NORMAL)，本端不再写，仍可排空
	}()
	wg.Wait()
	return nil
}
