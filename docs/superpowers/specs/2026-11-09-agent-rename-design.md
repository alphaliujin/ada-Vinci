# 2026-11-09 远端 agent 统一命名（agent-mac / agent-win / agent-linux）

## 意图

三端远端 agent 目前命名不一致：macOS 是 `AdaAgent.app`（Swift，PascalCase），Windows/Linux 是 `ada-agent`（Go，kebab-case），源码目录是 `agent/{macos,windows,linux}`。统一为一套可预测的规则，降低部署、排障与文档成本。

用户已确认：**全仓重命名**（含源码目录与 Swift target），历史文档（`docs/superpowers/plans`、`docs/superpowers/specs`）不改，只更新 README 与当前文档。

## 目标 / 非目标

**目标**

- 三端可执行文件、应用包、配置文件、日志、发布包统一为 `agent-mac` / `agent-win` / `agent-linux`。
- 源码目录统一为 `agent/mac`、`agent/win`、`agent/linux`。
- macOS Swift target 统一为 `AgentMac`、`AgentMacUI`、`AgentMacApp`。
- 现有部署可平滑升级（旧配置名可回退读取）。

**非目标**

- 不改机器名（`name` 字段，如 `win-pc`、`linux-server`）。
- 不改协议版本（`protoVersion: 1`）与 relay 行为。
- 不改共享库 `AdaProtocol`、`AdaTransport`、`AdaClient` 与 Swift 包名 `AdaCore`。
- 不改历史计划/规格文档。

## 命名映射

### 发布产物

| 项目 | 旧 | 新 |
|---|---|---|
| macOS 应用包 | `AdaAgent.app` | `agent-mac.app` |
| macOS 包内可执行 | `Contents/MacOS/AdaAgent` | `Contents/MacOS/agent-mac` |
| macOS Bundle ID | `com.ada-vinci.AdaAgent` | `com.ada-vinci.agent-mac` |
| macOS 配置 | `~/Library/Application Support/AdaAgent/config.json` | `~/Library/Application Support/agent-mac/config.json` |
| Windows 可执行 | `ada-agent.exe` | `agent-win.exe` |
| Windows 配置 / 日志 | `ada-agent.json` / `ada-agent.log` | `agent-win.json` / `agent-win.log` |
| Linux 可执行 | `ada-agent` | `agent-linux` |
| Linux 配置 | `ada-agent.json` | `agent-linux.json` |
| 发布包（Windows） | `ada-agent-win-pc-<sha>.zip` | `agent-win-<sha>-amd64.zip` |
| 发布包（Linux） | `ada-agent-linux-server-<sha>-<arch>.tar.gz` | `agent-linux-<sha>-<arch>.tar.gz` |
| 发布包（macOS，新增） | 无 | `agent-mac-<sha>-universal.zip`（内含 `agent-mac.app`） |

### 源码与 Swift 结构

| 项目 | 旧 | 新 |
|---|---|---|
| Windows 源码目录 | `agent/windows` | `agent/win` |
| macOS 源码目录 | `agent/macos` | `agent/mac` |
| Linux 源码目录 | `agent/linux` | 不变 |
| Xcode 工程 | `agent/mac/AdaAgent.xcodeproj` | `agent/mac/AgentMac.xcodeproj` |
| Xcode 工程名 / scheme | `AdaAgent` / `AdaAgentApp` | `AgentMac` / `AgentMacApp` |
| Swift 核心 target/product | `AdaAgent` | `AgentMac` |
| Swift UI target | `AdaAgentUI` | `AgentMacUI` |
| Swift App target/模块 | `AdaAgentApp` | `AgentMacApp` |
| Swift 测试 target | `AdaAgentTests` / `AdaAgentUITests` | `AgentMacTests` / `AgentMacUITests` |
| Swift CLI 可执行产品 | `adacore-agent` | `agent-mac-cli` |
| 构建脚本 | `scripts/build-macos-agent.sh` | `scripts/build-agent-mac.sh` |

### 显示与内部标识

| 项目 | 旧 | 新 |
|---|---|---|
| Windows 窗口标题 | `ada agent — <机器名>` | `agent-win — <机器名>` |
| Windows Win32 窗口类名 | `AdaAgentWnd` | `AgentWinWnd` |
| macOS 面板标题 | `ada Vinci Agent` | `agent-mac` |
| macOS `CFBundleName` / `CFBundleDisplayName` | `AdaAgent` | `agent-mac` |
| macOS UI/测试 target Bundle ID | `com.ada-vinci.AdaAgentUI` / `…AdaAgentUITests` | `com.ada-vinci.agent-mac-ui` / `com.ada-vinci.agent-mac-ui-tests` |
| macOS 构建输出目录 | `build/macos-agent` | `build/agent-mac` |
| MCP `serverInfo.name` | `ada-agent` | `agent-win` / `agent-linux` / `agent-mac` |

## 兼容与迁移

- **Windows/Linux 配置**：默认配置名从可执行文件名推导（去掉 `.exe` 后加 `.json`：`agent-win.json` / `agent-linux.json`）。若新名不存在但旧 `<exe 同目录>/ada-agent.json` 存在，回退读取旧文件并在日志提示；不自动删除旧文件。`-config` 帮助与错误文案同步更新。
- **macOS 配置**：新路径不存在且旧 `Application Support/AdaAgent/config.json` 存在时，首次启动复制到新路径（保留旧文件），复制后显式 `chmod 600`（`ConfigLoader` 会拒绝权限过宽的配置），然后使用新路径。迁移只在默认配置路径下触发；显式传入自定义路径（测试/工具）不会读取真实用户目录。
- **macOS 旧应用**：安装 `agent-mac.app` 前必须退出并移除旧 `AdaAgent.app`。Bundle ID 变化会产生新的 LaunchServices 身份；若两者同时在跑，会用同一个机器名注册、互相顶替，表现为频繁掉线。
- **Windows 日志**：新日志写 `agent-win.log`；旧 `ada-agent.log` 保留不动。
- **发布包**：机器名不再出现在包名里（包内仍通过配置的 `name` 区分机器）；Windows/macOS 包加架构后缀，与 Linux 包一致。
- **仓库外引用**：现有 systemd unit、Windows 快捷方式、tmux 启动命令里写死的 `ada-agent` / `ada-agent.log` 需人工同步；不在本次代码改动范围内。
- **回滚**：旧发布包已从 `dist/` 删除，但对应源码提交仍在 git 历史中，可按提交重建。

## 关键实现决定

- **serverInfo 名按平台注入**：Go 侧新增 `execengine.AgentName` 变量，`agent-win` / `agent-linux` 两个 main 在启动时赋值，默认 `"agent"`（测试环境没有 main，断言默认值）；Swift 侧新增常量 `AgentName = "agent-mac"`。
- **Swift 库改名 `AgentMac`**：该库包含仅 Darwin 可用的进程工具，按用户选择统一为平台名；共享的 `AdaProtocol` / `AdaTransport` / `AdaClient` 保持原名。
- **CLI 产品 `agent-mac-cli`**：与 app 包内可执行 `agent-mac` 区分，避免产物同名混淆。
- **Xcode 工程重新生成**：删除已提交的 `AdaAgent.xcodeproj`，用 xcodegen 生成 `AgentMac.xcodeproj`；同时删除旧 `build/macos-agent` 派生数据，防止缓存掩盖错误产物。
- **发布包架构后缀**：`agent-win-<sha>-amd64.zip`、`agent-mac-<sha>-universal.zip`、`agent-linux-<sha>-<arch>.tar.gz`。

## 影响面

- Go：`internal/agent/config.go`（配置名推导与回退、帮助/错误文案）、`internal/execengine/engine.go` + `rpc.go`（serverInfo 名，新增可注入的 `AgentName`）、`agent/win/main.go`（标题、日志名）、`agent/win/ui_windows.go`（窗口类名）、`agent/linux/main.go`。
- Go 测试：`internal/execengine/engine_test.go`、`internal/agent/agent_test.go`、`relay/agent_integration_test.go`（`serverInfo.name` 断言）。
- Swift：`AdaCore/Package.swift`、`AdaCore/Sources/AgentMac`（原 `AdaAgent`）、`AgentMacTests`、`agent/mac/Sources/AgentMacUI` / `AgentMacApp` 及其 import、`Info.plist`、`project.yml`、`Config.swift`（配置路径与迁移）、`MCPServer.swift`（serverInfo）、`MCPServerTests.swift`。
- 工程：删除并重新生成 `AdaAgent.xcodeproj` → `AgentMac.xcodeproj`；`ada-vinci.xcworkspace/contents.xcworkspacedata` 路径更新；`scripts/build-agent-mac.sh`（derivedDataPath 改 `build/agent-mac`）；清理旧 `build/macos-agent` 缓存；`relay/swift_interop_test.go`（产品名 `agent-mac-cli` 与二进制路径）。
- 注释引用：`local/Sources/AdaLocalCore/LocalMCPServer.swift`、`ForwardManager.swift` 中提及 `AdaAgent` 的注释同步更新（不改代码依赖）。
- 文档：`README.md`、`docs/architecture-overview.mmd`/`.html`；历史计划/规格不改。
- 说明：仓库内没有打包脚本，`dist/` 包仍按本次流程手工生成（不新增脚本）。

## 验证门槛

1. `go build ./...`、`go vet ./...`、`gofmt -l .`（无输出）、`go test -race ./...`。
2. 交叉构建：`GOOS=windows ./agent/win`、`GOOS=linux GOARCH=amd64|arm64 ./agent/linux`。
3. `cd AdaCore && swift test`。
4. `go test -tags interop ./relay -run TestSwiftInterop`（构建 `agent-mac-cli` 并跑真 relay）。
5. `./scripts/build-agent-mac.sh` + macOS 应用的 xcodebuild 测试；`codesign --verify`。
6. AdaLocal 的 xcodebuild 测试（依赖 AdaCore 共享包，确认未受影响）。
7. 产物版本检查：Go 二进制 `go version -m` 内嵌 `a79fddb`；macOS app universal + 最低 14.0。

## 迁移后的部署动作（人工）

- Windows/Linux 机器：替换二进制与（可选）重命名配置文件；配置回退保证旧文件可直接用。
- macOS：替换 `agent-mac.app`；首次启动自动复制旧配置到新路径。
