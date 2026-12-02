# ada Vinci

网络通道平台：本地 macOS 的 AI 工具（Claude Code / Codex / Hermes）经公网中继
操作远端计算机（Windows / macOS / Linux），远端零入站暴露。

- 设计文档：`docs/superpowers/specs/2026-10-16-ada-vinci-design.md`
- 线上协议：`protocol.md`（Go/Swift 双实现的契约）
- 进度：P0 ✓、P1 ✓（已部署 relay.zaowu.team）、P2 Windows ✓（①-⑨ 真机）/ Linux 待独立远端复验、P3 ✓、P4/P5 ✓（验收）、P6 进行中（macOS + Windows 已过；Linux 待独立远端复验；Windows `go test` 待 Go 工具链）

## 发布包

最新版本 **v0.1.0**（源码 `5347aa7`）：https://github.com/alphaliujin/ada-Vinci/releases/tag/v0.1.0

| 平台 | 资产 |
|---|---|
| Windows x64 | `agent-win-5347aa7-amd64.zip` |
| Linux x64 | `agent-linux-5347aa7-amd64.tar.gz` |
| Linux arm64 | `agent-linux-5347aa7-arm64.tar.gz` |
| macOS（universal） | `agent-mac-5347aa7-universal.zip` |

包内配置为 `agent-*.json.example` / `config.example.json` 占位符：复制为正式配置文件，填入 relay 地址、机器 token 与机器名（各平台路径见下文）。**发布包不含任何 token。**

## Agent（Windows / Linux）

### 配置

exe 同目录 `agent-win.json` / `agent-linux.json`（旧名 `ada-agent.json` 自动兼容）：

```json
{"relayURL": "https://your-relay.example.com", "token": "机器token", "name": "web-server"}
```

命令行覆盖：`-config <path>` `-relay <url>` `-token <tok>` `-name <n>`。

### 构建

Windows（无控制台窗口）：

```bash
GOOS=windows GOARCH=amd64 go build -ldflags "-H=windowsgui -X github.com/alpha/ada-vinci/internal/agent.Version=$(git describe --tags --always)" -o agent-win.exe ./agent/win
```

Linux：

```bash
GOOS=linux GOARCH=amd64 go build -ldflags "-X github.com/alpha/ada-vinci/internal/agent.Version=$(git describe --tags --always)" -o agent-linux ./agent/linux
```

### 运行

- Windows：双击或命令行启动；日志见窗口与同目录 `agent-win.log`
- Linux：`./agent-linux`；SSH 会话掉线即退出，持久运行建议 `tmux` 或 `systemd --user`

### 升级与迁移

- Windows/Linux：直接替换二进制即可；新版本优先读 `agent-win.json` / `agent-linux.json`，找不到会回退旧的 `ada-agent.json`。
- macOS：先退出并移除旧 `AdaAgent.app`（同名机器会互相顶替），再放入 `agent-mac.app`；首次启动自动把旧配置复制到 `Application Support/agent-mac/` 并保持 0600。
- 仓库外的 systemd unit、Windows 快捷方式、tmux 启动命令里的 `ada-agent` / `ada-agent.log` 需人工改为新名。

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
    swift build --product agent-mac-cli

互操作测试（macOS，需 Swift 6 工具链）：

    go test -tags interop ./relay -run TestSwiftInterop -v

### macOS Agent（agent-mac.app）

配置：`~/Library/Application Support/agent-mac/config.json`（600）：

```bash
mkdir -p "$HOME/Library/Application Support/agent-mac"
# 创建 config.json 后收紧权限
chmod 600 "$HOME/Library/Application Support/agent-mac/config.json"
```

```json
{"relayURL":"https://relay.zaowu.team","token":"<机器 token>","name":"win-pc"}
```

构建（需要 Xcode 27 + xcodegen）：

    ./scripts/build-agent-mac.sh
    open build/agent-mac/Build/Products/Release/agent-mac.app

从旧版 `AdaAgent.app` 升级时，先退出并移除旧应用（同名机器会互相顶替）；首次启动会把 `Application Support/AdaAgent/config.json` 复制到 `agent-mac/` 并保持 0600。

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
