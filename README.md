# ada Vinci

网络通道平台：本地 macOS 的 AI 工具（Claude Code / Codex / Hermes）经公网中继
操作远端计算机（Windows / macOS / Linux），远端零入站暴露。

- 设计文档：`docs/superpowers/specs/2026-10-16-ada-vinci-design.md`
- 线上协议：`protocol.md`（Go/Swift 双实现的契约）
- 进度：P0 ✓、P1 ✓（已部署 relay.zaowu.team）、P2 Windows ✓（①-⑨ 真机）/ Linux 待独立远端复验、P3 ✓、P4/P5 ✓（验收）、P6 进行中（macOS + Windows 已过；Linux 待独立远端复验；Windows `go test` 待 Go 工具链）

## Agent（Windows / Linux）

### 配置

exe 同目录 `ada-agent.json`：

```json
{"relayURL": "https://your-relay.example.com", "token": "机器token", "name": "web-server"}
```

命令行覆盖：`-config <path>` `-relay <url>` `-token <tok>` `-name <n>`。

### 构建

Windows（无控制台窗口）：

```bash
GOOS=windows GOARCH=amd64 go build -ldflags "-H=windowsgui -X github.com/alpha/ada-vinci/internal/agent.Version=$(git describe --tags --always)" -o ada-agent.exe ./agent/windows
```

Linux：

```bash
GOOS=linux GOARCH=amd64 go build -ldflags "-X github.com/alpha/ada-vinci/internal/agent.Version=$(git describe --tags --always)" -o ada-agent ./agent/linux
```

### 运行

- Windows：双击或命令行启动；日志见窗口与同目录 `ada-agent.log`
- Linux：`./ada-agent`；SSH 会话掉线即退出，持久运行建议 `tmux` 或 `systemd --user`

### MCP 工具

exec（流式）/ file_read / file_write / file_edit / file_list / file_stat / file_delete / process_list / process_kill / system_info——契约见 protocol.md §10.1。

## 开发

    go build ./...
    go test -race ./...
    go vet ./...

运行中继（配置见 `relay.example.yaml`）：

    cp relay.example.yaml relay.yaml   # 改 token 与域名
    chmod 600 relay.yaml               # 配置含全部 token，权限过宽会拒绝启动
    go run ./relay -config relay.yaml

模糊测试（示例）：

    go test ./internal/proto/ -fuzz FuzzDecodeEncodeRoundtrip -fuzztime 30s

### Swift 核心（AdaCore）

    cd AdaCore && swift test
    swift build --product adacore-agent

互操作测试（macOS，需 Swift 6 工具链）：

    go test -tags interop ./relay -run TestSwiftInterop -v

### macOS Agent（AdaAgent.app）

配置：`~/Library/Application Support/AdaAgent/config.json`（600）：

```bash
mkdir -p "$HOME/Library/Application Support/AdaAgent"
# 创建 config.json 后收紧权限
chmod 600 "$HOME/Library/Application Support/AdaAgent/config.json"
```

```json
{"relayURL":"https://relay.zaowu.team","token":"<机器 token>","name":"win-pc"}
```

构建（需要 Xcode 27 + xcodegen）：

    ./scripts/build-macos-agent.sh
    open build/macos-agent/Build/Products/Release/AdaAgent.app

手工验收（另开终端，需 client token）：

    ADA_CLIENT_TOKEN=<client token> go run ./scripts/manual-probe -machine win-pc \
      -tool exec -args '{"command":"uname","args":["-a"]}'

### 本地客户端（AdaLocal.app）

配置：`~/Library/Application Support/AdaLocal/config.json`（600）：

```bash
mkdir -p "$HOME/Library/Application Support/AdaLocal"
# 创建 config.json 后收紧权限
chmod 600 "$HOME/Library/Application Support/AdaLocal/config.json"
```

```json
{"relayURL":"https://relay.zaowu.team","clientToken":"<client token>","machines":["win-pc","linux-server"],"forwards":[{"listenPort":3000,"machine":"win-pc","dialAddr":"127.0.0.1:3000"}]}
```

构建并启动：

    ./scripts/build-macos-local.sh
    open build/macos-local/Build/Products/Release/AdaLocal.app

AI 工具接入（Claude Code 示例）：

```json
"mcpServers": {
  "ada": {"command": "/Applications/AdaLocal.app/Contents/MacOS/AdaLocal", "args": ["mcp"]}
}
```

CLI：

    build/macos-local/Build/Products/Release/AdaLocal.app/Contents/MacOS/AdaLocal machines
    .../AdaLocal forward add 3000 win-pc:3000
    .../AdaLocal forward list
    .../AdaLocal forward remove 3000
    .../AdaLocal status

说明：协议 v1 没有机器列表事件；machines 状态由配置名单 + 主动探测得出（探测会短暂打开 exec 通道）。
