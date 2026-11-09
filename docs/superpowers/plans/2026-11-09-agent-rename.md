# 远端 agent 统一命名 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 把三端远端 agent 统一为 `agent-mac` / `agent-win` / `agent-linux` 的命名、目录与 Swift target 结构，并保证现有部署可平滑升级。

**Architecture:** 按“先 Go、再 Swift 包、再 Xcode 工程、最后文档与发布”的顺序改，每一层改完即跑该层测试。Go 侧配置名从可执行文件名推导并回退读旧名；Swift 侧把 `AdaAgent` target 改为 `AgentMac`，Xcode 应用产品改为 `agent-mac.app`，首次启动迁移旧配置并保留 0600。

**Tech Stack:** Go 1.27（cobra 无；标准库 + coder/websocket + bubbletea）、Swift 6 / SwiftUI / XcodeGen、xcodebuild、bash。

**Spec:** `docs/superpowers/specs/2026-11-09-agent-rename-design.md`

## Global Constraints

- 三端可执行名：`agent-mac`、`agent-win.exe`、`agent-linux`；配置名分别为 `agent-mac`（Application Support）、`agent-win.json`、`agent-linux.json`。
- 源码目录：`agent/mac`、`agent/win`、`agent/linux`。
- Swift target：`AgentMac`、`AgentMacUI`、`AgentMacApp`；测试 target `AgentMacTests`、`AgentMacUITests`；CLI 产品 `agent-mac-cli`。
- 共享库 `AdaProtocol`、`AdaTransport`、`AdaClient` 与 Swift 包名 `AdaCore` 不改。
- 机器名（配置 `name` 字段，如 `win-pc`）不改；协议版本 `protoVersion: 1` 不改。
- 历史文档 `docs/superpowers/plans/`、`docs/superpowers/specs/` 不改（本计划与设计文档除外）。
- 旧配置兼容：新名不存在时回退 `ada-agent.json`；macOS 旧配置复制到新路径后保留 0600。
- 用户未要求提交；每个任务以验证命令通过为完成门槛，是否提交由用户决定。

## Review Focus

- **旧部署升级**：机器上已有 `ada-agent.json` 时，新二进制必须在没有新配置文件的情况下仍能启动——Task 2 的 `TestLoadConfigFallsBackToLegacyName` 覆盖。
- **macOS 配置迁移**：复制后的配置必须是 0600，否则 `ConfigLoader` 会以“权限过宽”拒绝启动——Task 4 的 `testMigratesLegacyConfigWithOwnerOnlyPermissions` 覆盖。
- **旧应用共存**：`AdaAgent.app` 与 `agent-mac.app` 同时运行会用同一机器名互相顶替——Task 5 的部署说明要求先移除旧 app；macOS 迁移测试只覆盖配置，不覆盖进程共存。
- **生成物陈旧**：旧的 `AdaAgent.xcodeproj`、`build/macos-agent` 缓存可能掩盖错误产物——Task 4 显式删除并重新生成、换用 `build/agent-mac`。
- **interop 构建**：`relay/swift_interop_test.go` 通过产品名 `adacore-agent` 定位二进制，改名后必须同步为 `agent-mac-cli`——Task 3 的 interop 验证覆盖。

---

### Task 1: 源码目录与工程路径重命名

**Files:**
- Move: `agent/windows` → `agent/win`
- Move: `agent/macos` → `agent/mac`
- Modify: `ada-vinci.xcworkspace/contents.xcworkspacedata`
- Modify: `scripts/build-macos-agent.sh`（仅 cd 路径；脚本名与内容在 Task 4 改）
- Modify: `README.md`（Go 构建命令里的 `./agent/windows`）

**Interfaces:**
- Consumes: 无
- Produces: 目录 `agent/win` 与 `agent/mac`，后续任务的所有路径以此为准。

- [ ] **Step 1: 移动目录**

```bash
git mv agent/windows agent/win
git mv agent/macos agent/mac
```

- [ ] **Step 2: 更新 workspace 与构建脚本路径**

`ada-vinci.xcworkspace/contents.xcworkspacedata` 中：

```xml
<FileRef location="group:agent/mac/AdaAgent.xcodeproj"></FileRef>
```

`scripts/build-macos-agent.sh` 中：

```bash
cd "$ROOT/agent/mac"
```

- [ ] **Step 3: 更新 README 的 Go 构建命令**

```bash
GOOS=windows GOARCH=amd64 go build -ldflags "-H=windowsgui -X github.com/alpha/ada-vinci/internal/agent.Version=$(git describe --tags --always)" -o agent-win.exe ./agent/win
GOOS=linux GOARCH=amd64 go build -ldflags "-X github.com/alpha/ada-vinci/internal/agent.Version=$(git describe --tags --always)" -o agent-linux ./agent/linux
```

- [ ] **Step 4: 验证目录与构建**

Run:
```bash
grep -rn "agent/windows\|agent/macos" --include='*.go' --include='*.sh' --include='*.md' --include='*.xcworkspacedata' . | grep -v 'docs/superpowers/'
go build ./...
```
Expected: 第一条无输出（历史文档已排除）；第二条成功。

---

### Task 2: Go agent 程序名、配置回退与 serverInfo

**Files:**
- Modify: `internal/agent/config.go`
- Modify: `internal/agent/config_test.go`
- Modify: `internal/execengine/rpc.go`
- Modify: `internal/execengine/engine.go`
- Modify: `internal/execengine/engine_test.go`
- Modify: `internal/agent/agent_test.go`
- Modify: `relay/agent_integration_test.go`
- Modify: `agent/win/main.go`
- Modify: `agent/win/ui_windows.go`
- Modify: `agent/linux/main.go`

**Interfaces:**
- Consumes: 目录 `agent/win`、`agent/linux`（Task 1）。
- Produces:
  - `func LoadConfig(exeDir, exeName string, o Overrides) (*Config, error)`
  - `Config.SourcePath string`（json 忽略，供启动日志）
  - `execengine.AgentName string`（默认 `"agent"`）

- [ ] **Step 1: 写失败测试（配置名推导与回退）**

在 `internal/agent/config_test.go` 把 `writeCfg` 改为按文件名写入，并新增：

```go
func writeCfgNamed(t *testing.T, dir, name, content string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestLoadConfigUsesExeName(t *testing.T) {
	dir := t.TempDir()
	writeCfgNamed(t, dir, "agent-win.json", `{"relayURL":"https://r","token":"t"}`)
	cfg, err := LoadConfig(dir, "agent-win.exe", Overrides{})
	if err != nil { t.Fatal(err) }
	if !strings.HasSuffix(cfg.SourcePath, "agent-win.json") {
		t.Fatalf("SourcePath=%q", cfg.SourcePath)
	}
}

func TestLoadConfigFallsBackToLegacyName(t *testing.T) {
	dir := t.TempDir()
	writeCfgNamed(t, dir, "ada-agent.json", `{"relayURL":"https://r","token":"t"}`)
	cfg, err := LoadConfig(dir, "agent-win.exe", Overrides{})
	if err != nil { t.Fatal(err) }
	if !strings.HasSuffix(cfg.SourcePath, "ada-agent.json") {
		t.Fatalf("SourcePath=%q", cfg.SourcePath)
	}
}

func TestLoadConfigPrefersExeNameOverLegacy(t *testing.T) {
	dir := t.TempDir()
	writeCfgNamed(t, dir, "agent-win.json", `{"relayURL":"https://new","token":"new"}`)
	writeCfgNamed(t, dir, "ada-agent.json", `{"relayURL":"https://old","token":"old"}`)
	cfg, err := LoadConfig(dir, "agent-win.exe", Overrides{})
	if err != nil { t.Fatal(err) }
	if cfg.RelayURL != "https://new" {
		t.Fatalf("应优先新配置，得到 %q", cfg.RelayURL)
	}
}
```

更新已有调用为 `LoadConfig(dir, "agent-win", Overrides{})`（`TestLoadConfigMissingAll` 的错误信息断言改为包含 `agent-win.json`）。

- [ ] **Step 2: 运行测试确认失败**

Run: `go test ./internal/agent -run 'TestLoadConfig' -v`
Expected: 编译失败（`LoadConfig` 参数数量不符 / `SourcePath` 未定义）。

- [ ] **Step 3: 实现配置名推导与回退**

`internal/agent/config.go`：

```go
func configName(exeName string) string {
	base := strings.TrimSuffix(exeName, ".exe")
	if base == "" { base = "agent" }
	return base + ".json"
}

const legacyConfigName = "ada-agent.json"

func LoadConfig(exeDir, exeName string, o Overrides) (*Config, error) {
	path := filepath.Join(exeDir, configName(exeName))
	if o.ConfigPath != "" {
		path = o.ConfigPath
	} else if _, err := os.Stat(path); os.IsNotExist(err) {
		if legacy := filepath.Join(exeDir, legacyConfigName); fileExists(legacy) {
			path = legacy
		}
	}
	// 其余逻辑保持原样；成功后设置 cfg.SourcePath = path
}
```

`Config` 增加：

```go
SourcePath string `json:"-"`
```

`fileExists` 用 `os.Stat` + `err == nil`。错误文案中同时提示新名与旧名：
`请在 exe 同目录创建 %s（或旧名 %s）…`，`%s` 分别为 `configName(exeName)` 与 `legacyConfigName`。

- [ ] **Step 4: 更新两个 main 与配置日志**

`agent/win/main.go`：
```go
cfg, cfgErr := agent.LoadConfig(dir, filepath.Base(exe), o)
...
execengine.AgentName = "agent-win"
...
title := "agent-win"
if cfgErr == nil && cfg.Name != "" { title = "agent-win — " + cfg.Name }
...
logFile, logErr = os.OpenFile(filepath.Join(dir, "agent-win.log"), ...)
```
`agent/linux/main.go` 同理：`LoadConfig(dir, filepath.Base(exe), o)`、`execengine.AgentName = "agent-linux"`；flag 帮助里的默认配置名改为“exe 同名 .json（旧名 ada-agent.json 兼容）”。

两边启动后各推一条日志：`ag.Logs().Push("配置: " + cfg.SourcePath)`（在 `agent.New` 之后）。

- [ ] **Step 5: serverInfo 名可注入**

`internal/execengine/rpc.go`：
```go
// AgentName serverInfo 用；main 按平台覆盖（agent-win / agent-linux），测试默认 agent。
var AgentName = "agent"
```
`engine.go` 的 initialize 响应改为 `"name": AgentName`。

`internal/execengine/engine_test.go` 断言改为 `si["name"] != AgentName`（或期望 `"agent"`）。
`internal/agent/agent_test.go:336` 的 `"ada-agent"` 改为 `"agent"`。
`relay/agent_integration_test.go:181` 的断言改为 `info["name"] != "agent"`，错误文案同步。

- [ ] **Step 6: Win32 类名与文案**

`agent/win/ui_windows.go`：`className := toUTF16("AgentWinWnd")`。

- [ ] **Step 7: 验证**

Run:
```bash
gofmt -l internal agent relay
go vet ./...
go test -race ./...
GOOS=windows GOARCH=amd64 go build -o /tmp/agent-win.exe ./agent/win
GOOS=linux GOARCH=amd64 go build -o /tmp/agent-linux ./agent/linux
```
Expected: `gofmt` 无输出；vet/test 全绿；交叉构建成功。

---

### Task 3: Swift 包与 CLI 产品重命名

**Files:**
- Move: `AdaCore/Sources/AdaAgent` → `AdaCore/Sources/AgentMac`
- Move: `AdaCore/Sources/adacore-agent` → `AdaCore/Sources/agent-mac-cli`
- Move: `AdaCore/Tests/AdaAgentTests` → `AdaCore/Tests/AgentMacTests`
- Modify: `AdaCore/Package.swift`
- Modify: all `import AdaAgent` / `AdaAgent.` references in `AdaCore/`, `agent/mac/`, and `relay/swift_interop_test.go`
- Modify: `AdaCore/Sources/AdaProtocol/ControlEvents.swift`（新增 `AgentName`）
- Modify: `AdaCore/Sources/AgentMac/MCP/MCPServer.swift`
- Modify: `AdaCore/Tests/AgentMacTests/MCPServerTests.swift`
- Modify: `local/Sources/AdaLocalCore/LocalMCPServer.swift`、`ForwardManager.swift`（仅注释）

**Interfaces:**
- Consumes: 无（独立于 Task 1/2）
- Produces: SwiftPM 产品 `AgentMac`（library）、`agent-mac-cli`（executable）；常量 `AgentName.value == "agent-mac"`。

- [ ] **Step 1: 移动目录并改 manifest**

```bash
git mv AdaCore/Sources/AdaAgent AdaCore/Sources/AgentMac
git mv AdaCore/Sources/adacore-agent AdaCore/Sources/agent-mac-cli
git mv AdaCore/Tests/AdaAgentTests AdaCore/Tests/AgentMacTests
```

`AdaCore/Package.swift` 的目标名对应改为：`.library(name: "AgentMac", targets: ["AgentMac"])`、`.target(name: "AgentMac", ...)`、`.executable(name: "agent-mac-cli", targets: ["agent-mac-cli"])`、`.executableTarget(name: "agent-mac-cli", dependencies: ["AgentMac"])`、`.testTarget(name: "AgentMacTests", dependencies: ["AgentMac", "TestSupport"])`。

- [ ] **Step 2: 替换 import 与引用**

```bash
grep -rl 'AdaAgent' AdaCore/Sources AdaCore/Tests agent/mac | xargs perl -pi -e 's/\bAdaAgent\b/AgentMac/g'
```
再手工确认 `relay/swift_interop_test.go` 的 `adacore-agent` → `agent-mac-cli`（两处：`--product` 与二进制路径）。

- [ ] **Step 3: 新增 serverInfo 常量并更新测试**

`AdaProtocol/ControlEvents.swift`：
```swift
public enum AgentName { public static let value = "agent-mac" }
```
`MCPServer.swift` 的 `serverInfo` 用 `AgentName.value`。`MCPServerTests.swift` 断言改为 `"agent-mac"`。

- [ ] **Step 4: 更新 local 注释**

`LocalMCPServer.swift` 与 `ForwardManager.swift` 中 `AdaAgent` → `AgentMac`（仅注释，不改依赖）。

- [ ] **Step 5: 验证**

Run:
```bash
cd AdaCore && swift test
cd .. && go test -tags interop ./relay -run TestSwiftInterop -v
go build ./...
```
Expected: Swift 全部测试通过；interop PASS；Go 构建成功（此时 Xcode 工程仍指向旧 target，属于 Task 4 的中间态）。

---

### Task 4: macOS Xcode 工程、应用包与配置迁移

**Files:**
- Move: `agent/mac/Sources/AdaAgentUI` → `agent/mac/Sources/AgentMacUI`
- Move: `agent/mac/Sources/AdaAgentApp` → `agent/mac/Sources/AgentMacApp`
- Move: `agent/mac/Tests/AdaAgentUITests` → `agent/mac/Tests/AgentMacUITests`
- Delete: `agent/mac/AdaAgent.xcodeproj`（重新生成）
- Modify: `agent/mac/project.yml`
- Modify: `agent/mac/Sources/AgentMacApp/Info.plist`
- Modify: `agent/mac/Sources/AgentMacUI/StatusPanelView.swift`
- Modify: `agent/mac/Sources/AgentMacUI/Config.swift`
- Modify: `agent/mac/Tests/AgentMacUITests/ConfigTests.swift`
- Rename: `scripts/build-macos-agent.sh` → `scripts/build-agent-mac.sh`
- Modify: `ada-vinci.xcworkspace/contents.xcworkspacedata`
- Modify: `README.md`（macOS 章节）

**Interfaces:**
- Consumes: Swift 产品 `AgentMac` / `AgentMacUI`（Task 3）。
- Produces: `agent-mac.app`（可执行 `agent-mac`）、配置路径 `~/Library/Application Support/agent-mac/config.json`、`ConfigLoader.load(from:legacyURL:)`。

- [ ] **Step 1: 先完成 Xcode 工程与 target 改名（让工程恢复可构建）**

目录移动：

```bash
git mv agent/mac/Sources/AdaAgentUI agent/mac/Sources/AgentMacUI
git mv agent/mac/Sources/AdaAgentApp agent/mac/Sources/AgentMacApp
git mv agent/mac/Tests/AdaAgentUITests agent/mac/Tests/AgentMacUITests
```

`project.yml`：`name: AgentMac`；target 名 `AgentMacUI` / `AgentMacApp` / `AgentMacUITests`；`productName: agent-mac`；`PRODUCT_NAME: agent-mac`；app bundle id `com.ada-vinci.agent-mac`；UI/test bundle id `com.ada-vinci.agent-mac-ui` / `com.ada-vinci.agent-mac-ui-tests`；scheme `AgentMacApp`。

```bash
git rm -r agent/mac/AdaAgent.xcodeproj
cd agent/mac && xcodegen generate && cd ../..
```

`contents.xcworkspacedata`：`group:agent/mac/AgentMac.xcodeproj`。

- [ ] **Step 2: 写失败的配置迁移测试**

在 `agent/mac/Tests/AgentMacUITests/ConfigTests.swift` 新增：

```swift
func testMigratesLegacyConfigWithOwnerOnlyPermissions() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agent-mac-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let legacy = dir.appendingPathComponent("Legacy/config.json")
    try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
    try writeConfig(#"{"relayURL":"https://r.test","token":"tok-123456","name":"mac-mini"}"#, to: legacy)
    let fresh = dir.appendingPathComponent("agent-mac/config.json")

    let cfg = try ConfigLoader.load(from: fresh, legacyURL: legacy)

    XCTAssertEqual(cfg.name, "mac-mini")
    XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    let attrs = try FileManager.default.attributesOfItem(atPath: fresh.path)
    XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
}
```

- [ ] **Step 3: 运行测试确认失败**

Run: `cd agent/mac && xcodebuild -project AgentMac.xcodeproj -scheme AgentMacApp -destination 'platform=macOS' -derivedDataPath ../../build/agent-mac test 2>&1 | tail -20`
Expected: 编译失败（`load(from:legacyURL:)` 不存在）。

- [ ] **Step 4: 实现迁移**

`Config.swift`：
```swift
public static var defaultURL: URL { ... appendingPathComponent("agent-mac") ... }
public static var legacyURL: URL { ... appendingPathComponent("AdaAgent") ... }

public static func load(from url: URL = defaultURL, legacyURL: URL? = ConfigLoader.legacyURL) throws -> AgentFileConfig {
    if !FileManager.default.fileExists(atPath: url.path),
       let legacyURL,
       FileManager.default.fileExists(atPath: legacyURL.path) {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: legacyURL, to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    // 其余校验不变
}
```

- [ ] **Step 5: 显示名与构建脚本**

`Info.plist`：`CFBundleName` / `CFBundleDisplayName` → `agent-mac`。`StatusPanelView` 标题 → `agent-mac`。

```bash
git mv scripts/build-macos-agent.sh scripts/build-agent-mac.sh
```

`scripts/build-agent-mac.sh`：`xcodebuild -project AgentMac.xcodeproj -scheme AgentMacApp ... -derivedDataPath "$ROOT/build/agent-mac"`；`APP="$ROOT/build/agent-mac/Build/Products/Release/agent-mac.app"`。

清理旧缓存：
```bash
rm -rf build/macos-agent
```

- [ ] **Step 6: 验证**

Run:
```bash
cd agent/mac && xcodebuild -project AgentMac.xcodeproj -scheme AgentMacApp -destination 'platform=macOS' -derivedDataPath ../../build/agent-mac test
cd ../.. && ./scripts/build-agent-mac.sh
codesign --verify --deep --strict build/agent-mac/Build/Products/Release/agent-mac.app
lipo -info build/agent-mac/Build/Products/Release/agent-mac.app/Contents/MacOS/agent-mac
```
Expected: 测试全绿；构建成功；签名通过；架构为 `x86_64 arm64`。

---

### Task 5: 文档、发布包与部署说明

**Files:**
- Modify: `README.md`
- Modify: `docs/architecture-overview.mmd`、`docs/architecture-overview.html`
- Modify: `dist/` 目录结构（gitignored，手工生成）
- Modify: `docs/superpowers/specs/2026-11-09-agent-rename-design.md`（如实现与设计有偏差，回填）

**Interfaces:**
- Consumes: 三端产物名与配置名（Task 2–4）。
- Produces: `dist/agent-win-<sha>-amd64.zip`、`dist/agent-linux-<sha>-<arch>.tar.gz`、`dist/agent-mac-<sha>-universal.zip`。

- [ ] **Step 1: 更新 README 与架构图**

README 中所有 `AdaAgent`、`ada-agent`、`agent/macos`、`agent/windows`、`Application Support/AdaAgent`、`build/macos-agent` 替换为新名；新增一句迁移说明：旧配置名 `ada-agent.json` 自动兼容，macOS 首次启动自动迁移到 `Application Support/agent-mac`。架构图仅改显示名（`AdaAgent` → `agent-mac`，`ada-agent` → `agent-win/agent-linux`）。

- [ ] **Step 2: 重命名 dist 暂存目录与配置**

```bash
mv dist/ada-agent-win-pc dist/agent-win
mv dist/ada-agent-linux-server dist/agent-linux
mv dist/agent-win/ada-agent.json dist/agent-win/agent-win.json
mv dist/agent-linux/ada-agent.json dist/agent-linux/agent-linux.json
mv dist/agent-win/ada-agent.exe dist/agent-win/agent-win.exe
mv dist/agent-linux/ada-agent dist/agent-linux/agent-linux
```

- [ ] **Step 3: 构建三端并打包**

Go：
```bash
sha=$(git describe --tags --always)
GOOS=windows GOARCH=amd64 go build -ldflags "-H=windowsgui -X github.com/alpha/ada-vinci/internal/agent.Version=$sha" -o dist/agent-win/agent-win.exe ./agent/win
GOOS=linux GOARCH=amd64 go build -ldflags "-X github.com/alpha/ada-vinci/internal/agent.Version=$sha" -o /tmp/agent-linux-amd64 ./agent/linux
GOOS=linux GOARCH=arm64 go build -ldflags "-X github.com/alpha/ada-vinci/internal/agent.Version=$sha" -o /tmp/agent-linux-arm64 ./agent/linux
```
按现有布局生成：
- `agent-win-<sha>-amd64.zip`（`agent-win.exe` + `agent-win.json`）
- `agent-linux-<sha>-amd64.tar.gz` / `-arm64.tar.gz`（各自二进制 + `agent-linux.json`，顶层目录 `agent-linux/`）
- `agent-mac-<sha>-universal.zip`（`ditto -c -k --keepParent build/agent-mac/Build/Products/Release/agent-mac.app`）
删除已被取代的旧命名产物 `ada-agent-*`。

- [ ] **Step 4: 验证产物**

Run:
```bash
sha=$(git describe --tags --always)
go version -m dist/agent-win/agent-win.exe | grep -E 'GOOS|GOARCH|-ldflags'
tmp=$(mktemp -d) && tar -xzf "dist/agent-linux-$sha-amd64.tar.gz" -C "$tmp" && go version -m "$tmp/agent-linux/agent-linux" | grep -E 'GOOS|GOARCH|-ldflags'; rm -rf "$tmp"
lipo -info build/agent-mac/Build/Products/Release/agent-mac.app/Contents/MacOS/agent-mac
codesign --verify --deep --strict build/agent-mac/Build/Products/Release/agent-mac.app
```
Expected: 版本哈希一致；Linux 两种架构正确；macOS universal + 签名通过。

- [ ] **Step 5: 回填部署说明**

README 写明：Windows/Linux 替换二进制即可（旧 `ada-agent.json` 自动兼容）；macOS 先退出并移除旧 `AdaAgent.app`，再放入 `agent-mac.app`，首次启动自动迁移配置；仓库外 systemd unit/快捷方式需人工更新。
