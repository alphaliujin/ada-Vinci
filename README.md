# ada Vinci

网络通道平台：本地 macOS 的 AI 工具（Claude Code / Codex / Hermes）经公网中继
操作远端计算机（Windows / macOS / Linux），远端零入站暴露。

- 设计文档：`docs/superpowers/specs/2026-10-16-ada-vinci-design.md`
- 线上协议：`protocol.md`（Go/Swift 双实现的契约）
- 进度：P0（协议 + Go 帧库）

## 开发

    go build ./...
    go test -race ./...
    go vet ./...

模糊测试（示例）：

    go test ./internal/proto/ -fuzz FuzzDecodeEncodeRoundtrip -fuzztime 30s
