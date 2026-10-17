# ada Vinci

网络通道平台：本地 macOS 的 AI 工具（Claude Code / Codex / Hermes）经公网中继
操作远端计算机（Windows / macOS / Linux），远端零入站暴露。

- 设计文档：`docs/superpowers/specs/2026-10-16-ada-vinci-design.md`
- 线上协议：`protocol.md`（Go/Swift 双实现的契约）
- 进度：P0 ✓（协议 + Go 帧库）、P1 ✓（中继 ada-relay：TLS 三模式、token 鉴权、盲桥接、仪表盘+SSE、管理 API）；下一步 P2（Win/Linux agent）

## 开发

    go build ./...
    go test -race ./...
    go vet ./...

运行中继（配置见 `relay.example.yaml`）：

    cp relay.example.yaml relay.yaml   # 改 token 与域名
    go run ./relay -config relay.yaml

模糊测试（示例）：

    go test ./internal/proto/ -fuzz FuzzDecodeEncodeRoundtrip -fuzztime 30s
